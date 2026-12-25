; test/api-test.rkt
;
; REST API tests: the operation table is readable without a token, every
; operation runs through POST /operations/<name> with the role of the
; bearer token, tokens are handed out once and stop working when revoked,
; and the CLI manages the tokens too.

#lang racket/base

(require json
         net/http-client

         racket/file
         racket/format
         racket/list
         db
         net/url
         racket/port
         racket/string
         (except-in rackunit fail)
         "../dispatch/core.rkt"
         "../dispatch/main.rkt"
         "../dispatch/store.rkt"
         "../dispatch/token.rkt")

;; The repository root: the first directory up from the current one that
;; holds dispatch/core.rkt, so the suite runs from the root or from test/.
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

(define tmp (make-temporary-file "dispatch-api-~a"))
(delete-file tmp)
(make-directory tmp)

;; One HTTP request to the running server: returns the status code as a
;; string and the JSON body, or the raw text when the body is not JSON.
(define (request base method path [body #f] [token #f])
  (define u (string->url (string-append base (string-trim path "/"))))
  (define target (string-append "/" (string-trim path "/")))
  (define headers (if token (list (format "Authorization: Bearer ~a" token)) '()))
  (define data (if (bytes? body) body (and body (string->bytes/utf-8 (jsexpr->string body)))))
  (define-values (status _ in)
    (if data
        (http-sendrecv (url-host u) target #:method method #:port (url-port u)
                       #:headers (cons "Content-Type: application/json" headers)
                       #:data data)
        (http-sendrecv (url-host u) target #:method method #:port (url-port u)
                       #:headers headers)))
  (define text (port->string in))
  (close-input-port in)
  (cons (substring (bytes->string/latin-1 status) 9 12)
        (with-handlers ([exn:fail? (lambda (e) text)]) (string->jsexpr text))))

(define (post base path body token) (request base "POST" path body token))
(define (get base path [token #f]) (request base "GET" path #f token))

(eprintf "stage: serve")
(define db-path (build-path tmp "state" "dispatch.db"))
(define result (call 'serve (hash 'port 0 'channel-port 0 'db (path->string db-path))
                     #:role 'admin))
(define base (hash-ref result 'url))

;; The table is public and never offers `serve`: starting a second server
;; from inside the running one is not a use case of the API.
(eprintf "stage: table")
(define table (cdr (get base "operations")))
(define names (map (lambda (op) (hash-ref op 'name)) (hash-ref table 'operations)))
(check-not-false (member "version" names))
(check-not-false (member "token-create" names))
(check-false (member "serve" names))
(check-equal? (car (get base "operations")) "200")
(check-equal? (get base "operations/vehicle-list") (cons "405" (hasheq 'error "method-not-allowed")))

;; Without a token, or with an unknown one, nothing runs.
(eprintf "stage: unauthorized")
(check-equal? (post base "operations/vehicle-list" (hasheq) #f)
              (cons "401" (hasheq 'error "unauthorized" 'message "bearer token missing, unknown or revoked")))
(check-equal? (car (post base "operations/vehicle-list" (hasheq) "dpt_bogus"))
              "401")
(check-equal? (car (post base "operations/nothing" (hasheq) #f)) "401")

;; Tokens are created through the table, which the CLI uses too.
(eprintf "stage: tokens")
(define created (call 'token-create (hash 'name "reader" 'role "read") #:role 'admin))
(define reader (hash-ref created 'token))
(check-true (regexp-match? #px"^dpt_[0-9a-f]{64}$" reader))
(check-equal? (hash-ref created 'role) "read")

;; The second token with the same name is a conflict.
(define again
  (with-handlers ([dispatch-error? values]) (call 'token-create (hash 'name "reader" 'role "admin") #:role 'admin)))
(check-equal? (dispatch-error-code again) 'conflict)

;; A read token runs read operations and nothing else.
(eprintf "stage: read token")
(define vehicles (post base "operations/vehicle-list" (hasheq) reader))
(check-equal? (car vehicles) "200")
(check-equal? (cdr vehicles) (hasheq 'vehicles '()))
(define denied (post base "operations/vehicle-create" (hasheq 'vehicle-id "V1" 'vin "LSVAA1234ABC56789" 'hardware "board") reader))
(check-equal? (car denied) "403")
(check-equal? (hash-ref (cdr denied) 'error) "permission-denied")

;; The input of the operation comes from the JSON body.
(eprintf "stage: input")
(define invalid (post base "operations/vehicle-create" (hasheq 'vehicle-id "V1" 'vin "LSVAA1234ABC56789" 'hardware "board" 'extra 1) reader))
(check-equal? (car invalid) "403")
(define admin (hash-ref (call 'token-create (hash 'name "root" 'role "admin") #:role 'admin) 'token))
(define extra (post base "operations/vehicle-create" (hasheq 'vehicle-id "V1" 'vin "LSVAA1234ABC56789" 'hardware "board" 'extra 1) admin))
(check-equal? (car extra) "400")
(check-true (string-contains? (hash-ref (cdr extra) 'message) "extra"))
(check-equal? (car (post base "operations/vehicle-create" (hasheq 'vehicle-id "V1" 'hardware "board") admin)) "400")
(define ok (post base "operations/vehicle-create" (hasheq 'vehicle-id "V1" 'vin "LSVAA1234ABC56789" 'hardware "board") admin))
(check-equal? (car ok) "200")
(check-equal? (hash-ref (cdr ok) 'vehicle-id) "V1")
(check-equal? (car (post base "operations/nothing" (hasheq) admin)) "404")

;; An admin token creates and revokes tokens through the API; the token
;; of the new record is shown once and is not in the list.
(eprintf "stage: token operations over the API")
(define via-api (post base "operations/token-create" (hasheq 'name "operator" 'role "operator") admin))
(check-equal? (car via-api) "200")
(define operator (hash-ref (cdr via-api) 'token))
(define listed (post base "operations/token-list" (hasheq) admin))
(check-equal? (car listed) "200")
(define records (hash-ref (cdr listed) 'tokens))
(check-equal? (sort (map (lambda (t) (hash-ref t 'name)) records) string<?)
              '("operator" "reader" "root"))
(for ([t (in-list records)])
  (check-false (hash-has-key? t 'token))
  (check-false (hash-has-key? t 'token-hash)))
;; The read token was used above: its last use is recorded.
(define reader-record (findf (lambda (t) (equal? (hash-ref t 'name) "reader")) records))
(check-not-false (hash-ref reader-record 'last-used #f))
(check-false (hash-ref reader-record 'revoked #f))
;; The operator token cannot manage tokens.
(check-equal? (car (post base "operations/token-list" (hasheq) operator)) "403")
(define revoked (post base "operations/token-revoke" (hasheq 'name "operator") admin))
(check-equal? (car revoked) "200")
(check-not-false (hash-ref (cdr revoked) 'revoked))
(check-equal? (car (post base "operations/vehicle-list" (hasheq) operator)) "401")
(check-equal? (car (post base "operations/token-revoke" (hasheq 'name "operator") admin)) "404")
(check-equal? (car (post base "operations/token-revoke" (hasheq 'name "nobody") admin)) "404")
;; A revoked name is free for a new token.
(define renewed (post base "operations/token-create" (hasheq 'name "operator" 'role "read") admin))
(check-equal? (car renewed) "200")
(check-false (equal? (hash-ref (cdr renewed) 'token) operator))
;; A body that is not JSON, or not an object, is an invalid argument.
(check-equal? (car (post base "operations/vehicle-list" #"not json" reader)) "400")
(check-equal? (car (post base "operations/vehicle-list" (hasheq) #"dpt_bogus")) "401")
(check-equal? (car (post base "operations/vehicle-list" '("a" "b") reader)) "400")

;; The CLI manages the same records and never prints a token twice.
(eprintf "stage: cli")
(define out (open-output-string))
(parameterize ([current-output-port out])
  (main "token" "list" "--db" (path->string db-path)))
(define cli-list (string->jsexpr (get-output-string out)))
(check-equal? (sort (map (lambda (t) (hash-ref t 'name)) (hash-ref cli-list 'tokens)) string<?)
              '("operator" "reader" "root"))
(define err (open-output-string))
(define code
  (parameterize ([current-error-port err])
    (main "token" "create" "writer")))
(check-equal? code 1)
(check-true (string-contains? (get-output-string err) "--db is required"))

(check-equal? (car (post base "operations/token-revoke" (hasheq 'name "reader") admin)) "200")

(eprintf "stage: stop")
(serve-stop)
(define store (open-store db-path))
(check-equal? (store-schema-version store) 7)
(check-equal? (query-value (store-connection store) "SELECT COUNT(*) FROM api_token WHERE revoked IS NOT NULL") 1)
(store-close store)
(eprintf "api tests done\n")
(delete-directory/files tmp)
