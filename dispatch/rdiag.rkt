; dispatch/rdiag.rkt
;
; Remote diagnostic sessions: an engineer opens a session on one vehicle,
; the backend binds the vehicle's SOVD service (ISO 17978) to that session
; through the channel, forwards every request as a `sovd-request` command
; and records the `sovd-response` event. The backend does not interpret
; the answers: the resource tree lives in the vehicle.
;
; Access: a read-only session needs the operator role, a read-write
; session the admin role; the resources of the session are path prefixes
; and a request outside them is refused before it reaches the vehicle.
; Every session and every request is kept as the audit record.
;
; The channel module calls `rdiag-event!` for every event of a vehicle.

#lang racket/base

(require db
         json
         racket/format
         racket/list
         racket/match
         racket/string
         "channel.rkt"
         "message.rkt"
         "store.rkt"
         "table.rkt"
         "time.rkt")

(provide rdiag-operations
         rdiag-event!
         rdiag-sent!)

;; ------------------------------------------------------------- predicates
;; A session id, a request id or a vehicle id.
(define (identifier? v)
  (and (string? v)
       (regexp-match? #px"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$" v)))

;; The engineer who opens a session: a name of 1 to 64 characters.
(define (engineer? v)
  (and (string? v) (<= 1 (string-length v) 64) (not (equal? (string-trim v) ""))))

;; `read-only` or `read-write`.
(define (mode? v) (member v '("read-only" "read-write")))

;; A resource of a session: an absolute path prefix such as `/vehicle/applications`.
(define (resource? v)
  (and (string? v) (<= 1 (string-length v) 128) (regexp-match? #px"^/[A-Za-z0-9._/-]*$" v)))

(define (resources? v)
  (and (list? v) (<= 1 (length v) 32) (andmap resource? v)))

;; An HTTP method of SOVD.
(define (method? v) (member v '("GET" "POST" "PUT" "PATCH" "DELETE")))

;; The path of one request: absolute, with an optional query.
(define (path? v)
  (and (string? v) (<= 1 (string-length v) 256) (regexp-match? #px"^/[A-Za-z0-9._/?=&%:-]*$" v)))

;; A request body: text up to 4 KiB (one channel line).
(define (body? v)
  (and (string? v) (<= (string-length v) 4096)))

;; The states of a session.
(define (session-state? v) (member v '("opening" "open" "closed" "failed")))

;; ------------------------------------------------------------- access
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

;; Whether a vehicle is registered.
(define (vehicle-exists? conn vehicle-id)
  (not (null? (query-rows conn "SELECT 1 FROM vehicle WHERE vehicle_id = $1" vehicle-id))))

;; The row of a session: id, vehicle, mode, resources, state, engineer,
;; created, opened, closed, detail; or not-found.
(define (session-row conn session-id)
  (define rows
    (query-rows conn
      "SELECT session_id, vehicle_id, mode, resources, state, engineer, created, opened, closed, detail
       FROM diag_session WHERE session_id = $1" session-id))
  (when (null? rows)
    (fail 'not-found "session ~a" session-id))
  (car rows))

;; Fails with conflict unless the session is open.
(define (expect-open conn session-id)
  (define state (vector-ref (session-row conn session-id) 4))
  (unless (equal? state "open")
    (fail 'conflict "session ~a is ~a" session-id state)))

;; One session as JSON.
(define (session-summary row)
  (match-define
    (vector id vehicle-id mode resources state engineer created opened closed detail) row)
  (define (with h k v) (if (and v (not (sql-null? v))) (hash-set h k v) h))
  (foldl (lambda (entry h) (with h (car entry) (cdr entry)))
         (hasheq 'session-id id 'vehicle-id vehicle-id 'mode mode
                 'resources (string->jsexpr resources) 'state state
                 'engineer engineer 'created created)
         `((opened . ,opened) (closed . ,closed) (detail . ,detail))))

;; One request as JSON.
(define (request-summary row)
  (match-define
    (vector id session-id method path body state status response detail created answered) row)
  (define (with h k v) (if (and v (not (sql-null? v))) (hash-set h k v) h))
  (foldl (lambda (entry h) (with h (car entry) (cdr entry)))
         (hasheq 'request-id id 'session-id session-id 'method method 'path path
                 'state state 'created created)
         `((body . ,(and body (not (sql-null? body)) (string->jsexpr body)))
           (status . ,status)
           (response . ,(and response (not (sql-null? response)) (string->jsexpr response)))
           (detail . ,detail)
           (answered . ,answered))))

;; Whether `path` (without its query) falls under one of the resources.
(define (allowed? resources path)
  (define plain (car (string-split path "?")))
  (or (member plain resources)
      (ormap (lambda (r) (string-prefix? plain (string-append (regexp-replace #px"/$" r "") "/"))) resources)))

;; ------------------------------------------------------------- events
;; The channel calls this for every event of a vehicle. `session-opened`
;; and `session-closed` move the session; `sovd-response` settles the
;; request it belongs to. Events about unknown sessions are ignored.
(define (rdiag-event! vehicle-id type payload)
  (define session (hash-ref payload 'session #f))
  (when (identifier? session)
    (define conn (store-connection (require-store)))
    (define known
      (not (null? (query-rows conn "SELECT 1 FROM diag_session WHERE session_id = $1 AND vehicle_id = $2"
                              session vehicle-id))))
    (when known
      (match type
        ["session-opened"
         (query-exec conn
           "UPDATE diag_session SET state = 'open', opened = $1 WHERE session_id = $2 AND state = 'opening'"
           (now-iso) session)]
        ["session-closed"
         (query-exec conn
           "UPDATE diag_session SET state = 'closed', closed = $1 WHERE session_id = $2 AND state <> 'closed'"
           (now-iso) session)
         (cancel-queued! conn session)]
        ["sovd-response"
         (define request (hash-ref payload 'request #f))
         (when (identifier? request)
           (define status (hash-ref payload 'status #f))
           (define ok (and (hash-has-key? payload 'request) (exact-nonnegative-integer? status)))
           (define result
             (query-exec conn
               (string-append
                "UPDATE diag_request SET state = $1, status = $2, response = $3, detail = $4, answered = $5
                 WHERE request_id = $6 AND session_id = $7 AND state IN ('queued', 'sent')")
               (if ok "answered" "failed")
               (if ok status sql-null)
               (if ok (jsexpr->string (hash-ref payload 'body #f)) sql-null)
               (if ok sql-null (format "~a without a status" type))
               (now-iso) request session))
           (void result))]
        [_ (void)]))))

;; The channel calls this for every command written to a vehicle. A
;; `sovd-request` that left the backend moves its request to `sent`,
;; the state in which the answer is expected.
(define (rdiag-sent! vehicle-id type payload)
  (when (equal? type "sovd-request")
    (define request (hash-ref payload 'request #f))
    (when (identifier? request)
      (define conn (store-connection (require-store)))
      (query-exec conn
        "UPDATE diag_request SET state = 'sent'
         WHERE request_id = $1 AND session_id = $2 AND state = 'queued'"
        request (hash-ref payload 'session #f)))))

;; Cancels the requests of a session that were not written to the vehicle yet.
(define (cancel-queued! conn session-id)
  (query-exec conn
    "UPDATE diag_request SET state = 'failed', detail = 'session closed before the request was sent'
     WHERE session_id = $1 AND state = 'queued'" session-id)
  (for ([row (in-list (query-rows conn
                     "SELECT command_id, payload FROM command WHERE state = 'queued' AND type IN ('open-session', 'sovd-request')"))])
    (match-define (vector command-id payload) row)
    (with-handlers ([exn:fail? void])
      (when (equal? (hash-ref (string->jsexpr payload) 'session #f) session-id)
        (query-exec conn "UPDATE command SET state = 'cancelled' WHERE command_id = $1" command-id)))))

;; ------------------------------------------------------------- operations
(define op-diag-session-create
  (operation
   'diag-session-create 'operator
   (list (field 'vehicle-id #t identifier? "string" "Vehicle of the session")
         (field 'engineer #t engineer? "string" "Name of the engineer who opens the session")
         (field 'mode #t mode? "string" "read-only or read-write (the latter needs admin)")
         (field 'resources #t resources? "array of string" "Path prefixes the session may touch"))
   "Open a remote diagnostic session on a vehicle; the backend binds the vehicle's SOVD service to it."
   (hasheq 'session-id "string" 'state "string")
   (lambda (input)
     (define mode (hash-ref input 'mode))
     (unless (or (equal? mode "read-only") (role>=? (current-role) 'admin))
       (fail 'permission-denied "a read-write session needs admin"))
     (define id (message-id))
     (with-transaction
      (lambda (conn)
        (unless (vehicle-exists? conn (hash-ref input 'vehicle-id))
          (fail 'not-found "vehicle ~a" (hash-ref input 'vehicle-id)))
        (define open
          (query-rows conn
            "SELECT session_id FROM diag_session WHERE vehicle_id = $1 AND state IN ('opening', 'open')"
            (hash-ref input 'vehicle-id)))
        (unless (null? open)
          (fail 'conflict "vehicle ~a already has session ~a" (hash-ref input 'vehicle-id)
                (vector-ref (car open) 0)))
        (query-exec conn
          "INSERT INTO diag_session (session_id, vehicle_id, mode, resources, state, engineer, created)
           VALUES ($1, $2, $3, $4, 'opening', $5, $6)"
          id (hash-ref input 'vehicle-id) mode (jsexpr->string (hash-ref input 'resources))
          (hash-ref input 'engineer) (now-iso))))
     (channel-command! (hash-ref input 'vehicle-id) "open-session"
                       (hasheq 'session id 'mode mode 'resources (hash-ref input 'resources)))
     (hasheq 'session-id id 'state "opening"))))

(define op-diag-session-list
  (operation
   'diag-session-list 'read
   (list (field 'vehicle-id #f identifier? "string" "Only the sessions of this vehicle")
         (field 'state #f session-state? "string" "Only the sessions in this state"))
   "List the diagnostic sessions, newest first."
   (hasheq 'sessions "array of session")
   (lambda (input)
     (define conn (store-connection (require-store)))
     (define clauses '("1 = 1"))
     (define args '())
     (for ([k '(vehicle-id state)]
           [c '("vehicle_id = ?" "state = ?")]
           #:when (hash-has-key? input k))
       (set! clauses (cons c clauses))
       (set! args (cons (hash-ref input k) args)))
     (hasheq 'sessions
             (for/list ([row (in-list (apply query-rows conn
                                        (format "SELECT session_id, vehicle_id, mode, resources, state, engineer,
                                                       created, opened, closed, detail FROM diag_session
                                                WHERE ~a ORDER BY created DESC LIMIT 500"
                                                (string-join clauses " AND "))
                                        args))])
               (session-summary row))))))

(define op-diag-session-show
  (operation
   'diag-session-show 'read
   (list (field 'session-id #t identifier? "string" "Id of the session"))
   "Show a session and its requests."
   (hasheq 'session "session" 'requests "array of request")
   (lambda (input)
     (define conn (store-connection (require-store)))
     (hasheq 'session (session-summary (session-row conn (hash-ref input 'session-id)))
             'requests
             (for/list ([row (in-list (query-rows conn
                                   "SELECT request_id, session_id, method, path, body, state, status, response,
                                           detail, created, answered FROM diag_request
                                    WHERE session_id = $1 ORDER BY created" (hash-ref input 'session-id)))])
               (request-summary row))))))

(define op-diag-session-close
  (operation
   'diag-session-close 'operator
   (list (field 'session-id #t identifier? "string" "Id of the session"))
   "Close a session: it ends at once, queued requests are dropped and the vehicle unbinds the resources."
   (hasheq 'session-id "string" 'state "string")
   (lambda (input)
     (define id (hash-ref input 'session-id))
     (define vehicle-id
       (with-transaction
        (lambda (conn)
          (define row (session-row conn id))
          (unless (member (vector-ref row 4) '("opening" "open"))
            (fail 'conflict "session ~a is ~a" id (vector-ref row 4)))
          (cancel-queued! conn id)
          (query-exec conn
            "UPDATE diag_session SET state = 'closed', closed = $1 WHERE session_id = $2"
            (now-iso) id)
          (vector-ref row 1))))
     (channel-command! vehicle-id "close-session" (hasheq 'session id))
     (hasheq 'session-id id 'state "closed"))))

(define op-diag-request-create
  (operation
   'diag-request-create 'operator
   (list (field 'session-id #t identifier? "string" "Id of an open session")
         (field 'method #t method? "string" "HTTP method")
         (field 'path #t path? "string" "Resource path, with an optional query")
         (field 'body #f body? "string" "Request body (JSON text)"))
   "Send one SOVD request through an open session; the answer is recorded, poll `diag-session-show`."
   (hasheq 'request-id "string" 'state "string")
   (lambda (input)
     (define id (message-id))
     (define session-id (hash-ref input 'session-id))
     (define vehicle-id
       (with-transaction
        (lambda (conn)
          (expect-open conn session-id)
          (define row (session-row conn session-id))
          (unless (allowed? (string->jsexpr (vector-ref row 3)) (hash-ref input 'path))
            (fail 'permission-denied "path ~a is outside the resources of session ~a"
           (hash-ref input 'path) session-id))
          (unless (or (equal? (vector-ref row 2) "read-write") (equal? (hash-ref input 'method) "GET"))
            (fail 'permission-denied "a read-only session sends no ~a" (hash-ref input 'method)))
          (query-exec conn
            "INSERT INTO diag_request (request_id, session_id, method, path, body, state, created)
             VALUES ($1, $2, $3, $4, $5, 'queued', $6)"
            id session-id (hash-ref input 'method) (hash-ref input 'path)
            (if (hash-has-key? input 'body) (hash-ref input 'body) sql-null) (now-iso))
          (vector-ref row 1))))
     (channel-command! vehicle-id "sovd-request"
                       (hasheq 'session session-id 'request id 'method (hash-ref input 'method)
                               'path (hash-ref input 'path)
                               'body (if (hash-has-key? input 'body) (hash-ref input 'body) "")))
     (hasheq 'request-id id 'state "queued"))))

(define op-diag-request-show
  (operation
   'diag-request-show 'read
   (list (field 'request-id #t identifier? "string" "Id of the request"))
   "Show one request with its answer, the audit record of a SOVD exchange."
   (hasheq 'request "request")
   (lambda (input)
     (define conn (store-connection (require-store)))
     (define rows
       (query-rows conn
         "SELECT request_id, session_id, method, path, body, state, status, response, detail, created, answered
          FROM diag_request WHERE request_id = $1" (hash-ref input 'request-id)))
     (when (null? rows)
       (fail 'not-found "request ~a" (hash-ref input 'request-id)))
     (hasheq 'request (request-summary (car rows))))))

;; The operations of the remote diagnostic module, in the order of the documentation.
(define rdiag-operations
  (list op-diag-session-create
        op-diag-session-list
        op-diag-session-show
        op-diag-session-close
        op-diag-request-create
        op-diag-request-show))
