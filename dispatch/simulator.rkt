; dispatch/simulator.rkt
;
; A vehicle simulator for the channel: a Racket client that behaves like
; `powertrain`'s `Connectivity` module, for the integration tests of the
; backend and for a bench without a vehicle.
;
; It connects, sends `hello`, waits for `welcome`, repeats every event
; until the backend acknowledges it (every heartbeat, at most `retry-max`
; times), verifies every command with the backend's public key and the
; strictly increasing sequence numbers, and hands accepted commands to
; the caller.
;
;   (define sim (simulator-connect #:port 8100
;                                 #:vehicle-id "vehicle-1"
;                                 #:public-key key))
;   (simulator-send! sim "software-report"
;                     (hasheq 'software (list (hasheq 'ecu "soc" 'id "a" 'version "1"))))
;   (define command (sync/timeout 5 (simulator-commands sim)))   ; a hash or eof
;   (simulator-close! sim)

#lang racket/base

(require json
         openssl
         racket/async-channel
         racket/contract
         racket/file
         racket/format
         racket/tcp
         "ed25519.rkt"
         "message.rkt"
         "version.rkt")

(provide (struct-out simulator)
         simulator-connect
         simulator-send!
         simulator-commands
         simulator-rejected
         simulator-close!)

;; One simulated vehicle: its ports, the reader thread, the channel the
;; accepted commands arrive on (eof when the connection ends), the
;; channel the acknowledgements arrive on, the id of the event waiting
;; for its acknowledgement, the number of commands it refused, the
;; public key of the backend and the periods of the welcome.
(struct simulator (in out reader commands acks pending rejected public-key heartbeat retry-max)
  #:transparent)

;; Whether a command verifies the way the vehicle checks it: the
;; signature over the text without the signature member, then a
;; sequence number above the last one accepted.
(define (command-valid? public-key line msg last-sequence)
  (define sequence (hash-ref msg 'sequence #f))
  (and public-key
       (exact-integer? sequence)
       (> sequence last-sequence)
       (ed25519-verify (hex->bytes public-key)
                       (string->bytes/utf-8 (signed-text line))
                       (hex->bytes (hash-ref msg 'signature)))
       sequence))

;; The reader of the simulator: an `ack` frees the pending event, a
;; command that verifies goes to the commands channel, everything else
;; is ignored.
(define (reader-loop sim last-sequence)
  (define line (read-line (simulator-in sim)))
  (cond
    [(eof-object? line) (async-channel-put (simulator-commands sim) eof)]
    [else
     (define msg (parse-message line))
     (cond
       [(not msg) (reader-loop sim last-sequence)]
       [(equal? (hash-ref msg 'type #f) "ack")
        (when (equal? (unbox (simulator-pending sim)) (hash-ref msg 'id))
          (async-channel-put (simulator-acks sim) (hash-ref msg 'id)))
        (reader-loop sim last-sequence)]
       [(hash-has-key? msg 'signature)
        (define sequence (command-valid? (simulator-public-key sim) line msg last-sequence))
        (if sequence
            (begin
              (async-channel-put (simulator-commands sim)
                                 (hasheq 'type (hash-ref msg 'type)
                                         'payload (hash-ref msg 'payload)
                                         'sequence sequence))
              (reader-loop sim sequence))
            (begin
              (set-box! (simulator-rejected sim) (add1 (unbox (simulator-rejected sim))))
              (reader-loop sim last-sequence)))]
       [else (reader-loop sim last-sequence)])]))

;; The TLS client context of the simulator: the CA it trusts and, when
;; the backend requires device certificates, the certificate it presents.
(define (client-context ca cert key)
  (define ctx (ssl-make-client-context 'tls12))
  (ssl-load-verify-source! ctx (path->complete-path ca))
  (when (and cert key)
    (ssl-load-certificate-chain! ctx (path->complete-path cert))
    (ssl-load-private-key! ctx (path->complete-path key)))
  ctx)

;; The hello of the vehicle as the vehicle sends it.
(define (hello-text vehicle-id software)
  (message-text "hello"
                (hasheq 'vehicle-id vehicle-id
                        'contract-version contract-version
                        'software software)))

;; Connects to the backend and waits for the welcome. `public-key` is
;; the 64 hex digits of the backend's signing key; without it every
;; command is refused. `retry-max` is the number of resends of an
;; event before it is dropped, as in the vehicle. With `tls-ca` the
;; simulator connects over TLS trusting that CA, and presents the client
;; certificate when the backend requires one.
(define (simulator-connect #:host [host "127.0.0.1"]
                           #:port port
                           #:vehicle-id vehicle-id
                           #:software [software '()]
                           #:public-key [public-key #f]
                           #:retry-max [retry-max 3]
                           #:tls-ca [ca #f]
                           #:client-cert [cert #f] #:client-key [key #f])
  (define-values (in out)
    (if ca
        (ssl-connect host port (client-context ca cert key))
        (tcp-connect host port)))
  (file-stream-buffer-mode out 'none)
  (fprintf out "~a\n" (hello-text vehicle-id software))
  (flush-output out)
  (define msg (and (sync/timeout 10 in) (parse-message (read-line in))))
  (unless (and msg (equal? (hash-ref msg 'type #f) "welcome"))
    (error 'simulator "no welcome from ~a:~a" host port))
  (define heartbeat (hash-ref (hash-ref msg 'payload) 'heartbeat))
  (define sim
    (simulator in out #f (make-async-channel) (make-async-channel)
               (box #f) (box 0) public-key heartbeat retry-max))
  (define reader
    (thread (lambda ()
              (with-handlers ([exn? (lambda (e) (async-channel-put (simulator-commands sim) eof))])
                (reader-loop sim 0)))))
  (struct-copy simulator sim [reader reader]))

;; Sends an event and waits for its acknowledgement, repeating it every
;; heartbeat up to `retry-max` times like the vehicle. Returns 'ok or
;; 'timeout.
(define (simulator-send! sim type payload)
  (define id (message-id))
  (define text (message-text type payload #:id id))
  (set-box! (simulator-pending sim) id)
  (let send ([attempts 0])
    (fprintf (simulator-out sim) "~a\n" text)
    (flush-output (simulator-out sim))
    (cond
      [(sync/timeout (/ (simulator-heartbeat sim) 1000.0) (simulator-acks sim))
       (set-box! (simulator-pending sim) #f)
       'ok]
      [(< attempts (simulator-retry-max sim)) (send (add1 attempts))]
      [else (set-box! (simulator-pending sim) #f) 'timeout])))

;; Closes the session of the vehicle.
(define (simulator-close! sim)
  (with-handlers ([exn? void])
    (kill-thread (simulator-reader sim))
    (close-input-port (simulator-in sim))
    (close-output-port (simulator-out sim))))
