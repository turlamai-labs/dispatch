; dispatch/ota.rkt
;
; OTA campaigns: a campaign releases one registered package through
; ordered batches (canary, staged, full), one assignment per vehicle.
;
; The backend never guesses the progress: an assignment changes state
; only on the events of the vehicle (`download-progress`,
; `download-result`, `install-result`). A `download` command is queued
; when the batch is released; when the vehicle reports that the download
; succeeded the backend queues the `install` command; an install that
; needs a reboot leaves the assignment `pending-confirm` until the
; vehicle reports the confirmation or comes back online with the new
; software. A rollback queues an `install` with the `revert` policy
; for every installed assignment.
;
; The channel module calls `ota-event!` for every event and
; `ota-vehicle-online!` for every vehicle that connects; both are the
; write side of the events, not use cases an operator runs.

#lang racket/base

(require db
         json
         racket/contract
         racket/file
         racket/format
         racket/list
         racket/match
         racket/set
         racket/string
         "channel.rkt"
         "message.rkt"
         "software.rkt"
         "store.rkt"
         "table.rkt"
         "time.rkt")

(provide current-download-base
         ota-operations
         ota-event!
         ota-vehicle-online!)

;; The base URL the vehicles download the images from; `serve` sets it
;; to the address of its HTTP server unless the operator gives one.
(define current-download-base (make-parameter "http://127.0.0.1:8080/"))

;; The states of an assignment, in the order the vehicle goes through
;; them; `failed`, `aborted` and `rolled-back` are final.
(define assignment-states
  '("pending" "downloading" "downloaded" "installing" "pending-confirm" "installed"
    "rolling-back" "rolled-back" "failed" "aborted"))

