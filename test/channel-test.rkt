; test/channel-test.rkt
;
; Tests of the channel: a simulator connecting to a backend started in
; this process, the delivery of signed commands (the sequence, the
; signature verified by the vehicle, the refusal of a wrong key), the
; acknowledgement of events and the software they report, the
; replacement of a session, the queue of a vehicle that is offline,
; the cancellation, the resends of an event until the backend
; acknowledges it, TLS with device certificates, the signing key file
; and the CLI commands.

#lang racket/base

(require json
         openssl
         racket/async-channel
         racket/file
         racket/format
         racket/list
         racket/port
         racket/string
         racket/system
         racket/tcp
         (except-in rackunit fail)
         "../dispatch/core.rkt"
         "../dispatch/ed25519.rkt"
         "../dispatch/message.rkt"
         "../dispatch/simulator.rkt"
         "../dispatch/store.rkt")

(define tmp (make-temporary-file "dispatch-channel-~a"))
(delete-file tmp)
(make-directory tmp)
(define (tmp-path name) (path->string (build-path tmp name)))
(define db-path (tmp-path "channel.db"))
(define key-path (tmp-path "signing.key"))

;; Fails with the error code `code`.
(define (check-fails code thunk)
  (define e (with-handlers ([exn:fail? values]) (thunk) #f))
  (check-not-false e)
  (check-true (string-prefix? (exn-message e) (format "~a:" code))
              (format "expected ~a, got ~a" code (exn-message e))))

;; Polls `thunk` until it stops returning #f, for at most `seconds`.
(define (eventually thunk [seconds 5])
  (define deadline (+ (current-inexact-milliseconds) (* 1000 seconds)))
  (let loop ()
    (define v (thunk))
    (cond [v v]
          [(> (current-inexact-milliseconds) deadline) #f]
          [else (sleep 0.05) (loop)])))

(define commands (make-hash))        ; id of the commands created in the tests

(eprintf "stage: signing key")
;; The seed is 64 hex digits readable by the owner only, and the
;; public key is the one derived from it.
(define created (call 'signing-key-create (hash 'output key-path) #:role 'admin))
(define seed (string-trim (file->string key-path)))
(check-equal? (string-length seed) 64)
(check-true (regexp-match? #rx"^[0-9a-f]+$" seed))
(check-equal? (string-length (hash-ref created 'public-key)) 64)
(unless (eq? (system-type) 'windows)
  (check-equal? (file-or-directory-permissions key-path 'bits) #o600))
(check-fails 'conflict (lambda () (call 'signing-key-create (hash 'output key-path) #:role 'admin)))
(check-fails 'permission-denied (lambda () (call 'signing-key-create (hash 'output (tmp-path "k2")) #:role 'operator)))
(define public-key (hash-ref created 'public-key))

;; The signed text is the message without its top-level signature member,
;; which is always the last one; a `signature` member inside the payload
;; stays in the signed text.
(define seed-bytes (hex->bytes seed))
(define nested
  (command-text "download"
                (hasheq 'assignment "a1" 'signature "inner")
                1 seed-bytes))
(define nested-msg (parse-message nested))
(check-equal? (hash-ref nested-msg 'signature)
              (bytes->hex (ed25519-sign seed-bytes (string->bytes/utf-8 (signed-text nested)))))
(check-true (ed25519-verify (hex->bytes public-key)
                           (string->bytes/utf-8 (signed-text nested))
                           (hex->bytes (hash-ref nested-msg 'signature))))
(check-true (string-contains? (signed-text nested) "\"signature\":\"inner\""))
(check-equal? (signed-text "{\"signature\":\"ab\",\"type\":\"x\"}") "{\"type\":\"x\"}")

(eprintf "stage: plain channel")
(define served
  (call 'serve (hash 'port 0 'channel-port 0 'db db-path 'signing-key key-path 'heartbeat 1000)
         #:role 'admin))
(define channel-port (hash-ref served 'channel-port))
(check-true (exact-positive-integer? channel-port))

;; The simulator is welcomed and shows up as a session.
(define sim
  (simulator-connect #:port channel-port #:vehicle-id "veh-1" #:public-key public-key))
(define session
  (eventually
   (lambda ()
     (define sessions (hash-ref (call 'session-list (hash)) 'sessions))
     (and (pair? sessions) (car sessions)))))
(check-equal? (hash-ref session 'vehicle-id) "veh-1")
(check-true (string? (hash-ref session 'peer)))
(check-false (hash-ref session 'certificate-subject))

;; A command is signed and delivered with a sequence; the vehicle
;; verifies it with the public key of the backend.
(define first-command
  (call 'command-create (hash 'vehicle-id "veh-1" 'type "check-update"
                              'payload (hasheq 'campaign "c-1"))
        #:role 'operator))
(define first-id (hash-ref first-command 'command-id))
(check-equal? (hash-ref first-command 'state) "queued")
(define delivered (sync/timeout 5 (simulator-commands sim)))
(check-equal? (hash-ref delivered 'type) "check-update")
(check-equal? (hash-ref delivered 'payload) (hasheq 'campaign "c-1"))
(check-equal? (hash-ref delivered 'sequence) 1)
(define shown (call 'command-show (hash 'command-id first-id)))
(check-equal? (hash-ref shown 'state) "sent")
(check-equal? (hash-ref shown 'sequence) 1)
(check-equal? (hash-ref shown 'vehicle-id) "veh-1")
(check-equal? (hash-ref shown 'payload) (hasheq 'campaign "c-1"))
(check-true (string? (hash-ref shown 'sent)))

;; The next command of the vehicle continues the sequence.
(void (call 'command-create (hash 'vehicle-id "veh-1" 'type "check-update" 'payload (hasheq)) #:role 'operator))
(check-equal? (hash-ref (sync/timeout 5 (simulator-commands sim)) 'sequence) 2)

;; The list of the commands.
(define listed (hash-ref (call 'command-list (hash 'vehicle-id "veh-1")) 'commands))
(check-equal? (length listed) 2)
(check-equal? (map (lambda (c) (hash-ref c 'sequence)) listed) '(1 2))
(check-equal? (length (hash-ref (call 'command-list (hash)) 'commands)) 2)
(check-fails 'not-found (lambda () (call 'command-list (hash 'vehicle-id "veh-none"))))
(check-fails 'not-found (lambda () (call 'command-show (hash 'command-id "none"))))
(check-fails 'permission-denied (lambda () (call 'command-create (hash 'vehicle-id "veh-1" 'type "t" 'payload (hasheq)))))
(check-fails 'not-found
             (lambda () (call 'command-create (hash 'vehicle-id "veh-none" 'type "check-update" 'payload (hasheq))
                             #:role 'operator)))
(check-fails 'invalid-argument
             (lambda () (call 'command-create (hash 'vehicle-id "veh-1" 'type "Check Update" 'payload (hasheq))
                             #:role 'operator)))
(check-fails 'invalid-argument
             (lambda () (call 'command-create (hash 'vehicle-id "veh-1" 'type "check-update" 'payload "text")
                             #:role 'operator)))

;; A sent command cannot be cancelled.
(check-fails 'conflict (lambda () (call 'command-cancel (hash 'command-id first-id) #:role 'operator)))

(eprintf "stage: events")
;; The vehicle reports its software; the backend acknowledges, stores
;; the event and updates the vehicle.
(check-equal? (simulator-send! sim "software-report"
                              (hasheq 'software (list (hasheq 'ecu "soc" 'id "manifest" 'version "2.3.1"))))
             'ok)
(define vehicle (eventually (lambda ()
                              (define v (call 'vehicle-show (hash 'vehicle-id "veh-1")))
                              (and (pair? (hash-ref v 'software)) v))))
(check-equal? (hash-ref (car (hash-ref vehicle 'software)) 'version) "2.3.1")
(define events
  (eventually (lambda ()
                (define e (hash-ref (call 'event-list (hash 'vehicle-id "veh-1")) 'events))
                (and (pair? e) e))))
(define event (car events))
(check-equal? (hash-ref event 'type) "software-report")
(check-equal? (hash-ref event 'vehicle-id) "veh-1")
(check-equal? (hash-ref (hash-ref event 'payload) 'software)
              (list (hasheq 'ecu "soc" 'id "manifest" 'version "2.3.1")))
(check-equal? (hash-ref (call 'event-list (hash 'limit 1)) 'events) events)
(check-fails 'not-found (lambda () (call 'event-list (hash 'vehicle-id "veh-none"))))
(check-fails 'invalid-argument (lambda () (call 'event-list (hash 'limit 0))))

;; A vehicle with another public key refuses the command.
(define wrong
  (simulator-connect #:port channel-port #:vehicle-id "veh-2"
                     #:public-key (make-string 64 #\0)))
(void (call 'command-create (hash 'vehicle-id "veh-2" 'type "check-update" 'payload (hasheq)) #:role 'operator))
(check-false (sync/timeout 1.5 (simulator-commands wrong)))
(check-equal? (unbox (simulator-rejected wrong)) 1)

;; The last sequence of the vehicle survives the restart of the backend
;; in the store.
(define store-check
  (call 'command-create (hash 'vehicle-id "veh-1" 'type "check-update" 'payload (hasheq)) #:role 'operator))
(check-equal? (hash-ref (sync/timeout 5 (simulator-commands sim)) 'sequence) 3)

;; An event the vehicle resends with the same id is acknowledged again
;; and stored once.
(define resent-id (make-string 32 #\a))
(set-box! (simulator-pending sim) resent-id)
(for ([_ (in-range 2)])
  (fprintf (simulator-out sim) "~a\n"
           (message-text "software-report" (hasheq 'software '()) #:id resent-id))
  (flush-output (simulator-out sim)))
(check-equal? (sync/timeout 5 (simulator-acks sim)) resent-id)
(check-equal? (sync/timeout 5 (simulator-acks sim)) resent-id)
(check-equal?
 (count (lambda (e) (equal? (hash-ref e 'event-id) resent-id))
        (hash-ref (call 'event-list (hash 'limit 1000)) 'events))
 1)

(eprintf "stage: replaced session")
;; A second connection of the same vehicle replaces the first.
(define sim-again
  (simulator-connect #:port channel-port #:vehicle-id "veh-1" #:public-key public-key))
(check-true (eof-object? (sync/timeout 5 (simulator-commands sim))))
(void (call 'command-create (hash 'vehicle-id "veh-1" 'type "check-update" 'payload (hasheq)) #:role 'operator))
(check-equal? (hash-ref (sync/timeout 5 (simulator-commands sim-again)) 'sequence) 4)
(simulator-close! sim-again)
(void (eventually (lambda () (null? (hash-ref (call 'session-list (hash)) 'sessions)))))
(serve-stop)

(eprintf "stage: offline queue and cancellation")
;; The operations work on a store opened directly, as the CLI does.
(current-store (open-store db-path))
;; Without a signing key nothing is signed; the command waits in the
;; queue and can be cancelled.
(void (call 'vehicle-create (hash 'vehicle-id "veh-3" 'vin "LSVAA1234ABC56780" 'hardware "h" 'certificate-subject "/CN=veh-3") #:role 'admin))
(define queued
  (call 'command-create (hash 'vehicle-id "veh-3" 'type "check-update" 'payload (hasheq)) #:role 'operator))
(check-equal? (hash-ref (call 'command-show (hash 'command-id (hash-ref queued 'command-id))) 'state) "queued")
(define cancelled (call 'command-cancel (hash 'command-id (hash-ref queued 'command-id)) #:role 'operator))
(check-equal? (hash-ref cancelled 'state) "cancelled")
(check-fails 'conflict (lambda () (call 'command-cancel (hash 'command-id (hash-ref queued 'command-id)) #:role 'operator)))
(check-fails 'not-found (lambda () (call 'command-cancel (hash 'command-id "none") #:role 'operator)))

;; A cancelled command is not delivered when the vehicle connects, and
;; a vehicle registered with a certificate subject is refused on a
;; plain port.
(define served-plain
  (call 'serve (hash 'port 0 'channel-port 0 'db db-path) #:role 'admin))
(define plain-port (hash-ref served-plain 'channel-port))
(define sim-plain (simulator-connect #:port plain-port #:vehicle-id "veh-1"))
(check-false (sync/timeout 1.5 (simulator-commands sim-plain)))
(check-exn exn:fail?
           (lambda () (simulator-connect #:port plain-port #:vehicle-id "veh-3")))
;; Without a signing key nothing is written: the command stays in the
;; queue while the vehicle is online, and can be cancelled.
(define waiting
  (call 'command-create (hash 'vehicle-id "veh-1" 'type "check-update" 'payload (hasheq))
        #:role 'operator))
(check-false (sync/timeout 2 (simulator-commands sim-plain)))
(check-equal? (hash-ref (call 'command-show (hash 'command-id (hash-ref waiting 'command-id))) 'state)
              "queued")
(check-equal? (hash-ref (call 'command-cancel (hash 'command-id (hash-ref waiting 'command-id)) #:role 'operator)
                       'state)
              "cancelled")
(simulator-close! sim-plain)
(serve-stop)
(current-store (open-store db-path))

;; The sequence continues after the restart: the backend reads it from
;; the store.
(define served-again
  (call 'serve (hash 'port 0 'channel-port 0 'db db-path 'signing-key key-path 'heartbeat 1000)
         #:role 'admin))
(define sim-1 (simulator-connect #:port (hash-ref served-again 'channel-port) #:vehicle-id "veh-1"
                                #:public-key public-key))
(void (call 'command-create (hash 'vehicle-id "veh-1" 'type "check-update" 'payload (hasheq)) #:role 'operator))
(check-equal? (hash-ref (sync/timeout 5 (simulator-commands sim-1)) 'sequence) 5)
(simulator-close! sim-1)
(serve-stop)

(eprintf "stage: resends")
;; A backend that welcomes the vehicle and then stays silent.
(define mute-lines '())
(define listener (tcp-listen 0 5 #t "127.0.0.1"))
(define-values (_a mute-port _b _c) (tcp-addresses listener #t))
(define reader
  (thread
   (lambda ()
     (define-values (in out) (tcp-accept listener))
     (read-line in)                         ; the hello
     (file-stream-buffer-mode out 'none)
     (fprintf out "{\"id\":\"~a\",\"timestamp\":\"2026-01-01T00:00:00Z\",\"type\":\"welcome\",~
                  \"payload\":{\"vehicle-id\":\"veh-mute\",\"backend\":\"mute\",\"heartbeat\":200,~
                  \"pending\":0}}\n" (make-string 32 #\0))
     (flush-output out)
     (let loop ()
       (define line (read-line in))
       (unless (eof-object? line)
         (set! mute-lines (cons line mute-lines))
         (loop))))))
;; Without an acknowledgement the simulator resends the event; it gives
;; up after retry-max resends, and every copy carries the same id.
(define mute
  (simulator-connect #:port mute-port #:vehicle-id "veh-mute" #:retry-max 2))
(check-equal? (simulator-send! mute "software-report" (hasheq 'software '())) 'timeout)
(simulator-close! mute)
(void (eventually (lambda () (<= 3 (length mute-lines)))))
(check-equal? (length mute-lines) 3)         ; the event and its 2 resends
(check-equal? (hash-ref (string->jsexpr (car mute-lines)) 'type) "software-report")
(check-equal? (hash-ref (string->jsexpr (car mute-lines)) 'id)
              (hash-ref (string->jsexpr (caddr mute-lines)) 'id))
(tcp-close listener)
(eprintf "stage: tls")
;; With certificates the backend speaks TLS and requires a device
;; certificate; the subject of the certificate is recorded.
(define openssl (find-executable-path "openssl"))
(when openssl
  (define (req name subject)
    (parameterize ([current-error-port (open-output-nowhere)])
      (unless (system* openssl "req" "-x509" "-newkey" "rsa:2048" "-nodes" "-keyout"
                        (tmp-path (format "~a.key" name)) "-out" (tmp-path (format "~a.pem" name))
                        "-subj" subject "-days" "2")
        (raise-user-error "openssl req failed"))))
  (req "server" "/CN=localhost")
  (req "device" "/CN=veh-tls/O=fleet")
  (define served-tls
    (call 'serve (hash 'port 0 'channel-port 0 'db db-path 'signing-key key-path 'heartbeat 1000
                       'tls-cert (tmp-path "server.pem") 'tls-key (tmp-path "server.key")
                       'tls-ca (tmp-path "device.pem"))
          #:role 'admin))
  (define tls-port (hash-ref served-tls 'channel-port))
  (define sim-tls
    (simulator-connect #:port tls-port #:vehicle-id "veh-tls" #:public-key public-key
                       #:tls-ca (tmp-path "server.pem")
                       #:client-cert (tmp-path "device.pem") #:client-key (tmp-path "device.key")))
  (define tls-session
    (eventually
     (lambda ()
       (define sessions (hash-ref (call 'session-list (hash)) 'sessions))
       (and (pair? sessions) (car sessions)))))
  (check-true (string-contains? (hash-ref tls-session 'certificate-subject) "veh-tls"))
  (check-true (string-contains? (hash-ref tls-session 'peer) ":"))
  (call 'command-create (hash 'vehicle-id "veh-tls" 'type "check-update" 'payload (hasheq)) #:role 'operator)
  (check-equal? (hash-ref (sync/timeout 5 (simulator-commands sim-tls)) 'type) "check-update")
  (simulator-close! sim-tls)
  ;; A plain connection to the TLS port does not get a welcome.
  (check-exn exn:fail?
             (lambda ()
               (simulator-connect #:port tls-port #:vehicle-id "veh-plain")))
  (serve-stop)
  ;; The three TLS fields go together.
  (check-fails 'invalid-argument
               (lambda () (call 'serve (hash 'port 0 'channel-port 0 'db db-path
                                             'tls-cert (tmp-path "server.pem"))
                                  #:role 'admin))))

(eprintf "stage: serve fields")
;; The heartbeat is bounded, the signing key is read before the
;; listener starts and a key readable by others is refused.
(check-fails 'invalid-argument
             (lambda () (call 'serve (hash 'port 0 'channel-port 0 'db db-path 'signing-key key-path 'heartbeat 10)
                             #:role 'admin)))
(check-fails 'invalid-argument
             (lambda () (call 'serve (hash 'port 0 'channel-port 0 'db db-path 'signing-key (tmp-path "none"))
                             #:role 'admin)))
(check-fails 'permission-denied (lambda () (call 'serve (hash 'port 0 'channel-port 0 'db db-path))))

(eprintf "stage: cli")
;; The CLI commands of the channel read the same store.
(define (root)
  (let loop ([dir (current-directory)])
    (if (file-exists? (build-path dir "dispatch.rkt"))
        dir
        (loop (build-path dir "..")))))
(define (cli . args)
  (define out (make-temporary-file "dispatch-cli-~a" #f tmp))
  (define racket (find-executable-path "racket"))
  (define stdout (open-output-file out #:exists 'truncate))
  (define-values (p _in _out _err)
    (apply subprocess stdout #f stdout racket
           (path->string (build-path (root) "dispatch.rkt")) (map ~a args)))
  (subprocess-wait p)
  (close-output-port stdout)
  (unless (zero? (subprocess-status p))
    (raise-user-error "dispatch ~a failed" args))
  (define text (string-trim (file->string out)))
  (delete-file out)
  text)
(define cli-list (string->jsexpr (cli "command" "list" "--db" db-path "--vehicle" "veh-1")))
(check-equal? (length (hash-ref cli-list 'commands)) 6)
(check-equal? (length (hash-ref (string->jsexpr (cli "command" "list" "--db" db-path)) 'commands)) 9)
(check-true (list? (hash-ref (string->jsexpr (cli "event" "list" "--db" db-path)) 'events)))
(check-equal? (hash-ref (string->jsexpr (cli "session" "list" "--db" db-path)) 'sessions) '())
(define cli-key (string->jsexpr (cli "key" "create" "--output" (tmp-path "cli.key"))))
(check-equal? (string-length (hash-ref cli-key 'public-key)) 64)

(delete-directory/files tmp)
(eprintf "channel tests done\n")
