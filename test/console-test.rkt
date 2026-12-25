; test/console-test.rkt
;
; Web console tests: the pages are server-rendered HTML behind a token
; cookie, every form carries the CSRF field, a POST without it is refused,
; a form creates the same record as the REST API, and the sign-out clears
; the cookie. No token, no page: the browser is sent to the sign-in page.

#lang racket/base

(require net/http-client
         net/url
         racket/file
         racket/format
         racket/list
         racket/port
         racket/string
         (except-in rackunit fail)
         "../dispatch/core.rkt"
         "../dispatch/main.rkt")

;; The repository root: the first directory up from the current one that
;; holds dispatch/core.rkt.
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

(define tmp (make-temporary-file "dispatch-console-~a"))
(delete-file tmp)
(make-directory tmp)

;; One request with raw headers: returns status, header lines and the body.
(define (fetch base method path [form #f] [cookie #f])
  (define u (string->url base))
  (define target (string-append "/" (string-trim path "/")))
  (define headers (append (if cookie (list (format "Cookie: dpt_console=~a" cookie)) '())
                          (if form (list "Content-Type: application/x-www-form-urlencoded") '())))
  (define data (and form (string->bytes/utf-8 (form-encode form))))
  (define-values (status lines in)
    (http-sendrecv (url-host u) target #:method method #:port (url-port u)
                   #:headers headers #:data data))
  (define body (port->string in))
  (close-input-port in)
  (list (substring (bytes->string/latin-1 status) 9 12)
        (map bytes->string/latin-1 lines)
        body))

;; Form encoding: the values used here are ASCII, so every other byte
;; becomes %XX.
(define (form-escape s)
  (apply string-append
         (for/list ([c (in-string s)])
           (if (or (char-alphabetic? c) (char-numeric? c) (memq c '(#\- #\_ #\.)))
               (string c)
               (format "%~a" (number->string (char->integer c) 16))))))

(define (form-encode fields)
  (string-join (for/list ([f (in-list fields)])
                 (format "~a=~a" (car f) (form-escape (cdr f))))
               "&"))

(define (get base path [cookie #f]) (fetch base "GET" path #f cookie))
(define (post base path form cookie) (fetch base "POST" path form cookie))

;; The cookie of a sign-in response.
(define (cookie-of response)
  (define line (findf (lambda (l) (string-prefix? l "Set-Cookie: dpt_console=")) (cadr response)))
  (and line (regexp-replace #rx"^Set-Cookie: dpt_console=([^;]*).*$" line "\\1")))

;; The CSRF field of a page, read from the hidden input.
(define (csrf-of-page html)
  (define m (regexp-match #px"name=\"csrf\" value=\"([0-9a-f]+)\"" html))
  (and m (cadr m)))

(eprintf "stage: serve")
(define db-path (build-path tmp "state" "dispatch.db"))
(define result (call 'serve (hash 'port 0 'channel-port 0 'db (path->string db-path)) #:role 'admin))
(define base (hash-ref result 'url))

;; Without a session the console pages redirect to the sign-in page, which
;; is the only page that renders for everyone.
(eprintf "stage: anonymous")
(check-equal? (car (get base "console")) "303")
(check-not-false (member "Location: /console/login" (cadr (get base "console"))))
(check-equal? (car (get base "console/login")) "200")
(check-true (regexp-match? #px"Sign in" (caddr (get base "console/login"))))
(check-true (regexp-match? #px"HttpOnly" (caddr (get base "console/login"))))
(check-equal? (car (get base "console/nothing")) "303")

;; An unknown token is refused on the sign-in page.
(define bad (post base "console/login" '(("token" . "dpt_bogus")) #f))
(check-equal? (car bad) "401")
(check-true (regexp-match? #px"Unknown or revoked token" (caddr bad)))

;; A real token signs in: the cookie is HttpOnly, scoped to /console and
;; never appears in the page.
(eprintf "stage: sign in")
(define created (call 'token-create (hash 'name "operator" 'role "operator") #:role 'admin))
(define operator (hash-ref created 'token))
(define signed-in (post base "console/login" (list (cons "token" operator)) #f))
(check-equal? (car signed-in) "303")
(define cookie (cookie-of signed-in))
(check-true (and cookie (string=? cookie operator)))
(define set-cookie (findf (lambda (l) (string-prefix? l "Set-Cookie:")) (cadr signed-in)))
(check-true (regexp-match? #px"HttpOnly" set-cookie))
(check-true (regexp-match? #px"SameSite=Strict" set-cookie))
(check-true (regexp-match? #px"Path=/console" set-cookie))

;; The overview and the list pages render with the session.
(eprintf "stage: pages")
(define overview (get base "console" cookie))
(check-equal? (car overview) "200")
(check-true (regexp-match? #px"Overview" (caddr overview)))
(check-false (regexp-match? (regexp operator) (caddr overview)))
(for ([path (in-list '("console/vehicles" "console/groups" "console/packages"
                       "console/campaigns" "console/diagnostics"))])
  (define page (get base path cookie))
  (check-equal? (car page) "200" path)
  (check-true (regexp-match? #px"<!DOCTYPE html>" (caddr page)) path))

;; Every page of a signed-in visitor carries the CSRF field; a POST
;; without it is refused and changes nothing.
(eprintf "stage: csrf")
(define csrf (csrf-of-page (caddr (get base "console/vehicles/new" cookie))))
(check-true (and csrf (= (string-length csrf) 64)))
(define forged (post base "console/vehicles/new" '(("vehicle-id" . "forged")) cookie))
(check-equal? (car forged) "403")
(define missing
  (with-handlers ([dispatch-error? values]) (call 'vehicle-show (hash 'vehicle-id "forged") #:role 'admin)))
(check-equal? (dispatch-error-code missing) 'not-found)

;; The form creates the same vehicle the REST API would, and the browser
;; is sent to the vehicle page.
(eprintf "stage: form")
(define created-response
  (post base "console/vehicles/new"
        (list (cons "csrf" csrf) (cons "vehicle-id" "car-7") (cons "vin" "VNTEST00000000001") (cons "hardware" "dev-board"))
        cookie))
(check-equal? (car created-response) "303")
(check-not-false (member "Location: /console/vehicles?ok=Registered+car-7" (cadr created-response)))
(define vehicle (call 'vehicle-show (hash 'vehicle-id "car-7") #:role 'admin))
(check-equal? (hash-ref vehicle 'vin) "VNTEST00000000001")
(define vehicle-page (get base "console/vehicles/car-7" cookie))
(check-equal? (car vehicle-page) "200")
(check-true (regexp-match? #px"VNTEST00000000001" (caddr vehicle-page)))

;; A form with bad input re-renders with the message and keeps the status
;; of the error: a second vehicle with the same id is a conflict.
(define rejected
  (post base "console/vehicles/new"
        (list (cons "csrf" csrf) (cons "vehicle-id" "car-7") (cons "vin" "VNTEST00000000002") (cons "hardware" "dev-board"))
        cookie))
(check-equal? (car rejected) "409")
(check-true (regexp-match? #px"conflict" (caddr rejected)))

;; A read-only visitor sees the pages but the tokens page is refused.
(eprintf "stage: roles")
(define reader-token (hash-ref (call 'token-create (hash 'name "reader" 'role "read") #:role 'admin) 'token))
(define reader-cookie (cookie-of (post base "console/login" (list (cons "token" reader-token)) #f)))
(check-equal? (car (get base "console" reader-cookie)) "200")
(check-equal? (car (get base "console/tokens" reader-cookie)) "403")

;; Signing out clears the cookie and the pages are closed again.
(eprintf "stage: sign out")
(define reader-csrf (csrf-of-page (caddr (get base "console" reader-cookie))))
(define out (post base "console/logout" (list (cons "csrf" reader-csrf)) reader-cookie))
(check-equal? (car out) "303")
(check-not-false (member "Location: /console/login" (cadr out)))
(define cleared (findf (lambda (l) (string-prefix? l "Set-Cookie:")) (cadr out)))
(check-true (regexp-match? #px"dpt_console=;" cleared))

(eprintf "console tests done")
