; dispatch/channel.rkt
;
; The vehicle channel: the sessions vehicles open, the commands queued
; for them and the events they report.
;
; A vehicle connects to the channel port and sends `hello`; the backend
; answers `welcome` and from then on writes the commands queued for the
; vehicle, each with a strictly increasing `sequence` and the backend
; signature, and acknowledges every event with the event's `id`. The
; message format is contract section 1.
;
; The transport is a byte stream of newline-delimited JSON. Without a
; certificate the listener is plain TCP, for a bench or for the
; simulator; with a server certificate and a device CA the listener is
; TLS and every client has to present a device certificate issued by
; that CA. The subject of the certificate is recorded with the vehicle
; and, once recorded, has to match on every later connection.
;
; Who is online lives in memory; commands, events and the last sequence
; number live in the store, so a restarted backend keeps the vehicles'
; command history and never writes a sequence number a vehicle has
; already accepted.

#lang racket/base

(require racket/async-channel
        db
         json
         openssl
         racket/contract
         racket/file
         racket/format
         racket/list
         racket/match
         racket/random
         racket/string
         racket/tcp
         "ed25519.rkt"
         "fleet.rkt"
         "message.rkt"
         "store.rkt"
         "table.rkt"
         "time.rkt"
         "version.rkt")

(provide current-signing-key
         current-heartbeat-ms
         current-event-hook
         current-hello-hook
         current-command-sent-hook
         channel-operations
         channel-command!
         channel-wake!
         start-channel
         channel-stop
         read-signing-key
         (struct-out channel-server))

