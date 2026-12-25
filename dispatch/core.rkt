; dispatch/core.rkt
;
; The operation table of the backend: the operations of the core (version,
; serve) followed by the operations of the domain modules. The CLI, the REST
; API and the console are thin adapters over this table and hold no logic
; of their own.
;
; A caller runs an operation with `call`:
;
;   (call "version" (hash) #:role 'read)     => (hash 'version "0.1.0" ...)
;
; `call` checks the role and the input against the table before the
; operation runs, so an adapter can only pass data through. The mechanics
; of the table live in dispatch/table.rkt.

#lang racket/base

(require racket/contract
         racket/file
         racket/list
         racket/match
         racket/string
         "channel.rkt"
         "fleet.rkt"
         "ota.rkt"
         "rdiag.rkt"
         "software.rkt"
         "store.rkt"
         "token.rkt"
         (rename-in "table.rkt" [call run-operation] [table->jsexpr table-description])
         "version.rkt"
         "web.rkt")

(provide (struct-out operation)
         (struct-out field)
         (struct-out dispatch-error)
         operations
         operation-of
         operation->jsexpr
         table->jsexpr
         call
         error-codes
         roles
         role>=?
         fail
         serve-stop
         current-signing-key
         current-heartbeat-ms
         current-rest-operations)

;; ---------------------------------------------------------------- version
;; Reports the backend and contract versions.

(define op-version
  (operation
   'version 'read '()
   "Report the backend version and the contract version it speaks with the vehicle."
   (hasheq 'version "string" 'contract-version "integer")
   (lambda (input)
     (hasheq 'version dispatch-version
             'contract-version contract-version))))

;; ----------------------------------------------------------------- serve
;; Starts the HTTP server and the vehicle channel with their storage.

(define (directory? v)
  (and (string? v) (not (equal? (string-trim v) ""))))

(define (port-number? v)
  (and (exact-integer? v) (<= 0 v 65535)))

(define serve-state #f)

(define op-serve
  (operation
   'serve 'admin
   (list (field 'port #t port-number? "integer" "TCP port of the HTTP server, 0 picks a free port")
         (field 'db #t directory? "string" "Path of the SQLite file, created when missing")
         (field 'channel-port #t port-number? "integer" "TCP port of the vehicle channel, 0 picks a free port")
         (field 'packages-dir #f directory? "string" "Directory holding the uploaded packages")
         (field 'signing-key #f directory? "string" "File holding the 64 hex digits of the seed commands are signed with")
         (field 'heartbeat #f (lambda (v) (and (exact-integer? v) (<= 500 v 3600000))) "integer" "Heartbeat in milliseconds announced to the vehicles, 10000 by default")
         (field 'tls-cert #f directory? "string" "Server certificate of the channel; turns the channel into TLS")
         (field 'tls-key #f directory? "string" "Key of the server certificate")
         (field 'tls-ca #f directory? "string" "CA that issued the device certificates; every client has to present one")
         (field 'download-base #f directory? "string" "Base URL the vehicles download the images from; default the URL of this server"))
   "Open the database and serve HTTP and the vehicle channel until stopped."
   (hasheq 'url "string" 'channel-port "integer")
   (lambda (input)
     (define packages (hash-ref input 'packages-dir #f))
     (when packages (make-directory* packages))
     (current-packages-dir packages)
     (define tls (map (lambda (k) (hash-ref input k #f)) '(tls-cert tls-key tls-ca)))
     (unless (or (andmap values tls) (not (ormap values tls)))
       (fail 'invalid-argument "tls-cert, tls-key and tls-ca go together"))
     (define key (hash-ref input 'signing-key #f))
     (current-signing-key (if key (read-signing-key key) #f))
     (current-heartbeat-ms (hash-ref input 'heartbeat 10000))
     (define store (open-store (hash-ref input (quote db))))
     (current-store store)
     ;; The REST API runs the same table as the CLI. The parameters must be
     ;; set before the server starts: its threads inherit them at creation.
     (current-rest-operations (operations))
     (define server (start-web #:port (hash-ref input (quote port))))
     ;; The vehicles download the images from this server unless the
     ;; operator names another address in front of it.
     (define base (string-append (hash-ref input 'download-base (web-server-url server))
                                 (if (regexp-match? #rx"/$" (hash-ref input 'download-base (web-server-url server)))
                                     "" "/")))
     (current-download-base base)
     ;; The OTA and diagnostic modules follow the events of the channel; the session
     ;; threads inherit these parameters.
     (define channel
       (parameterize ([current-event-hook (compose-event-hooks ota-event! rdiag-event!)]
                       [current-hello-hook ota-vehicle-online!]
                       [current-command-sent-hook rdiag-sent!])
         (start-channel #:port (hash-ref input 'channel-port)
                        #:tls-cert (first tls)
                        #:tls-key (second tls)
                        #:tls-ca (third tls))))
     (set! serve-state (cons server (cons channel store)))
     (hasheq 'url (web-server-url server)
             'channel-port (channel-server-port channel)))))

;; Stops a running serve and closes its store.
(define (serve-stop)
  (when serve-state
    (match-define (cons server (cons channel store)) serve-state)
    (current-store #f)
    (current-packages-dir #f)
    (current-signing-key #f)
    (current-rest-operations '())
    (web-stop server)
    (channel-stop channel)
    (store-close store)
    (set! serve-state #f)))

;; The table. Order is the order of the documentation.
(define (operations)
  (list* op-version op-serve (append fleet-operations software-operations channel-operations ota-operations rdiag-operations token-operations)))

;; Returns the operation of `name`, #f when there is none.
(define (operation-of name)
  (findf (lambda (op) (eq? (operation-name op) name)) (operations)))

;; JSON description of the whole table.
(define (table->jsexpr)
  (table-description (operations) dispatch-version contract-version))

;; Runs one operation of the table for `role`.
(define (call name input #:role [role 'read])
  (run-operation (operations) name input #:role role))

;; One event hook that runs every module hook in turn; a hook that fails
;; is logged by the channel and does not stop the others.
(define (compose-event-hooks . hooks)
  (lambda (vehicle-id type payload)
    (for ([hook (in-list hooks)])
      (with-handlers ([exn:fail? (lambda (e)
                                   (log-error "dispatch: event hook failed: ~a" (exn-message e)))])
        (hook vehicle-id type payload)))))
