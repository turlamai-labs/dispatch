; test/rdiag-test.rkt
;
; Tests of the remote diagnostic sessions: the access rules (a read-write
; session needs admin, a request must fall under the resources of the
; session, a read-only session sends no write), the open and close
; commands through the channel, the forwarding of a request and the
; recording of its answer, the audit records and the CLI commands.

#lang racket/base

(require json
         racket/file
         racket/format
         racket/string
         (except-in rackunit fail)
         "../dispatch/core.rkt"
         "../dispatch/simulator.rkt")

(define tmp (make-temporary-file "dispatch-rdiag-~a" 'directory))
(define (tmp-path name) (path->string (build-path tmp name)))

;; Fails with the error code `code`.
(define (check-fails code thunk)
  (define e (with-handlers ([exn:fail? values]) (thunk) #f))
  (check-not-false e)
  (check-true (string-prefix? (exn-message e) (format "~a:" code))
              (format "expected ~a, got ~a" code (exn-message e))))

;; The next command of a simulated vehicle, within 5 seconds.
(define (command-received sim)
  (sync/timeout 5 (simulator-commands sim)))

;; The state of a session.
(define (state-of session-id)
  (hash-ref (hash-ref (call 'diag-session-show (hash 'session-id session-id)) 'session) 'state))

;; The recorded state of a request.
(define (request-state request-id)
  (hash-ref (hash-ref (call 'diag-request-show (hash 'request-id request-id)) 'request) 'state))

(eprintf "stage: setup")
(define signing-key (tmp-path "signing.key"))
(define pk (hash-ref (call 'signing-key-create (hash 'output signing-key) #:role 'admin) 'public-key))
(define served
  (call 'serve (hash 'port 0 'channel-port 0 'db (tmp-path "rdiag.db") 'heartbeat 1000
                     'signing-key signing-key)
        #:role 'admin))
(define channel-port (hash-ref served 'channel-port))
(void (call 'vehicle-create (hash 'vehicle-id "veh-a" 'vin "LSVAA1234ABC56780" 'hardware "board-a")
            #:role 'admin))
(define sim (simulator-connect #:port channel-port #:vehicle-id "veh-a" #:public-key pk))

(eprintf "stage: access")
;; A read-write session needs admin; an unknown vehicle or a wrong input is refused.
(check-fails 'permission-denied
             (lambda ()
               (call 'diag-session-create
                     (hash 'vehicle-id "veh-a" 'engineer "ren.ji" 'mode "read-write"
                           'resources (list "/vehicle"))
                     #:role 'operator)))
(check-fails 'not-found
             (lambda ()
               (call 'diag-session-create
                     (hash 'vehicle-id "veh-nope" 'engineer "ren.ji" 'mode "read-only"
                           'resources (list "/vehicle"))
                     #:role 'operator)))
(check-fails 'invalid-argument
             (lambda ()
               (call 'diag-session-create
                     (hash 'vehicle-id "veh-a" 'engineer "ren.ji" 'mode "write"
                           'resources (list "/vehicle"))
                     #:role 'operator)))
(check-fails 'invalid-argument
             (lambda ()
               (call 'diag-session-create
                     (hash 'vehicle-id "veh-a" 'engineer "ren.ji" 'mode "read-only"
                           'resources (list "vehicle"))
                     #:role 'operator)))
(check-fails 'permission-denied
             (lambda ()
               (call 'diag-session-create
                     (hash 'vehicle-id "veh-a" 'engineer "ren.ji" 'mode "read-only"
                           'resources (list "/vehicle"))
                     #:role 'read)))

(eprintf "stage: open")
(define s1
  (hash-ref (call 'diag-session-create
                  (hash 'vehicle-id "veh-a" 'engineer "ren.ji" 'mode "read-only"
                        'resources (list "/vehicle" "/vehicle/apps/radar"))
                  #:role 'operator)
            'session-id))
(check-equal? (state-of s1) "opening")
(define open (command-received sim))
(check-equal? (hash-ref open 'type) "open-session")
(check-equal? (hash-ref (hash-ref open 'payload) 'session) s1)
(check-equal? (hash-ref (hash-ref open 'payload) 'mode) "read-only")
(check-equal? (hash-ref (hash-ref open 'payload) 'resources) '("/vehicle" "/vehicle/apps/radar"))
;; One open session per vehicle.
(check-fails 'conflict
             (lambda ()
               (call 'diag-session-create
                     (hash 'vehicle-id "veh-a" 'engineer "ren.ji" 'mode "read-only"
                           'resources (list "/vehicle"))
                     #:role 'operator)))
;; Before the vehicle confirms the session no request goes through.
(check-fails 'conflict
             (lambda ()
               (call 'diag-request-create (hash 'session-id s1 'method "GET" 'path "/vehicle")
                     #:role 'operator)))
(check-equal? (simulator-send! sim "session-opened" (hasheq 'session s1)) 'ok)
(check-equal? (state-of s1) "open")

(eprintf "stage: requests")
;; The path must fall under the resources and a read-only session sends no write.
(check-fails 'permission-denied
             (lambda ()
               (call 'diag-request-create (hash 'session-id s1 'method "GET" 'path "/other/x")
                     #:role 'operator)))
(check-fails 'permission-denied
             (lambda ()
               (call 'diag-request-create (hash 'session-id s1 'method "DELETE" 'path "/vehicle")
                     #:role 'operator)))
(define r1
  (hash-ref (call 'diag-request-create
                  (hash 'session-id s1 'method "GET" 'path "/vehicle/apps/radar/faults?active=true")
                  #:role 'operator)
            'request-id))
(define forwarded (command-received sim))
(check-equal? (hash-ref forwarded 'type) "sovd-request")
(define p (hash-ref forwarded 'payload))
(check-equal? (hash-ref p 'session) s1)
(check-equal? (hash-ref p 'request) r1)
(check-equal? (hash-ref p 'method) "GET")
(check-equal? (hash-ref p 'path) "/vehicle/apps/radar/faults?active=true")
(check-equal? (hash-ref p 'body) "")
;; The answer of the vehicle is recorded as the audit record.
(check-equal? (simulator-send! sim "sovd-response"
                              (hasheq 'session s1 'request r1 'status 200 'body "{\"items\":[]}"))
             'ok)
(define shown (hash-ref (call 'diag-request-show (hash 'request-id r1)) 'request))
(check-equal? (hash-ref shown 'state) "answered")
(check-equal? (hash-ref shown 'status) 200)
(check-equal? (hash-ref shown 'response) "{\"items\":[]}")
(check-not-false (hash-ref shown 'answered))
(check-equal? (length (hash-ref (call 'diag-session-show (hash 'session-id s1)) 'requests)) 1)
(check-fails 'not-found (lambda () (call 'diag-request-show (hash 'request-id "nope"))))

;; A request with a body keeps the body byte for byte.
(define r2
  (hash-ref (call 'diag-request-create
                  (hash 'session-id s1 'method "GET" 'path "/vehicle/apps/radar" 'body "{\"a\":1}")
                  #:role 'operator)
            'request-id))
(check-equal? (hash-ref (hash-ref (command-received sim) 'payload) 'body) "{\"a\":1}")
(check-equal? (simulator-send! sim "sovd-response" (hasheq 'session s1 'request r2 'status 403))
             'ok)
(check-equal? (hash-ref (hash-ref (call 'diag-request-show (hash 'request-id r2)) 'request) 'status)
             403)

;; An answer about an unknown session is ignored: the request stays sent.
;; An answer without a status fails the request instead.
(define r3
  (hash-ref (call 'diag-request-create (hash 'session-id s1 'method "GET" 'path "/vehicle")
                  #:role 'operator)
            'request-id))
(void (command-received sim))
(check-equal? (simulator-send! sim "sovd-response"
                              (hasheq 'session "s-unknown" 'request r3 'status 200))
             'ok)
(check-equal? (request-state r3) "sent")
(check-equal? (simulator-send! sim "sovd-response" (hasheq 'session s1 'request r3)) 'ok)
(check-equal? (request-state r3) "failed")

(eprintf "stage: close")
;; The session is listed while it is open, and no closed one is.
(check-equal? (map (lambda (s) (hash-ref s 'session-id))
                   (hash-ref (call 'diag-session-list (hash 'vehicle-id "veh-a")) 'sessions))
             (list s1))
(check-equal? (hash-ref (call 'diag-session-list (hash 'state "closed")) 'sessions) '())

;; A request queued while the vehicle is away is dropped when the session closes.
(simulator-close! sim)
(define r4
  (hash-ref (call 'diag-request-create (hash 'session-id s1 'method "GET" 'path "/vehicle")
                  #:role 'operator)
            'request-id))
(check-equal? (hash-ref (call 'diag-session-close (hash 'session-id s1) #:role 'operator) 'state)
             "closed")
(check-equal? (state-of s1) "closed")
(check-equal? (request-state r4) "failed")
(check-fails 'conflict (lambda () (call 'diag-session-close (hash 'session-id s1) #:role 'operator)))
(check-fails 'conflict
             (lambda ()
               (call 'diag-request-create (hash 'session-id s1 'method "GET" 'path "/vehicle")
                     #:role 'operator)))
;; The close command is queued and the dropped request was cancelled.
(define pending
  (map (lambda (c) (list (hash-ref c 'type) (hash-ref c 'state)))
       (hash-ref (call 'command-list (hash 'vehicle-id "veh-a")) 'commands)))
(check-not-false (member (list "sovd-request" "cancelled") pending equal?))
(check-not-false (member (list "close-session" "queued") pending equal?))

;; A read-write session is opened as admin; until the vehicle confirms it no
;; request goes through, then a write is allowed and a path outside is not.
(define s2
  (hash-ref (call 'diag-session-create
                  (hash 'vehicle-id "veh-a" 'engineer "ren.ji" 'mode "read-write"
                        'resources (list "/vehicle/apps/radar"))
                  #:role 'admin)
            'session-id))
(check-equal? (state-of s2) "opening")
(check-fails 'conflict
             (lambda ()
               (call 'diag-request-create (hash 'session-id s2 'method "DELETE" 'path "/vehicle")
                     #:role 'admin)))
(define sim-b (simulator-connect #:port channel-port #:vehicle-id "veh-a" #:public-key pk))
(let loop ()
  (define c (command-received sim-b))
  (unless (equal? (hash-ref (hash-ref c 'payload) 'session #f) s2) (loop)))
(check-equal? (simulator-send! sim-b "session-opened" (hasheq 'session s2)) 'ok)
(check-equal? (state-of s2) "open")
(check-fails 'permission-denied
             (lambda ()
               (call 'diag-request-create (hash 'session-id s2 'method "DELETE" 'path "/vehicle/other")
                     #:role 'admin)))
(void (call 'diag-request-create (hash 'session-id s2 'method "DELETE" 'path "/vehicle/apps/radar/faults")
            #:role 'admin))
(check-equal? (hash-ref (hash-ref (command-received sim-b) 'payload) 'method) "DELETE")
;; The vehicle closes the session itself.
(check-equal? (simulator-send! sim-b "session-closed" (hasheq 'session s2)) 'ok)
(check-equal? (state-of s2) "closed")
(define sessions-all (hash-ref (call 'diag-session-list (hash)) 'sessions))
(check-equal? (length (hash-ref (call 'diag-session-list (hash 'state "closed")) 'sessions)) 2)
(check-equal? (length sessions-all) 2)

(simulator-close! sim-b)
(serve-stop)
(delete-directory/files tmp)
(eprintf "rdiag tests done\n")
