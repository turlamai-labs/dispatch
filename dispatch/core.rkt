; dispatch/core.rkt
;
; The operation table. Every use case of the backend is defined here once:
; its name, the structure of its input, its output, the role it needs and
; its error codes. The CLI, the REST API and the console are thin adapters
; over this table and hold no logic of their own.
;
; A caller runs an operation with `call`:
;
;   (call "version" (hash) #:role 'read)     => (hash 'version "0.1.0" ...)
;
; `call` checks the role and the input against the table before the
; operation runs, so an adapter can only pass data through.

#lang racket/base

(require racket/contract
         racket/file
         racket/format
         racket/list
         racket/match
         racket/string
         "version.rkt"
         "store.rkt"
         "web.rkt")

(provide (struct-out operation)
         (struct-out field)
         operations
         operation-of
         operation->jsexpr
         table->jsexpr
         call
         roles
         role>=?
         serve-stop)

;; One input field: name, whether it is required, the predicate it must
;; satisfy, the type name shown in the documentation and a description.
(struct field (name required? predicate type description) #:transparent)

;; One use case: name, the role it needs, its input fields, a short
;; description, the output as a JSON template and the procedure that runs it.
(struct operation (name role input description output procedure) #:transparent)

;; Roles from weakest to strongest. A role satisfies a requirement when it is
;; at least as strong.
(define roles '(read operator admin))

;; Whether `role` is at least as strong as `required`.
(define (role>=? role required)
  (define a (index-of roles role))
  (define b (index-of roles required))
  (and a b (>= a b)))

;; Error codes shared by every operation.
(define error-codes
  '((unknown-operation . "no operation has this name")
    (permission-denied . "the caller's role is not strong enough")
    (invalid-argument . "an input field is missing or has the wrong type")
    (internal . "the operation failed")))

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
     (define store (open-store (hash-ref input 'db)))
     (define server (start-web #:port (hash-ref input 'port)))
     (set! serve-state (cons server store))
     (hasheq 'url (web-server-url server)))))

;; Stops a running serve and closes its store.
(define (serve-stop)
  (when serve-state
    (match-define (cons server store) serve-state)
    (web-stop server)
    (store-close store)
    (set! serve-state #f)))

;; The table. Order is the order of the documentation.
(define (operations)
  (list op-version op-serve))

;; Returns the operation of `name`, #f when there is none.
(define (operation-of name)
  (findf (lambda (op) (eq? (operation-name op) name)) (operations)))

;; JSON description of one input field.
(define (field->jsexpr f)
  (hasheq 'name (symbol->string (field-name f))
          'required (field-required? f)
          'type (field-type f)
          'description (field-description f)))

;; JSON description of an operation: what `--help` and the API print.
(define (operation->jsexpr op)
  (hasheq 'name (symbol->string (operation-name op))
          'role (symbol->string (operation-role op))
          'permission (symbol->string (operation-role op))
          'input (map field->jsexpr (operation-input op))
          'output (operation-output op)
          'errors (map symbol->string (map car error-codes))
          'description (operation-description op)))

;; JSON description of the whole table.
(define (table->jsexpr)
  (hasheq 'version dispatch-version
          'contract-version contract-version
          'roles (map symbol->string roles)
          'operations (map operation->jsexpr (operations))))

;; Validates the input of an operation against its field list. Returns the
;; list of problems; an empty list means the input is valid.
(define (validate op input)
  (unless (hash? input)
    (error 'call "input must be a hash"))
  (append
   (for/list ([f (in-list (operation-input op))]
              #:unless (hash-has-key? input (field-name f))
              #:when (field-required? f))
     (format "field ~a is required" (field-name f)))
   (for/list ([f (in-list (operation-input op))]
              #:when (hash-has-key? input (field-name f))
              #:unless ((field-predicate f) (hash-ref input (field-name f))))
     (format "field ~a must be a ~a" (field-name f) (field-type f)))))

;; Runs one operation for `role`. Raises exn:fail with a message that starts
;; with an error code when the name is unknown, the role is too weak or the
;; input is invalid.
(define (call name input #:role [role 'read])
  (define op (operation-of (if (symbol? name) name (string->symbol name))))
  (unless op
    (error 'call "unknown-operation: ~a" name))
  (unless (role>=? role (operation-role op))
    (error 'call "permission-denied: ~a needs ~a" (operation-name op) (operation-role op)))
  (define problems (validate op input))
  (unless (null? problems)
    (error 'call "invalid-argument: ~a" (string-join (map ~a problems) "; ")))
  ((operation-procedure op) input))
