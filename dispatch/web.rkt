; dispatch/web.rkt
;
; HTTP adapter. A thin layer over the operation table: every request maps to
; one operation, the adapter only runs the operation and writes its result as
; JSON. No use case logic lives here.
;
; The REST API maps every request to one operation of the table: GET
; /operations describes the table, POST /operations/<name> runs one with the
; JSON body as the input and the bearer token's role as the role of the
; call. The health check and the package download need no token. The
; console arrives with stage 3 on top of the same dispatcher.

#lang racket/base

(require json
         net/url
         racket/async-channel
         racket/contract
         racket/file
         racket/format
         racket/match
         web-server/http
         web-server/http/response
         web-server/web-server
         "software.rkt"
         (rename-in "table.rkt" [call run-operation] [table->jsexpr table-description])
         "token.rkt"
         "version.rkt")

(provide start-web
         (struct-out web-server)
         web-stop
         web-health-url
         current-rest-operations)

;; A running HTTP server: the base URL it listens on and a stop function.
(struct web-server (url stop) #:transparent)

;; Health check: the backend and contract versions, no storage access.
(define (health req)
  (response/jsexpr
   (hasheq 'backend dispatch-version
           'contract-version contract-version)))

;; Whether the three path elements are plain names: no slash, no
;; dot-dot, nothing that could leave the package directory.
(define (plain-name? s)
  (and (string? s)
       (regexp-match? #px"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$" s)
       (not (regexp-match? #px"\\.\\." s))))

;; The directory of a registered package, #f when there is none.
(define (registered-directory software-id version)
  (with-handlers ([exn:fail? (lambda (e) #f)])
    (package-directory software-id version)))

;; Serves one image of a registered package to a vehicle. Only the
;; images the manifest lists are reachable, so nothing outside the
;; package directory can be read through this path.
(define (package-file software-id version image)
  (define not-found (response/jsexpr #:code 404 (hasheq 'error "not-found")))
  (define dir
    (and (plain-name? software-id) (plain-name? version) (plain-name? image)
         (registered-directory software-id version)))
  (define listed
    (and dir
         (member image
                 (map (lambda (c) (hash-ref c 'image))
                      (package-components software-id version)))))
  (if (not listed)
      not-found
      (serve-image (build-path dir image))))

;; The bytes of an image as a response.
(define (serve-image path)
  (define bytes (file->bytes path))
  (response/output
   #:code 200
   #:headers (list (header #"Content-Type" #"application/octet-stream")
                   (header #"Content-Length" (string->bytes/latin-1 (number->string (bytes-length bytes)))))
   (lambda (out) (write-bytes bytes out))))

;; The operations the REST adapter runs; `serve` binds them. The REST API
;; never runs `serve` itself: starting a second server from inside the
;; running one is not a use case of the API.
(define current-rest-operations (make-parameter '()))

;; The HTTP status of an error code. Codes that name the request's fault
;; stay in the 4xx range, the rest means the backend failed.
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

;; The JSON body of a failed operation: the code and the message.
(define (error-response e)
  (response/jsexpr #:code (status-of (dispatch-error-code e))
                   (hasheq 'error (symbol->string (dispatch-error-code e))
                           'message (dispatch-error-message e))))

;; The bearer token of a request, #f when the header is absent or not a
;; bearer header.
(define (bearer req)
  (define h (headers-assq* #"Authorization" (request-headers/raw req)))
  (match (and h (regexp-match #px"^Bearer (\\S+)$" (bytes->string/utf-8 (header-value h))))
    [(list _ token) token]
    [_ #f]))

;; The JSON object of a request body. An empty body is an empty input.
(define (body-input req)
  (define body (request-post-data/raw req))
  (cond
    [(or (not body) (zero? (bytes-length body))) (hasheq)]
    [else
     (define input (with-handlers ([exn:fail? (lambda (e)
                                                  (fail 'invalid-argument "body is not JSON: ~a" (exn-message e)))])
                     (read-json (open-input-bytes body))))
     (unless (hash? input)
       (fail 'invalid-argument "body must be a JSON object"))
     input]))

;; Runs one operation for the role of the request's token and writes the
;; result as JSON. The role of the token is decided before the operation
;; is looked up, so an unknown operation needs a valid token too.
(define (run-rest name req)
  (define token (bearer req))
  (define role (and token (token-role token)))
  (unless role
    (fail 'unauthorized "bearer token missing, unknown or revoked"))
  (define ops (filter (lambda (op) (not (eq? (operation-name op) 'serve)))
                      (current-rest-operations)))
  (response/jsexpr (run-operation ops name (body-input req) #:role role)))

;; Routes one request. Unknown paths answer 404 with a JSON body so that
;; an agent always gets a parseable body; a known path with the wrong
;; method answers 405.
(define (route req)
  (define raw-method (request-method req))
  (define method (if (bytes? raw-method) (string->symbol (bytes->string/latin-1 raw-method)) raw-method))
  (define (method-not-allowed)
    (response/jsexpr #:code 405 (hasheq 'error "method-not-allowed")))
  (match (map path/param-path (url-path (request-uri req)))
    [(list "healthz") (health req)]
    [(list "operations")
     (if (eq? method 'GET)
         (response/jsexpr (table-description (filter (lambda (op) (not (eq? (operation-name op) 'serve)))
                                                 (current-rest-operations))
                                         dispatch-version contract-version))
         (method-not-allowed))]
    [(list "operations" name)
     (if (eq? method 'POST)
         (run-rest name req)
         (method-not-allowed))]
    [(list "packages" software-id version image)
     (if (memq method '(GET HEAD))
         (package-file software-id version image)
         (method-not-allowed))]
    [_ (response/jsexpr #:code 404 (hasheq 'error "not-found"))]))

;; Handler of one connection: a failed operation answers with its code,
;; any other failure becomes a 500 with a JSON body.
(define (handle req)
  (with-handlers ([dispatch-error? error-response]
                  [exn:fail? (lambda (e)
                               (log-error "dispatch: request failed: ~a" (exn-message e))
                               (response/jsexpr #:code 500 (hasheq 'error "internal")))])
    (route req)))

;; serve takes a raw dispatcher: it only hands over the connection and the
;; request, the response has to be written by this side. The method is passed
;; along so that HEAD answers the headers without a body.
(define (serve-request conn req)
  (output-response/method conn (handle req) (request-method req)))

;; Starts the HTTP server on `port` (0 picks a free port) and returns the
;; handle. The server runs in its own custodian until web-stop is called.
(define (start-web #:port port)
  (define confirmation (make-async-channel))
  (define custodian (make-custodian))
  (define stop
    (parameterize ([current-custodian custodian])
      (serve #:port port
             #:confirmation-channel confirmation
             #:dispatch serve-request)))
  (define actual (async-channel-get confirmation))
  (web-server (format "http://127.0.0.1:~a/" actual)
              (lambda ()
                (stop)
                (custodian-shutdown-all custodian))))

;; Stops a server started with start-web and closes its connections.
(define (web-stop server)
  (define done (make-channel))
  (define stopper (thread (lambda ()
                            ((web-server-stop server))
                            (channel-put done #t))))
  (unless (sync/timeout 10 done)
    (kill-thread stopper)
    (custodian-shutdown-all (current-custodian))))
;; URL of the health check.
(define (web-health-url server)
  (string-append (web-server-url server) "healthz"))