;; ------------------------------------------------------------- parameters
;; The 32-byte seed the backend signs commands with, #f when none is
;; loaded; commands then stay queued until one is loaded.
(define current-signing-key (make-parameter #f))

;; The heartbeat in milliseconds announced in `welcome`: the period in
;; which a vehicle repeats an event that was not acknowledged.
(define current-heartbeat-ms (make-parameter 10000))

;; Hooks of the domain modules: the first is called with the vehicle
;; id, the type and the payload of every recorded event, the second with
;; the id of every vehicle that connects. #f when no module listens.
;; A hook that fails is logged and the session goes on: the event is
;; recorded, the vehicle does not have to send it again.
(define current-event-hook (make-parameter #f))
(define current-hello-hook (make-parameter #f))

;; Called with the vehicle id, the type and the payload of a command
;; right after it was written to the vehicle. #f when no module listens.
(define current-command-sent-hook (make-parameter #f))

(define (run-hook hook what . args)
  (when hook
    (with-handlers ([exn:fail? (lambda (e)
                                 (log-error "dispatch: ~a hook failed: ~a" what (exn-message e)))])
      (apply hook args))))

;; Seconds allowed for `hello` after the connection is open.
(define hello-timeout-seconds 10)

;; Longest line the backend reads. The vehicle never writes more than
;; 1 KiB; a longer line is dropped, not parsed.
(define max-line-bytes 4096)

;; ------------------------------------------------------------ predicates
(define (identifier? v)
  (and (string? v)
       (regexp-match? #px"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$" v)))

;; A JSON object.
(define (object? v) (hash? v))

;; An exact integer in [lo, hi].
(define ((between lo hi) v)
  (and (exact-integer? v) (<= lo v hi)))

(define (non-empty? v)
  (and (string? v) (not (equal? (string-trim v) ""))))

(define (seed-hex? v)
  (and (string? v)
       (= (string-length v) 64)
       (regexp-match? #px"^[0-9a-fA-F]{64}$" v)))

;; ------------------------------------------------------------ access
(define (require-store)
  (define s (current-store))
  (unless s
    (fail 'not-ready "no database is open"))
  s)

(define (with-transaction body)
  (define conn (store-connection (require-store)))
  (start-transaction conn)
  (with-handlers ([exn? (lambda (e) (rollback-transaction conn) (raise e))])
    (define result (body conn))
    (commit-transaction conn)
    result))

(define (present? v)
  (and v (not (sql-null? v))))

;; Reads the signing key: a file of 64 hex digits readable by the owner
;; only. Returns the 32-byte seed.
(define (read-signing-key path)
  (define text
    (with-handlers ([exn:fail:filesystem?
                     (lambda (e) (fail 'invalid-argument "signing-key ~a cannot be read" path))])
      (string-trim (file->string path))))
  (unless (seed-hex? text)
    (fail 'invalid-argument "signing-key ~a must hold 64 hex digits" path))
  (unless (eq? (system-type) 'windows)
    (define mode (file-or-directory-permissions path (quote bits)))
    (when (> (bitwise-and mode #o077) 0)
      (fail 'invalid-argument "signing-key ~a is readable by other users, run chmod 600" path)))
  (hex->bytes (string-downcase text)))

;; One command as JSON.
(define (command-summary row)
  (match-define (vector id vehicle-id type payload state sequence created sent) row)
  (define (with v k h) (if (present? v) (hash-set h k v) h))
  (with sequence 'sequence
    (with sent 'sent
      (hasheq 'command-id id
              'vehicle-id vehicle-id
              'type type
              'payload (string->jsexpr payload)
              'state state
              'created created))))

(define (commands-of conn vehicle-id)
  (map command-summary
       (query-rows conn
         "SELECT command_id, vehicle_id, type, payload, state, sequence, created, sent
          FROM command WHERE vehicle_id = $1 ORDER BY created, rowid" vehicle-id)))

(define (vehicle-exists? conn vehicle-id)
  (not (null? (query-rows conn "SELECT 1 FROM vehicle WHERE vehicle_id = $1" vehicle-id))))

;; The next sequence number of a vehicle, recorded before it is used.
(define (next-sequence! vehicle-id)
  (with-transaction
   (lambda (conn)
     (query-exec conn "UPDATE vehicle SET last_sequence = last_sequence + 1 WHERE vehicle_id = $1"
                 vehicle-id)
     (query-value conn "SELECT last_sequence FROM vehicle WHERE vehicle_id = $1" vehicle-id))))

;; Queues a command for a vehicle and wakes its session. Returns the
;; command id.
(define (channel-command! vehicle-id type payload)
  (unless (identifier? vehicle-id)
    (fail 'invalid-argument "vehicle-id ~a" vehicle-id))
  (unless (identifier? type)
    (fail 'invalid-argument "type ~a" type))
  (unless (object? payload)
    (fail 'invalid-argument "payload"))
  (define id (message-id))
  (with-transaction
   (lambda (conn)
     (unless (vehicle-exists? conn vehicle-id)
       (fail 'not-found "vehicle ~a" vehicle-id))
     (query-exec conn
       "INSERT INTO command (command_id, vehicle_id, type, payload, state, created)
        VALUES ($1, $2, $3, $4, 'queued', $5)"
       id vehicle-id type (jsexpr->string payload) (now-iso))))
  (channel-wake! vehicle-id)
  id)

;; ------------------------------------------------------------- sessions
;; One open session: the vehicle, its ports, the asynchronous channel the rest of
;; the backend wakes it with, the peer address and the certificate
;; subject (#f on a plain connection).
(struct session (vehicle-id in out wake peer subject) #:transparent)

;; The open sessions by vehicle id, guarded by a semaphore.
(define sessions (make-hash))
(define sessions-lock (make-semaphore 1))

;; Wakes the session of a vehicle with `reason`: 'commands to deliver
;; what is queued, 'replaced to end a session a newer one replaces.
(define (channel-wake! vehicle-id [reason 'commands])
  (call-with-semaphore
   sessions-lock
   (lambda ()
     (define s (hash-ref sessions vehicle-id #f))
     (when s (async-channel-put (session-wake s) reason)))))

(define (sessions-list)
  (sort (hash-values (hash-copy (call-with-semaphore sessions-lock (lambda () sessions))))
        string<? #:key session-vehicle-id))

;; Writes one line to the vehicle.
(define (write-message out text)
  (fprintf out "~a\n" text)
  (flush-output out))

;; Reads a line whose first byte is ready. Returns the line without the
;; newline, 'dropped when it is longer than max-line-bytes and eof at
;; the end of the stream.
(define (read-ready-line in)
  (define line (read-bytes-line in 'linefeed))
  (cond
    [(eof-object? line) eof]
    [(> (bytes-length line) max-line-bytes) 'dropped]
    [else line]))

;; Delivers the queued commands of a vehicle, oldest first. Every
;; command gets the next sequence number and the signature before it is
;; written; a command that could not be written stays `sent` and the
;; module that created it decides from the missing result what to do.
(define (deliver-commands! s)
  (define conn (store-connection (require-store)))
  (define queued
    (query-rows conn
      "SELECT command_id, type, payload FROM command
       WHERE vehicle_id = $1 AND state = 'queued' ORDER BY created, rowid"
      (session-vehicle-id s)))
  (unless (null? queued)
    (define seed (current-signing-key))
    (unless seed
      (log-warning "dispatch: ~a commands queued for ~a, no signing key is loaded"
                   (length queued) (session-vehicle-id s)))
    (for ([row (in-list queued)] #:when seed)
      (match-define (vector command-id type payload) row)
      (define sequence (next-sequence! (session-vehicle-id s)))
      (write-message (session-out s)
                     (command-text type (string->jsexpr payload) sequence seed))
      ;; The placeholders bind in the order of their appearance, not by
      ;; their number.
      (query-exec conn
        "UPDATE command SET state = 'sent', sequence = $1, sent = $2 WHERE command_id = $3"
        sequence (now-iso) command-id)
      (run-hook (current-command-sent-hook) "command sent"
                (session-vehicle-id s) type (string->jsexpr payload)))))

;; Whether the software list of a hello or a software report has the
;; shape of contract section 3.
(define (software-list? software)
  (and (list? software)
       (andmap (lambda (e)
                 (and (hash? e) (non-empty? (hash-ref e 'ecu #f))
                      (non-empty? (hash-ref e 'id #f)) (non-empty? (hash-ref e 'version #f))))
               software)))

;; Records an event once and acknowledges it. A resent event is
;; recognised by its id: nothing is stored twice and the vehicle gets
;; its acknowledgement again.
(define (ack-event! s msg)
  (define id (hash-ref msg 'id))
  (define type (hash-ref msg 'type))
  (define payload (hash-ref msg 'payload))
  (define known
    (with-transaction
     (lambda (conn)
       (define known
         (not (null? (query-rows conn "SELECT 1 FROM event WHERE event_id = $1" id))))
       (unless known
         (query-exec conn
           "INSERT INTO event (event_id, vehicle_id, type, payload, received)
            VALUES ($1, $2, $3, $4, $5)"
           id (session-vehicle-id s) type (jsexpr->string payload) (now-iso)))
       known)))
  (write-message (session-out s) (message-text "ack" (hasheq) #:id id))
  (unless known
    (when (and (equal? type "software-report") (software-list? (hash-ref payload 'software #f)))
      (fleet-record-software! (session-vehicle-id s) (hash-ref payload 'software)))
    (fleet-touch! (session-vehicle-id s))
    (run-hook (current-event-hook) "event" (session-vehicle-id s) type payload)))

;; The welcome payload: the backend version, the heartbeat and the
;; number of commands waiting for the vehicle.
(define (welcome-payload vehicle-id)
  (define conn (store-connection (require-store)))
  (hasheq 'backend dispatch-version
          'heartbeat (current-heartbeat-ms)
          'pending (query-value conn
                    "SELECT COUNT(*) FROM command WHERE vehicle_id = $1 AND state = 'queued'"
                    vehicle-id)))

;; Whether `msg` is a hello of a vehicle this backend can talk to.
(define (hello-vehicle msg)
  (and msg
       (equal? (hash-ref msg 'type #f) "hello")
       (let ([payload (hash-ref msg 'payload #f)])
         (and (hash? payload)
              (equal? (hash-ref payload 'contract-version #f) contract-version)
              (identifier? (hash-ref payload 'vehicle-id #f))
              (hash-ref payload 'vehicle-id)))))

;; Runs one connection: wait for the hello, register the session,
;; welcome the vehicle, then alternate between the lines the vehicle
;; writes and the wake-ups of the backend until the connection ends or
;; a newer session of the same vehicle replaces this one.
(define (run-session in out #:subject [subject #f])
  (dynamic-wind
   void
   (lambda () (session-body in out subject))
   (lambda ()
     ;; Closing the connection tells the vehicle that the session ended.
     (with-handlers ([exn:fail? void])
       (close-output-port out)
       (close-input-port in)))))

;; The session of one connection: the hello, the welcome, the commands
;; and the events until the connection ends or a newer session of the
;; same vehicle replaces this one.
(define (session-body in out subject)
  (with-handlers ([exn:fail? (lambda (e)
                               (log-info "dispatch: session ended: ~a" (exn-message e)))])
    (define msg
      (and (sync/timeout hello-timeout-seconds in)
           (parse-message (bytes->string/utf-8 (read-ready-line in)))))
    (define vehicle-id (hello-vehicle msg))
    (when vehicle-id
      ;; A vehicle registered with a certificate subject is only
      ;; accepted from a connection with that subject.
      (define recorded
        (query-maybe-value (store-connection (require-store))
                     "SELECT certificate_subject FROM vehicle WHERE vehicle_id = $1" vehicle-id))
      (when (or (not (present? recorded)) (equal? recorded subject))
        (fleet-ensure-vehicle! vehicle-id #:certificate-subject subject)
        (define software (hash-ref (hash-ref msg 'payload) 'software #f))
        (when (software-list? software) (fleet-record-software! vehicle-id software))
        (fleet-touch! vehicle-id)
        (run-hook (current-hello-hook) "hello" vehicle-id)
        (define s (session vehicle-id in out (make-async-channel) (peer-name in) subject))
        (define replaced
          (call-with-semaphore
           sessions-lock
           (lambda ()
             (define old (hash-ref sessions vehicle-id #f))
             (hash-set! sessions vehicle-id s)
             old)))
        (when replaced (async-channel-put (session-wake replaced) (quote replaced)))
        (log-info "dispatch: ~a connected from ~a~a" vehicle-id (session-peer s)
                  (if subject (format " as ~a" subject) ""))
        (write-message out (message-text "welcome" (welcome-payload vehicle-id)))
        (deliver-commands! s)
        (let loop ()
          ;; A wake-up carries 'commands or 'replaced; the port carries
          ;; the lines of the vehicle. A wake-up only reaches this process,
          ;; so at every heartbeat the queue is checked as well.
          (match (sync/timeout (max 1 (quotient (current-heartbeat-ms) 1000)) in (session-wake s))
            [#f (deliver-commands! s) (loop)]
            [(== 'commands) (deliver-commands! s) (loop)]
            [(== 'replaced) (void)]
            [(? input-port?)
             (define line (read-ready-line in))
             (cond
               [(eq? line eof) (void)]
               [else
                (define message (and (not (memq line '(partial dropped)))
                                     (parse-message (string-trim (bytes->string/utf-8 line) "\r"))))
                (cond
                  [(not message) (loop)]
                  [(equal? (hash-ref message 'type #f) "hello") (loop)]
                  [(hash? (hash-ref message 'payload #f))
                   (ack-event! s message)
                   (loop)]
                  [else (loop)])])]))
        (call-with-semaphore
         sessions-lock
         (lambda ()
           (when (eq? (hash-ref sessions vehicle-id #f) s)
             (hash-remove! sessions vehicle-id))))
        (log-info "dispatch: ~a disconnected" vehicle-id)))))

;; The address of the peer of a connection.
(define (peer-name in)
  (with-handlers ([exn:fail? (lambda (e) "unknown")])
    ;; Both return four values: the local and the peer address and port.
    (define-values (_me _mine host port)
      (if (ssl-port? in) (ssl-addresses in #t) (tcp-addresses in #t)))
    (format "~a:~a" host port)))

;; ------------------------------------------------------------- listener
;; A running channel listener: the listener, its port, the custodian
;; of its threads and the acceptor thread.
(struct channel-server (listener port custodian acceptor) #:transparent)

;; Starts the channel listener on `port` (0 picks a free port). With a
;; server certificate, its key and a device CA the listener takes TLS
;; connections only and requires a client certificate issued by the CA.
(define (start-channel #:port port
                       #:tls-cert [cert #f] #:tls-key [key #f] #:tls-ca [ca #f])
  (define custodian (make-custodian))
  (define-values (listener actual-port)
    (parameterize ([current-custodian custodian])
      (if (and cert key ca)
          (open-tls-listener port cert key ca)
          (open-tcp-listener port))))
  (define tls? (ssl-listener? listener))
  (define acceptor
    (parameterize ([current-custodian custodian])
      (thread
       (lambda ()
         (let loop ()
           (with-handlers ([exn:fail? (lambda (e)
                                       (log-info "dispatch: connection refused: ~a"
                                                 (exn-message e)))])
             (define-values (in out) (if tls? (ssl-accept listener) (tcp-accept listener)))
             (thread (lambda ()
                       (run-session in out
                                    #:subject (and tls?
                                                  (ssl-peer-verified? in)
                                                  (bytes->string/utf-8 (ssl-peer-subject-name in)))))))
           (loop))))))
  (channel-server listener actual-port custodian acceptor))

;; Opens a plain TCP listener; returns the listener and its port.
(define (open-tcp-listener port)
  (define l (tcp-listen port 16 #t #f))
  (define-values (_me actual _peer-host _peer-port) (tcp-addresses l #t))
  (values l actual))

;; Opens a TLS listener that requires a client certificate issued by
;; `ca`; returns the listener and its port.
(define (open-tls-listener port cert key ca)
  (define ctx (ssl-make-server-context 'tls12))
  (ssl-load-certificate-chain! ctx (path->complete-path cert))
  (ssl-load-private-key! ctx (path->complete-path key))
  (ssl-load-verify-source! ctx (path->complete-path ca))
  (ssl-set-verify! ctx #t)
  (define l (ssl-listen port 16 #t #f ctx))
  (define-values (_me actual _a _b) (ssl-addresses l #t))
  (values l actual))

;; Stops the listener and every session it accepted.
(define (channel-stop server)
  (custodian-shutdown-all (channel-server-custodian server))
  (call-with-semaphore sessions-lock (lambda () (hash-clear! sessions))))

;; ------------------------------------------------------------- operations
;; Lists the commands, optionally of one vehicle.
(define op-command-list
  (operation
   'command-list 'read
   (list (field 'vehicle-id #f identifier? "string" "Only the commands of this vehicle"))
   "List the commands, optionally only those of one vehicle."
   (hasheq 'commands "array of command")
   (lambda (input)
     (define conn (store-connection (require-store)))
     (define vehicle-id (hash-ref input 'vehicle-id #f))
     (when vehicle-id
       (unless (vehicle-exists? conn vehicle-id)
         (fail 'not-found "vehicle ~a" vehicle-id)))
     (hasheq 'commands
             (if vehicle-id
                 (commands-of conn vehicle-id)
                 (append-map (lambda (row) (commands-of conn (vector-ref row 0)))
                             (query-rows conn
                               "SELECT DISTINCT vehicle_id FROM command ORDER BY vehicle_id")))))))

;; Shows one command.
(define op-command-show
  (operation
   'command-show 'read
   (list (field 'command-id #t non-empty? "string" "Id of the command"))
   "Show one command."
   (hasheq 'command-id "string" 'vehicle-id "string" 'type "string" 'payload "object" 'state "string"
           'sequence "integer" 'created "string" 'sent "string")
   (lambda (input)
     (define conn (store-connection (require-store)))
     (define rows
       (query-rows conn
         "SELECT command_id, vehicle_id, type, payload, state, sequence, created, sent
          FROM command WHERE command_id = $1" (hash-ref input 'command-id)))
     (when (null? rows)
       (fail 'not-found "command ~a" (hash-ref input 'command-id)))
     (command-summary (car rows)))))

;; Queues a command for a vehicle; the channel writes it when the
;; vehicle is online.
(define op-command-create
  (operation
   'command-create 'operator
   (list (field 'vehicle-id #t identifier? "string" "Vehicle the command is for")
         (field 'type #t identifier? "string" "Command type of contract section 2, for example check-update")
         (field 'payload #t object? "object" "Payload of the command"))
   "Queue a command for a vehicle; the channel delivers it when the vehicle is online."
   (hasheq 'command-id "string" 'state "string")
   (lambda (input)
     (define id (channel-command! (hash-ref input 'vehicle-id)
                                  (hash-ref input 'type)
                                  (hash-ref input 'payload)))
     (hasheq 'command-id id 'state "queued"))))

;; Cancels a command that was not written yet.
(define op-command-cancel
  (operation
   'command-cancel 'operator
   (list (field 'command-id #t non-empty? "string" "Id of the command"))
   "Cancel a command that is still queued."
   (hasheq 'command-id "string" 'state "string")
   (lambda (input)
     (define id (hash-ref input 'command-id))
     (define state
       (with-transaction
        (lambda (conn)
          (define rows (query-rows conn "SELECT state FROM command WHERE command_id = $1" id))
          (when (null? rows) (fail 'not-found "command ~a" id))
          (define state (vector-ref (car rows) 0))
          (unless (equal? state "queued")
            (fail 'conflict "command ~a is ~a" id state))
          (query-exec conn "UPDATE command SET state = 'cancelled' WHERE command_id = $1" id)
          state)))
     (hasheq 'command-id id 'state "cancelled"))))

;; Lists the events the vehicles reported, newest first.
(define op-event-list
  (operation
   'event-list 'read
   (list (field 'vehicle-id #f identifier? "string" "Only the events of this vehicle")
         (field 'limit #f (between 1 1000) "integer" "At most this many events, 100 by default"))
   "List the events the vehicles reported, newest first."
   (hasheq 'events "array of event")
   (lambda (input)
     (define conn (store-connection (require-store)))
     (define vehicle-id (hash-ref input 'vehicle-id #f))
     (when vehicle-id
       (unless (vehicle-exists? conn vehicle-id)
         (fail 'not-found "vehicle ~a" vehicle-id)))
     (define limit (hash-ref input 'limit 100))
     (define rows
       (if vehicle-id
           (query-rows conn
             "SELECT event_id, vehicle_id, type, payload, received FROM event
              WHERE vehicle_id = $1 ORDER BY received DESC, rowid DESC LIMIT $2" vehicle-id limit)
           (query-rows conn
             "SELECT event_id, vehicle_id, type, payload, received FROM event
              ORDER BY received DESC, rowid DESC LIMIT $1" limit)))
     (hasheq 'events
             (for/list ([row (in-list rows)])
               (match-define (vector id v type payload received) row)
               (hasheq 'event-id id
                       'vehicle-id v
                       'type type
                       'payload (string->jsexpr payload)
                       'received received))))))

;; Lists the vehicles that are online.
(define op-session-list
  (operation
   'session-list 'read '()
   "List the vehicles that are online with the peer they connect from."
   (hasheq 'sessions "array of session")
   (lambda (input)
     (hasheq 'sessions
             (for/list ([s (in-list (sessions-list))])
               (hasheq 'vehicle-id (session-vehicle-id s)
                       'peer (session-peer s)
                       'certificate-subject (session-subject s)))))))

;; Creates a signing key: a fresh seed written to a new file readable
;; by the owner only. Returns the public key the vehicles verify with.
(define op-signing-key-create
  (operation
   'signing-key-create 'admin
   (list (field 'output #t non-empty? "string" "New file the seed is written to, 64 hex digits"))
   "Create a signing key: a fresh seed written to a new file readable by the owner only."
   (hasheq 'output "string" 'public-key "string")
   (lambda (input)
     (define out (hash-ref input 'output))
     (define seed (crypto-random-bytes 32))
     (with-handlers ([exn:fail:filesystem? (lambda (e) (fail 'conflict "output ~a exists" out))])
       (with-output-to-file out #:exists 'error
         (lambda () (display (bytes->hex seed)))))
     (unless (eq? (system-type) 'windows)
       (file-or-directory-permissions out #o600))
     (hasheq 'output out 'public-key (bytes->hex (ed25519-public-key seed))))))

;; The operations of the channel, in the order of the documentation.
(define channel-operations
  (list op-command-list
        op-command-show
        op-command-create
        op-command-cancel
        op-event-list
        op-session-list
        op-signing-key-create))
