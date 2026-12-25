; dispatch/web.rkt
;
; HTTP adapter. A thin layer over the operation table: every request maps to
; one operation, the adapter only runs the operation and writes its result as
; JSON. No use case logic lives here.
;
; Stage 0 serves the health check only. The vehicle channel, the REST API and
; the console arrive with stages 1 to 3 on top of the same dispatcher.

#lang racket/base

(require json
         net/url
         racket/async-channel
         racket/contract
         racket/match
         web-server/http
         web-server/http/response
         web-server/web-server
         "version.rkt")

(provide start-web
         (struct-out web-server)
         web-stop
         web-health-url)

;; A running HTTP server: the base URL it listens on and a stop function.
(struct web-server (url stop) #:transparent)

;; Health check: the backend and contract versions, no storage access.
(define (health req)
  (response/jsexpr
   (hasheq 'backend dispatch-version
           'contract-version contract-version)))

;; Routes one request. Unknown paths answer 404 with a JSON body so that an
;; agent always gets a parseable body.
(define (route req)
  (match (map path/param-path (url-path (request-uri req)))
    [(list "healthz") (health req)]
    [_ (response/jsexpr #:code 404 (hasheq 'error "not-found"))]))

;; Handler of one connection: failures become a 500 with a JSON body.
(define (handle req)
  (with-handlers ([exn:fail? (lambda (e)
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
