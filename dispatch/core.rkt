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
         "fleet.rkt"
         "software.rkt"
         "store.rkt"
         (rename-in "table.rkt" [call run-operation] [table->jsexpr table-description])
         "version.rkt"
         "web.rkt")

(provide (struct-out operation)
         (struct-out field)
         operations
         operation-of
         operation->jsexpr
         table->jsexpr
         call
         error-codes
         roles
         role>=?
         fail
         serve-stop)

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
;; Starts the HTTP server with its storage.

(define (directory? v)
  (and (string? v) (not (equal? (string-trim v) ""))))

(define serve-state #f)

(define op-serve
  (operation
   'serve 'admin
   (list (field 'port #t (lambda (v) (and (exact-integer? v) (<= 0 v 65535))) "integer" "TCP port of the HTTP server, 0 picks a free port")
         (field 'db #t directory? "string" "Path of the SQLite file, created when missing")
         (field 'packages-dir #f directory? "string" "Directory holding the uploaded packages"))
   "Open the database and serve HTTP until stopped."
   (hasheq 'url "string")
   (lambda (input)
     (define packages (hash-ref input 'packages-dir #f))
     (when packages (make-directory* packages))
     (current-packages-dir packages)
     (define store (open-store (hash-ref input 'db)))
     (define server (start-web #:port (hash-ref input 'port)))
     (set! serve-state (cons server store))
     (current-store store)
     (hasheq 'url (web-server-url server)))))

;; Stops a running serve and closes its store.
(define (serve-stop)
  (when serve-state
    (match-define (cons server store) serve-state)
    (current-store #f)
    (current-packages-dir #f)
    (web-stop server)
    (store-close store)
    (set! serve-state #f)))

;; The table. Order is the order of the documentation.
(define (operations)
  (list* op-version op-serve (append fleet-operations software-operations)))

;; Returns the operation of `name`, #f when there is none.
(define (operation-of name)
  (findf (lambda (op) (eq? (operation-name op) name)) (operations)))

;; JSON description of the whole table.
(define (table->jsexpr)
  (table-description (operations) dispatch-version contract-version))

;; Runs one operation of the table for `role`.
(define (call name input #:role [role 'read])
  (run-operation (operations) name input #:role role))