;; ------------------------------------------------------------- predicates
;; Identifiers and names: 1 to 64 characters from a conservative set, so
;; that they are safe in file names, URLs and SQL alike.
(define (identifier? v)
  (and (string? v)
       (regexp-match? #px"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$" v)))

;; A non-empty text of at most 256 characters.
(define (text? v)
  (and (string? v)
       (<= 1 (string-length v) 256)
       (not (equal? (string-trim v) ""))))

;; One batch of a campaign as the operator describes it: a name and
;; the cumulative share of the fleet the batch releases to.
(define (batch-input? v)
  (and (hash? v)
       (hash-has-key? v 'name) (hash-has-key? v 'ratio)
       (identifier? (hash-ref v 'name))
       (exact-integer? (hash-ref v 'ratio))
       (<= 1 (hash-ref v 'ratio) 100)))

(define (batch-input-list? v)
  (and (list? v) (not (null? v)) (andmap batch-input? v)))

;; A campaign state.
(define (campaign-state? v)
  (and (member v '("created" "releasing" "paused" "installing" "done" "rolled-back" "cancelled")) #t))

;; ------------------------------------------------------------- access
;; Returns the open store or fails with not-ready.
(define (require-store)
  (define s (current-store))
  (unless s
    (fail 'not-ready "no database is open"))
  s)

;; Runs `body` inside one transaction of the store.
(define (with-transaction body)
  (define conn (store-connection (require-store)))
  (start-transaction conn)
  (with-handlers ([exn? (lambda (e) (rollback-transaction conn) (raise e))])
    (define result (body conn))
    (commit-transaction conn)
    result))

;; The row of a campaign: id, name, software, version, state, created,
;; started, finished, detail; or not-found.
(define (campaign-row conn campaign-id)
  (define rows
    (query-rows conn
      "SELECT campaign_id, name, software_id, version, state, created, started, finished, detail
       FROM campaign WHERE campaign_id = $1" campaign-id))
  (when (null? rows)
    (fail 'not-found "campaign ~a" campaign-id))
  (car rows))

;; Fails with conflict unless the campaign is in one of `states`.
(define (expect-state conn campaign-id states)
  (define state (vector-ref (campaign-row conn campaign-id) 4))
  (unless (member state states)
    (fail 'conflict "campaign ~a is ~a" campaign-id state)))

;; The state of one assignment.
(define (assignment-state conn assignment-id)
  (query-value conn "SELECT state FROM assignment WHERE assignment_id = $1" assignment-id))

;; Sets the state (and the detail) of one assignment.
(define (set-assignment-state! conn assignment-id state [detail #f])
  (query-exec conn
    "UPDATE assignment SET state = $1, detail = $2, updated = $3 WHERE assignment_id = $4"
    state (or detail sql-null) (now-iso) assignment-id))

;; ------------------------------------------------------------- views
;; One campaign as JSON.
(define (campaign-summary row)
  (match-define (vector id name software-id version state created started finished detail) row)
  (define (with h k v) (if (and v (not (sql-null? v))) (hash-set h k v) h))
  (with (with (with (hasheq 'campaign-id id 'name name 'software-id software-id 'version version
                           'state state 'created created)
                  'started started)
            'finished finished)
     'detail detail))

;; The batches of a campaign in order.
(define (batches-of conn campaign-id)
  (for/list ([row (in-list (query-rows conn
                          "SELECT batch_id, position, name, ratio, state, released
                           FROM batch WHERE campaign_id = $1 ORDER BY position" campaign-id))])
    (match-define (vector id position name ratio state released) row)
    (define (with h k v) (if (and v (not (sql-null? v))) (hash-set h k v) h))
    (with (hasheq 'batch-id id 'position position 'name name 'ratio ratio
                  'state state)
          'released released)))

;; One assignment as JSON.
(define (assignment-summary row)
  (match-define
    (vector id batch-id vehicle-id state previous received total result detail created updated) row)
  (define (with h k v)
    (if (and v (not (sql-null? v))) (hash-set h k v) h))
  (foldl (lambda (entry h) (with h (car entry) (cdr entry)))
         (hasheq 'assignment-id id 'batch-id batch-id 'vehicle-id vehicle-id
                 'state state 'created created 'updated updated)
         `((previous . ,(and previous (not (sql-null? previous)) (string->jsexpr previous)))
           (received-bytes . ,received)
           (total-bytes . ,total)
           (result . ,result)
           (detail . ,detail))))

;; The assignments of a campaign, optionally of one batch, in creation order.
(define (assignments-of conn campaign-id [batch-id #f])
  (define sql
    (string-append
     "SELECT assignment_id, batch_id, vehicle_id, state, previous, received_bytes, total_bytes, result, detail, created, updated
      FROM assignment WHERE campaign_id = $1"
     (if batch-id " AND batch_id = $2" "")
     " ORDER BY created, rowid"))
  (map assignment-summary
       (if batch-id
           (query-rows conn sql campaign-id batch-id)
           (query-rows conn sql campaign-id))))

;; Whether every assignment of the list is in one of `states`; an
;; empty list is not.
(define (all-in? assignments states)
  (and (pair? assignments)
       (andmap (lambda (a) (member (hash-ref a 'state) states)) assignments)))

;; The counts of the assignments of a campaign per state.
(define (assignment-counts assignments)
  (for/hash ([state (in-list assignment-states)]
             #:when (member state (map (lambda (a) (hash-ref a 'state)) assignments)))
    (values state (count (lambda (a) (equal? (hash-ref a 'state) state)) assignments))))

;; ------------------------------------------------------------- commands
;; Whether a package is registered.
(define (package-registered? software-id version)
  (not (null? (query-rows (store-connection (require-store))
                          "SELECT 1 FROM package WHERE software_id = $1 AND version = $2"
                          software-id version))))

;; The URL of one image of a package, served by the HTTP adapter.
(define (download-url software-id version image)
  (string-append (current-download-base) "packages/" software-id "/" version "/" image))

;; The signature of the manifest of a package, as the vehicle verifies it.
(define (package-signature software-id version)
  (define conn (store-connection (require-store)))
  (unless (package-exists? conn software-id version)
    (fail 'not-found "package ~a ~a" software-id version))
  (query-value conn "SELECT signature FROM package WHERE software_id = $1 AND version = $2" software-id version))

;; The `package` member of the download and install commands.
(define (package-member software-id version)
  (hasheq 'id software-id 'version version 'components (package-components software-id version)))

;; Queues the download of the campaign's package for one assignment.
(define (send-download! conn assignment-id)
  (match-define (vector vehicle-id software-id version)
    (car (query-rows conn
           "SELECT a.vehicle_id, c.software_id, c.version FROM assignment a, campaign c
            WHERE a.assignment_id = $1 AND a.campaign_id = c.campaign_id" assignment-id)))
  (channel-command! vehicle-id "download"
                    (hasheq 'assignment assignment-id
                            'package (package-member software-id version)
                            'urls (for/list ([c (in-list (package-components software-id version))])
                                    (hasheq 'image (hash-ref c 'image)
                                            'url (download-url software-id version (hash-ref c 'image))))
                            'signature (package-signature software-id version))))

;; Queues the installation (or, with `revert`, the rollback) of the
;; campaign's package for one assignment.
(define (send-install! conn assignment-id policy)
  (match-define (vector vehicle-id software-id version)
    (car (query-rows conn
           "SELECT a.vehicle_id, c.software_id, c.version FROM assignment a, campaign c
            WHERE a.assignment_id = $1 AND a.campaign_id = c.campaign_id" assignment-id)))
  (channel-command! vehicle-id "install"
                    (hasheq 'assignment assignment-id
                            'package (package-member software-id version)
                            'slot-policy policy)))

;; Cancels the queued commands about the listed assignments; commands
;; already written stay, the vehicle reports their result.
(define (cancel-queued! conn assignment-ids)
  (define wanted (list->set assignment-ids))
  (for ([row (in-list (query-rows conn "SELECT command_id, payload FROM command WHERE state = 'queued'"))])
    (match-define (vector command-id payload) row)
    (define a
      (with-handlers ([exn:fail? (lambda (e) #f)])
        (hash-ref (string->jsexpr payload) 'assignment #f)))
    (when (and a (set-member? wanted a))
      (query-exec conn "UPDATE command SET state = 'cancelled' WHERE command_id = $1" command-id))))

;; ------------------------------------------------------------- release
;; The vehicles a campaign can still assign: those whose hardware is in
;; The placeholders $1 to $n.
(define (placeholders n)
  (string-join (for/list ([i (in-range n)]) (format "$~a" (add1 i))) ","))

;; The vehicles a campaign can still assign: those whose hardware is in
;; the compatible hardware of the package, by id.
(define (eligible-vehicles conn software-id version campaign-id)
  (define hardware
    (string->jsexpr
     (query-value conn "SELECT compatible_hardware FROM package WHERE software_id = $1 AND version = $2"
                  software-id version)))
  (apply query-rows conn
         (format "SELECT vehicle_id FROM vehicle WHERE hardware IN (~a)
                  AND vehicle_id NOT IN (SELECT vehicle_id FROM assignment WHERE campaign_id = $~a)
                  ORDER BY vehicle_id"
                 (placeholders (length hardware))
                 (add1 (length hardware)))
         (append hardware (list campaign-id))))

;; The software the vehicle reported for the ECUs of the package, kept
;; as the state before the update.
(define (previous-software conn vehicle-id software-id version)
  (define ecus
    (list->set (map (lambda (c) (hash-ref c 'ecu)) (package-components software-id version))))
  (jsexpr->string
   (for/list ([row (in-list (query-rows conn
                             "SELECT ecu, software_id, version FROM vehicle_software
                              WHERE vehicle_id = $1 ORDER BY ecu" vehicle-id))]
              #:when (set-member? ecus (vector-ref row 0)))
     (hasheq 'ecu (vector-ref row 0) 'id (vector-ref row 1) 'version (vector-ref row 2)))))

;; Releases the next waiting batch of a campaign inside a transaction:
;; assigns the vehicles the batch covers and returns the batch id. The
;; commands are queued afterwards by `queue-downloads!`.
(define (release-next-batch! conn campaign)
  (define campaign-id (vector-ref campaign 0))
  (define software-id (vector-ref campaign 2))
  (define version (vector-ref campaign 3))
  (define rows
    (query-rows conn
      "SELECT batch_id, ratio FROM batch WHERE campaign_id = $1 AND state = 'waiting'
       ORDER BY position LIMIT 1" campaign-id))
  (when (null? rows)
    (fail 'conflict "every batch of campaign ~a is released" campaign-id))
  (match-define (vector batch-id ratio) (car rows))
  (define eligible (eligible-vehicles conn software-id version campaign-id))
  (define assigned
    (query-value conn "SELECT COUNT(*) FROM assignment WHERE campaign_id = $1" campaign-id))
  ;; `ratio` is the cumulative share of the fleet, so the batch covers
  ;; the vehicles up to that share that are not assigned yet.
  (define target (inexact->exact (ceiling (* (/ ratio 100.0) (+ assigned (length eligible))))))
  (define fresh (max 0 (- target assigned)))
  (for ([row (in-list (take eligible (min fresh (length eligible))))])
    (define vehicle-id (vector-ref row 0))
    (query-exec conn
      "INSERT INTO assignment (assignment_id, campaign_id, batch_id, vehicle_id, state, previous, created, updated)
       VALUES ($1, $2, $3, $4, 'pending', $5, $6, $6)"
      (message-id) campaign-id batch-id vehicle-id
      (previous-software conn vehicle-id software-id version) (now-iso)))
  (query-exec conn "UPDATE batch SET state = 'released', released = $1 WHERE batch_id = $2" (now-iso) batch-id)
  batch-id)

;; Queues the downloads of the assignments of a batch.
(define (queue-downloads! campaign-id batch-id)
  (define conn (store-connection (require-store)))
  (for ([a (in-list (assignments-of conn campaign-id batch-id))])
    (send-download! conn (hash-ref a 'assignment-id))))

;; Moves a campaign on after a change of its assignments: a campaign
;; whose batches are all released is `installing`, and `done` once every
;; assignment is installed.
(define (refresh-campaign! conn campaign-id)
  (define state (vector-ref (campaign-row conn campaign-id) 4))
  (when (equal? state "rolling-back")
    ;; The rollback is over once no vehicle is still reverting.
    (unless (member "rolling-back"
                    (map (lambda (a) (hash-ref a 'state)) (assignments-of conn campaign-id)))
      (set-campaign-state! conn campaign-id "rolled-back")))
  (when (member state '("releasing" "paused" "installing"))
    (define waiting
      (query-value conn "SELECT COUNT(*) FROM batch WHERE campaign_id = $1 AND state = 'waiting'" campaign-id))
    (when (equal? waiting 0)
      (cond
        [(all-in? (assignments-of conn campaign-id) '("installed"))
         (set-campaign-state! conn campaign-id "done")]
        [(not (equal? state "installing"))
         (set-campaign-state! conn campaign-id "installing")]))))

;; Sets the state and the finish time of a campaign.
(define (set-campaign-state! conn campaign-id state)
  (query-exec conn
    "UPDATE campaign SET state = $1, finished = $2 WHERE campaign_id = $3"
    state (if (member state '("done" "rolled-back" "cancelled")) (now-iso) sql-null) campaign-id))

;; ------------------------------------------------------------- events
;; Whether the vehicle reports the version of every component of the
;; package, the confirmation an install needs after a reboot.
(define (reports-package? conn vehicle-id software-id version)
  (for/and ([c (in-list (package-components software-id version))])
    (not (null? (query-rows conn
                  "SELECT 1 FROM vehicle_software WHERE vehicle_id = $1 AND ecu = $2 AND version = $3"
                  vehicle-id (hash-ref c 'ecu) version)))))

;; Updates the assignments from an event of the vehicle. Events about
;; unknown assignments are ignored; the channel records every event.
(define (ota-event! vehicle-id type payload)
  (define conn (store-connection (require-store)))
  (define id (hash-ref payload 'assignment #f))
  (define known
    (and id
         (not (null? (query-rows conn
                        "SELECT 1 FROM assignment WHERE assignment_id = $1 AND vehicle_id = $2"
                        id vehicle-id)))))
  (when known
    (define state (assignment-state conn id))
    (match type
      ["download-progress"
       (define received (hash-ref payload 'received-bytes #f))
       (define total (hash-ref payload 'total-bytes #f))
       (when (and (exact-nonnegative-integer? received) (exact-nonnegative-integer? total))
         (query-exec conn
           "UPDATE assignment SET state = 'downloading', received_bytes = $1, total_bytes = $2,
            updated = $3 WHERE assignment_id = $4" received total (now-iso) id))]
      ["download-result"
       (define result (hash-ref payload 'result #f))
       (if (equal? result "ok")
           (begin
             (set-assignment-state! conn id "downloaded")
             (send-install! conn id "activate"))
           (set-assignment-state! conn id "failed" (format "download ~a" result)))]
      ["install-result"
       (define result (hash-ref payload 'result #f))
       (define confirmed (hash-ref payload 'confirmed #f))
       (define reboot (hash-ref payload 'reboot-required #f))
       (define ok (equal? result "ok"))
       (cond
         [(equal? state "rolling-back")
          (set-assignment-state! conn id (if ok "rolled-back" "failed")
                                 (and (not ok) (format "rollback ~a" result)))]
         [(and ok (not confirmed) (equal? reboot #t))
          (set-assignment-state! conn id "pending-confirm" "waiting for the confirmation after the reboot")]
         [(and ok (or (equal? confirmed #t) (not reboot)))
          (set-assignment-state! conn id "installed")]
         [ok (set-assignment-state! conn id "failed" "not confirmed after the reboot")]
         [else (set-assignment-state! conn id "failed" (format "install ~a" result))])]
      [_ (void)])
    (refresh-campaign! conn (query-value conn "SELECT campaign_id FROM assignment WHERE assignment_id = $1" id))))

;; A vehicle that comes online settles the assignments waiting for a
;; confirmation: the software it reports decides.
(define (ota-vehicle-online! vehicle-id)
  (define conn (store-connection (require-store)))
  ;; The software reported at the first hello after the release is the
  ;; state before the update, when nothing was known at the release.
  (for ([row (in-list (query-rows conn
                     "SELECT a.assignment_id, c.software_id, c.version
                      FROM assignment a, campaign c
                      WHERE a.vehicle_id = $1 AND a.state = 'pending' AND a.previous = '[]'
                        AND a.campaign_id = c.campaign_id" vehicle-id))])
    (match-define (vector id software-id version) row)
    (query-exec conn "UPDATE assignment SET previous = $1 WHERE assignment_id = $2"
                (previous-software conn vehicle-id software-id version) id))
  (for ([row (in-list (query-rows conn
                     "SELECT a.assignment_id, a.campaign_id, c.software_id, c.version
                      FROM assignment a, campaign c
                      WHERE a.vehicle_id = $1 AND a.state = 'pending-confirm'
                        AND a.campaign_id = c.campaign_id" vehicle-id))])
    (match-define (vector id campaign-id software-id version) row)
    (define confirmed (reports-package? conn vehicle-id software-id version))
    (set-assignment-state! conn id (if confirmed "installed" "failed")
                           (and (not confirmed) "not confirmed after the reboot"))
    (refresh-campaign! conn campaign-id)))

;; The one batch of a campaign as a list, for the output of the operations.
(define (batch-of conn campaign-id batch-id)
  (for/list ([b (in-list (batches-of conn campaign-id))]
             #:when (equal? (hash-ref b 'batch-id) batch-id))
    b))

;; ------------------------------------------------------------- operations
(define op-campaign-list
  (operation
   'campaign-list 'read
   (list (field 'state #f campaign-state? "string" "Only the campaigns in this state"))
   "List the campaigns, optionally only those in one state."
   (hasheq 'campaigns "array of campaign")
   (lambda (input)
     (define conn (store-connection (require-store)))
     (define state (hash-ref input 'state #f))
     (hasheq 'campaigns
             (map campaign-summary
                  (if state
                      (query-rows conn
                        "SELECT campaign_id, name, software_id, version, state, created, started, finished, detail
                         FROM campaign WHERE state = $1 ORDER BY created, rowid" state)
                      (query-rows conn
                        "SELECT campaign_id, name, software_id, version, state, created, started, finished, detail
                         FROM campaign ORDER BY created, rowid")))))))

(define op-campaign-show
  (operation
   'campaign-show 'read
   (list (field 'campaign-id #t identifier? "string" "Id of the campaign"))
   "Show one campaign with its batches, the counts of its assignments per state and its assignments."
   (hasheq 'campaign "campaign" 'batches "array of batch" 'counts "object" 'assignments "array of assignment")
   (lambda (input)
     (define conn (store-connection (require-store)))
     (define id (hash-ref input 'campaign-id))
     (define assignments (assignments-of conn id))
     (hasheq 'campaign (campaign-summary (campaign-row conn id))
             'batches (batches-of conn id)
             'counts (assignment-counts assignments)
             'assignments assignments))))

;; Validates the batches of a new campaign: names differ, the shares
;; increase strictly and the last one is 100.
(define (check-batches! batches)
  (define names (map (lambda (b) (hash-ref b 'name)) batches))
  (define ratios (map (lambda (b) (hash-ref b 'ratio)) batches))
  (unless (equal? (length names) (length (remove-duplicates names)))
    (fail 'invalid-argument "batch names must differ"))
  (unless (or (null? (rest ratios)) (andmap < (drop-right ratios 1) (rest ratios)))
    (fail 'invalid-argument "batch shares must increase strictly"))
  (unless (= (last ratios) 100)
    (fail 'invalid-argument "the last batch must cover 100 percent of the fleet")))

(define op-campaign-create
  (operation
   'campaign-create 'operator
   (list (field 'name #t identifier? "string" "Name of the campaign, unique")
         (field 'software-id #t identifier? "string" "Software of the package to release")
         (field 'version #t text? "string" "Version of the package to release")
         (field 'batches #f batch-input-list? "array of object"
                "Ordered batches of name and ratio (the cumulative share of the fleet, 1 to 100, the last 100); default one batch `full`"))
   "Create a campaign for a registered package; it starts in the state created."
   (hasheq 'campaign-id "string" 'state "string")
   (lambda (input)
     (define name (hash-ref input 'name))
     (define software-id (hash-ref input 'software-id))
     (define version (hash-ref input 'version))
     (define batches (hash-ref input 'batches (list (hasheq 'name "full" 'ratio 100))))
     (check-batches! batches)
     (unless (package-registered? software-id version)
       (fail 'not-found "package ~a ~a" software-id version))
     (define id (message-id))
     (with-transaction
      (lambda (conn)
        (with-handlers ([exn:fail:sql? (lambda (e) (fail 'conflict "campaign ~a exists" name))])
          (query-exec conn
            "INSERT INTO campaign (campaign_id, name, software_id, version, state, created)
             VALUES ($1, $2, $3, $4, 'created', $5)" id name software-id version (now-iso)))
        (for ([b (in-list batches)]
              [position (in-naturals)])
          (query-exec conn
            "INSERT INTO batch (batch_id, campaign_id, position, name, ratio, state)
             VALUES ($1, $2, $3, $4, $5, 'waiting')"
            (message-id) id position (hash-ref b 'name) (hash-ref b 'ratio)))))
     (hasheq 'campaign-id id 'state "created"))))

;; Starts a campaign: the first batch is released.
(define op-campaign-start
  (operation
   'campaign-start 'operator
   (list (field 'campaign-id #t identifier? "string" "Id of the campaign"))
   "Start a campaign: the first batch is released and its downloads are queued."
   (hasheq 'campaign-id "string" 'state "string" 'released "array of batch")
   (lambda (input)
     (define id (hash-ref input 'campaign-id))
     (define released
       (with-transaction
        (lambda (conn)
          (expect-state conn id '("created"))
          (query-exec conn "UPDATE campaign SET state = 'releasing', started = $1 WHERE campaign_id = $2"
                      (now-iso) id)
          (release-next-batch! conn (campaign-row conn id)))))
     (queue-downloads! id released)
     (define conn (store-connection (require-store)))
     (refresh-campaign! conn id)
     (hasheq 'campaign-id id
             'state (vector-ref (campaign-row conn id) 4)
             'released (batch-of conn id released)))))

;; Releases the next batch once the current one is installed everywhere.
(define op-campaign-advance
  (operation
   'campaign-advance 'operator
   (list (field 'campaign-id #t identifier? "string" "Id of the campaign"))
   "Release the next batch; the current batch must be installed on every vehicle."
   (hasheq 'campaign-id "string" 'state "string" 'released "array of batch")
   (lambda (input)
     (define id (hash-ref input 'campaign-id))
     (define released
       (with-transaction
        (lambda (conn)
          (expect-state conn id '("releasing"))
          (define current
            (findf (lambda (b) (equal? (hash-ref b 'state) "released")) (batches-of conn id)))
          (unless current
            (fail 'conflict "campaign ~a has no batch released yet" id))
          (unless (all-in? (assignments-of conn id (hash-ref current 'batch-id)) '("installed"))
            (fail 'conflict "batch ~a is not installed everywhere" (hash-ref current 'name)))
          (release-next-batch! conn (campaign-row conn id)))))
     (queue-downloads! id released)
     (define conn (store-connection (require-store)))
     (refresh-campaign! conn id)
     (hasheq 'campaign-id id
             'state (vector-ref (campaign-row conn id) 4)
             'released (batch-of conn id released)))))

;; Pauses a campaign: no further batch is released.
(define op-campaign-pause
  (operation
   'campaign-pause 'operator
   (list (field 'campaign-id #t identifier? "string" "Id of the campaign"))
   "Pause a campaign: no further batch is released until it is resumed."
   (hasheq 'campaign-id "string" 'state "string")
   (lambda (input)
     (define id (hash-ref input 'campaign-id))
     (with-transaction
      (lambda (conn)
        (expect-state conn id '("releasing"))
        (set-campaign-state! conn id "paused")))
     (hasheq 'campaign-id id 'state "paused"))))

;; Resumes a paused campaign.
(define op-campaign-resume
  (operation
   'campaign-resume 'operator
   (list (field 'campaign-id #t identifier? "string" "Id of the campaign"))
   "Resume a paused campaign."
   (hasheq 'campaign-id "string" 'state "string")
   (lambda (input)
     (define id (hash-ref input 'campaign-id))
     (with-transaction
      (lambda (conn)
        (expect-state conn id '("paused"))
        (set-campaign-state! conn id "releasing")))
     (hasheq 'campaign-id id 'state "releasing"))))

;; Cancels a campaign: the assignments not settled are aborted and
;; their queued commands cancelled.
(define op-campaign-cancel
  (operation
   'campaign-cancel 'operator
   (list (field 'campaign-id #t identifier? "string" "Id of the campaign"))
   "Cancel a campaign; the assignments that are not settled yet are aborted."
   (hasheq 'campaign-id "string" 'state "string" 'aborted "integer")
   (lambda (input)
     (define id (hash-ref input 'campaign-id))
     (define aborted
       (with-transaction
        (lambda (conn)
          (expect-state conn id '("releasing" "paused" "installing"))
          (define ids
            (map (lambda (r) (vector-ref r 0))
                 (query-rows conn
                   "SELECT assignment_id FROM assignment WHERE campaign_id = $1
                    AND state NOT IN ('installed', 'failed', 'aborted', 'rolled-back')" id)))
          (for ([a (in-list ids)])
            (set-assignment-state! conn a "aborted"))
          (cancel-queued! conn ids)
          (set-campaign-state! conn id "cancelled")
          (length ids))))
     (hasheq 'campaign-id id 'state "cancelled" 'aborted aborted))))

;; Rolls a campaign back: every installed assignment is reverted by
;; its vehicle.
(define op-campaign-rollback
  (operation
   'campaign-rollback 'operator
   (list (field 'campaign-id #t identifier? "string" "Id of the campaign"))
   "Roll a campaign back: every installed assignment is reverted by its vehicle."
   (hasheq 'campaign-id "string" 'state "string" 'rolling-back "integer")
   (lambda (input)
     (define id (hash-ref input 'campaign-id))
     (define ids
       (with-transaction
        (lambda (conn)
          (expect-state conn id '("installing" "done"))
          (define ids
            (map (lambda (r) (vector-ref r 0))
                 (query-rows conn
                   "SELECT assignment_id FROM assignment WHERE campaign_id = $1
                    AND state IN ('installed', 'pending-confirm')" id)))
          (for ([a (in-list ids)])
            (set-assignment-state! conn a "rolling-back"))
          (set-campaign-state! conn id (if (null? ids) "rolled-back" "rolling-back"))
          ids)))
     (define conn (store-connection (require-store)))
     (for ([a (in-list ids)])
       (send-install! conn a "revert"))
     (hasheq 'campaign-id id
             'state (vector-ref (campaign-row conn id) 4)
             'rolling-back (length ids)))))

;; The operations of the OTA module, in the order of the documentation.
(define ota-operations
  (list op-campaign-list
        op-campaign-show
        op-campaign-create
        op-campaign-start
        op-campaign-advance
        op-campaign-pause
        op-campaign-resume
        op-campaign-cancel
        op-campaign-rollback))
