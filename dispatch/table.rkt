; dispatch/table.rkt
;
; The operation table mechanics: the shape of one operation, the roles, the
; validation of an input and `call`, which runs one operation for a role.
;
; A caller runs an operation with `call`:
;
;   (call "version" (hash) #:role 'read)     => (hash 'version "0.1.0" ...)
;
; `call` checks the role and the input against the table before the
; operation runs, so an adapter can only pass data through.
;
; The operations themselves are defined by the domain modules (core.rkt,
; fleet.rkt, ...) and assembled by core.rkt.

#lang racket/base

(require racket/contract
         racket/format
         racket/list
         racket/string)

(provide (struct-out operation)
         (struct-out field)
         error-codes
         roles
         role>=?
         operation->jsexpr
         table->jsexpr
         validate
         call
         current-rest-operations
         status-of
         current-role
         (struct-out dispatch-error)
         fail)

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

;; Error codes shared by every operation, in the order of the documentation.
(define error-codes
  '((unknown-operation . "no operation has this name")
    (permission-denied . "the caller's role is not strong enough")
    (invalid-argument . "an input field is missing or has the wrong type")
    (not-ready . "no database is open, run serve or pass a database first")
    (not-found . "no record has this key")
    (conflict . "a record with the same key already exists")
    (rejected . "the signature or a hash of a package does not verify")
    (unauthorized . "no token, or a token that is unknown or revoked")
    (internal . "the operation failed")))

;; A failure of an operation: the error code and the text after the colon.
(struct dispatch-error exn:fail (code message) #:transparent)

;; Raises a failure whose message starts with `code`, followed by a colon.
;; Adapters turn the code into an HTTP status or an exit code.
(define (fail code fmt . args)
  (raise (dispatch-error (format "~a: ~a" code (apply format fmt args))
                         (current-continuation-marks)
                         code
                         (apply format fmt args))))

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
(define (table->jsexpr ops backend-version contract-version)
  (hasheq 'version backend-version
          'contract-version contract-version
          'roles (map symbol->string roles)
          'operations (map operation->jsexpr ops)))

;; Validates the input of an operation against its field list. Returns the
;; list of problems; an empty list means the input is valid. A field that is
;; not in the table is refused too, so that a caller cannot smuggle data past
;; the documented structure.
(define (validate op input)
  (unless (hash? input)
    (error 'call "input must be a hash"))
  (define known (map field-name (operation-input op)))
  (append
   (for/list ([f (in-list (operation-input op))]
              #:unless (hash-has-key? input (field-name f))
              #:when (field-required? f))
     (format "field ~a is required" (field-name f)))
   (for/list ([f (in-list (operation-input op))]
              #:when (hash-has-key? input (field-name f))
              #:unless ((field-predicate f) (hash-ref input (field-name f))))
     (format "field ~a must be a ~a" (field-name f) (field-type f)))
   (for/list ([k (in-hash-keys input)]
              #:unless (memq k known))
     (format "field ~a is not an input of ~a" k (operation-name op)))))

;; The operations the adapters run: the REST API and the console. `serve`
;; binds them before it starts the server; its threads inherit the value.
(define current-rest-operations (make-parameter '()))

;; The HTTP status of an error code, shared by the REST API and the
;; console: codes that name the request's fault stay in the 4xx range, the
;; rest means the backend failed.
(define (status-of code)
  (case code
    [(invalid-argument) 400]
    [(unauthorized) 401]
    [(permission-denied) 403]
    [(unknown-operation not-found) 404]
    [(conflict) 409]
    [(rejected) 422]
    [(not-ready) 503]
    [else 500]))

;; The role of the caller, set by `call` for the operation to inspect when
;; the access depends on the input (a read-write session needs admin).
(define current-role (make-parameter 'read))

;; Runs one operation of `ops` for `role`. Raises a failure whose message
;; starts with an error code when the name is unknown, the role is too weak
;; or the input is invalid.
(define (call ops name input #:role [role 'read])
  (define op (findf (lambda (op) (eq? (operation-name op) (if (symbol? name) name (string->symbol name))))
                    ops))
  (unless op
    (fail 'unknown-operation "~a" name))
  (unless (role>=? role (operation-role op))
    (fail 'permission-denied "~a needs ~a" (operation-name op) (operation-role op)))
  (define problems (validate op input))
  (unless (null? problems)
    (fail 'invalid-argument "~a" (string-join (map ~a problems) "; ")))
  (parameterize ([current-role role])
    ((operation-procedure op) input)))