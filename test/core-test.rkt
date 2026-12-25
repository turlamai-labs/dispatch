; test/core-test.rkt
;
; Table-level tests: every operation of the table is documented, roles and
; inputs are checked before an operation runs, version reports the right
; numbers, serve opens the database and answers the health check.

#lang racket/base

(require json
         net/url
         racket/file
         racket/list
         racket/path
         racket/string
         (except-in rackunit fail)
         "../dispatch/core.rkt"
         "../dispatch/main.rkt"
         "../dispatch/store.rkt"
         "../dispatch/version.rkt")

;; The repository root: the first directory up from the current one that
;; holds dispatch/core.rkt, so the suite runs from the root or from test/.
;; The parent directory without a trailing slash, #f at the filesystem root.
(define (parent-dir dir)
  (define text (path->string dir))
  (define trimmed (if (and (> (string-length text) 1) (string-suffix? text "/"))
                      (substring text 0 (sub1 (string-length text)))
                      text))
  (define last-slash (car (regexp-match-positions #rx"/[^/]*$" trimmed)))
  (define slash (car last-slash))
  (and (positive? slash) (substring trimmed 0 slash)))

(define (root)
  (let loop ([dir (current-directory)])
    (cond
      [(file-exists? (build-path dir "dispatch" "core.rkt")) dir]
      [else (define parent (parent-dir dir))
            (unless parent (error 'root "no repository root above ~a" dir))
            (loop parent)])))

(define tmp (make-temporary-file "dispatch-test-~a"))
(delete-file tmp)
(make-directory tmp)

;; Reads the operation table of docs/agent.md: rows "| `name` | ... | role |".
(eprintf "stage: docs")
(define (documented-rows)
  (for/list ([line (in-list (file->lines (build-path (root) "docs" "agent.md")))]
            #:when (regexp-match? #px"^\\| `[a-z-]+` \\|" line))
    (map string-trim (string-split line "|"))))

(define (documented-name row)
  (string-trim (first row) "`"))

(define (documented-role row)
  (last row))

(eprintf "stage: rows")
(define rows (documented-rows))
(eprintf "stage: names ~a" (map documented-name rows))
;; The documented table lists exactly the operations of the code, with the
;; same roles and the same input fields.
(check-equal? (map documented-name (documented-rows))
              (map (compose symbol->string operation-name) (operations)))
(for ([row (in-list (documented-rows))]
      [op (in-list (operations))])
  (check-equal? (documented-role row) (symbol->string (operation-role op)))
  (for ([f (in-list (operation-input op))])
    (check-true (regexp-match? (regexp (format "`~a`" (field-name f))) (second row))
                (format "field ~a of ~a is not documented" (field-name f) (operation-name op)))))

;; Every operation documents the shared error codes.
(for ([op (in-list (operations))])
  (define errors (hash-ref (operation->jsexpr op) 'errors))
  (for ([code (in-list '("unknown-operation" "permission-denied" "invalid-argument" "not-ready" "not-found" "conflict" "internal"))])
    (check-not-false (member code errors))))

(eprintf "stage: roles")
;; Roles are ordered; an unknown role satisfies nothing.
(check-true (role>=? 'admin 'read))
(check-true (role>=? 'operator 'read))
(check-false (role>=? 'read 'admin))
(check-false (role>=? 'nobody 'read))

(eprintf "stage: version")
;; version: the numbers of version.rkt, open to the weakest role.
(define v (call "version" (hash) #:role 'read))
(check-equal? (hash-ref v 'version) dispatch-version)
(check-equal? (hash-ref v 'contract-version) contract-version)

(eprintf "stage: errors")
;; Error codes: unknown operation, weak role, missing and mistyped input.
(check-exn #rx"unknown-operation" (lambda () (call "nope" (hash))))
(check-exn #rx"permission-denied" (lambda () (call 'serve (hash) #:role 'operator)))
(check-exn #rx"invalid-argument: field port is required"
           (lambda () (call 'serve (hash 'channel-port 0 'db "x") #:role 'admin)))
(check-exn #rx"invalid-argument: field port must be a integer"
           (lambda () (call 'serve (hash 'port 70000 'channel-port 0 'db "x") #:role 'admin)))
(check-exn #rx"invalid-argument: field db must be a string"
           (lambda () (call 'serve (hash 'port 8080 'channel-port 0 'db 7) #:role 'admin)))

(eprintf "stage: table")
;; The table prints as JSON for --help and the REST API.
(define table (string->jsexpr (jsexpr->string (table->jsexpr))))
(check-equal? (hash-ref table 'roles) '("read" "operator" "admin"))
(check-equal? (map (lambda (o) (hash-ref o 'name)) (hash-ref table 'operations))
              (quote ("version" "serve" "vehicle-list" "vehicle-show" "vehicle-create"
                        "group-list" "group-show" "group-create"
                        "package-list" "package-show" "package-register"
                        "command-list" "command-show" "command-create" "command-cancel"
                        "event-list" "session-list" "signing-key-create"
                        "campaign-list" "campaign-show" "campaign-create" "campaign-start" "campaign-advance"
                        "campaign-pause" "campaign-resume" "campaign-cancel" "campaign-rollback"
                        "diag-session-create" "diag-session-list" "diag-session-show" "diag-session-close"
                        "diag-request-create" "diag-request-show"
                        "token-create" "token-list" "token-revoke")))

(eprintf "stage: tmp")
;; serve: the database is created with the current schema, the packages
;; directory exists and the health check answers both versions.
(define db-path (build-path tmp "state" "dispatch.db"))
(define packages (build-path tmp "packages"))
(eprintf "stage: serve")
(define result (call (quote serve) (hash 'port 0 'channel-port 0 'db (path->string db-path) 'packages-dir (path->string packages))
                     #:role 'admin))
(check-true (string-prefix? (hash-ref result 'url) "http://127.0.0.1:"))
(check-true (exact-positive-integer? (hash-ref result 'channel-port)))
(check-true (file-exists? db-path))
(check-true (directory-exists? packages))

;; Reads a JSON body from `url` with a time limit, so that a server that
;; never answers fails the test instead of hanging it. An impure port
;; starts with the response headers, which are purged first.
(define (get-json url)
  (define answer (box 'pending))
  (define client (thread (lambda ()
                           (with-handlers ([exn:fail? (lambda (e) (set-box! answer (exn-message e)))])
                             (define in (get-impure-port (string->url url)))
                             ;; Skip the response headers up to the blank line.
                             (let skip ()
                               (define line (read-line in))
                               (unless (or (eof-object? line) (regexp-match? #px"^\r?$" line))
                                 (skip)))
                             (set-box! answer (read-json in))))))
  (let wait ([guard 0])
    (when (and (eq? (unbox answer) 'pending) (< guard 100))
      (sleep 0.1)
      (wait (add1 guard))))
  (when (eq? (unbox answer) 'pending)
    (kill-thread client)
    (fail (format "no answer from ~a within 10 s" url)))
  (unbox answer))

(eprintf "stage: health check")
(define health (get-json (string-append (hash-ref result 'url) "healthz")))
(check-equal? (hash-ref health 'backend) dispatch-version)
(check-equal? (hash-ref health 'contract-version) contract-version)

;; An unknown path answers 404 with a JSON body.
(check-equal? (get-json (string-append (hash-ref result 'url) "nothing")) (hasheq 'error "not-found"))

(eprintf "stage: stop")
(serve-stop)
(eprintf "stage: stopped")

;; Opening the same database again finds the schema version written before.
(define store (open-store db-path))
(check-equal? (store-schema-version store) 7)
(store-close store)
