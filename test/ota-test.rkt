; test/ota-test.rkt
;
; Tests of the OTA campaigns: creation and its validation, the release
; of the batches, the download command and the image served over HTTP,
; the progress of an assignment through the events of a simulated
; vehicle (download, install, confirmation after a reboot), the end of
; a campaign, the rollback, the cancellation, and the CLI commands.

#lang racket/base

(require json
         net/http-client
         net/url
         racket/file
         racket/format
         racket/list
         racket/port
         racket/string
         (except-in rackunit fail)
         "../dispatch/core.rkt"
         "../dispatch/ed25519.rkt"
         "../dispatch/hash.rkt"
         "../dispatch/simulator.rkt")

(define tmp (make-temporary-file "dispatch-ota-~a"))
(delete-file tmp)
(make-directory tmp)
(define (tmp-path name) (path->string (build-path tmp name)))

;; Fails with the error code `code`.
(define (check-fails code thunk)
  (define e (with-handlers ([exn:fail? values]) (thunk) #f))
  (check-not-false e)
  (check-true (string-prefix? (exn-message e) (format "~a:" code))
              (format "expected ~a, got ~a" code (exn-message e))))

;; Builds one package directory: the images and a manifest signed with
;; `seed`, as machining produces it.
(define (build-package name version seed)
  (define dir (build-path tmp "build" name version))
  (make-directory* dir)
  (define soc (make-bytes 1024 65))
  (define mcu (make-bytes 512 66))
  (call-with-output-file (build-path dir "soc.bin") (lambda (p) (write-bytes soc p)))
  (call-with-output-file (build-path dir "mcu.s19") (lambda (p) (write-bytes mcu p)))
  (define manifest
    (hasheq 'contract-version 1
            'software-id name
            'version version
            'compatible-hardware (list "board-a" "board-b")
            'components
            (list (hasheq 'ecu "soc" 'slot "a" 'image "soc.bin" 'size 1024
                          'sha256 (bytes->hex (sha256 soc)))
                  (hasheq 'ecu "mcu" 'address "0x00080000" 'image "mcu.s19" 'size 512
                          'sha256 (bytes->hex (sha256 mcu))))))
  (define text (jsexpr->string manifest))
  (call-with-output-file (build-path dir "manifest.json")
    (lambda (p)
      (display
       (format "{~a,\"signature\":\"~a\"}"
               (substring text 1 (sub1 (string-length text)))
               (bytes->hex (ed25519-sign seed (string->bytes/utf-8 text))))
       p)))
  dir)

(eprintf "stage: setup")
(define seed (make-bytes 32 7))
(define public-key (bytes->hex (ed25519-public-key seed)))
(define signing-key (tmp-path "signing.key"))
(define pk (hash-ref (call 'signing-key-create (hash 'output signing-key) #:role 'admin) 'public-key))
(define served
  (call 'serve (hash 'port 0 'channel-port 0 'db (tmp-path "ota.db") 'heartbeat 1000
                     'packages-dir (tmp-path "packages") 'signing-key signing-key)
        #:role 'admin))
(define channel-port (hash-ref served 'channel-port))

(void (call 'package-register
            (hash 'directory (path->string (build-package "com.example.radar-app" "2.3.1" seed))
                  'public-key public-key)
            #:role 'operator))
(for ([v (list (list "veh-a1" "LSVAA1234ABC56780") (list "veh-a2" "LSVAA1234ABC56781") (list "veh-b" "LSVAA1234ABC56782"))])
  (void (call 'vehicle-create (hash 'vehicle-id (first v) 'vin (second v)
                                    'hardware (if (equal? (first v) "veh-b") "board-b" "board-a"))
              #:role 'admin)))
(void (call 'vehicle-create (hash 'vehicle-id "veh-x" 'vin "LSVAA1234ABC56783" 'hardware "board-x" 'certificate-subject "/CN=veh-x")
            #:role 'admin))

;; The software a vehicle reports: the version of the package on both ECUs.
(define (software version)
  (list (hasheq 'ecu "soc" 'id "radar-app" 'version version)
        (hasheq 'ecu "mcu" 'id "radar-fw" 'version version)))

;; The assignments of a campaign by vehicle id.
(define (assignments campaign-id)
  (for/hash ([a (in-list (hash-ref (call 'campaign-show (hash 'campaign-id campaign-id)) 'assignments))])
    (values (hash-ref a 'vehicle-id) a)))
(define (state-of campaign-id vehicle-id)
  (hash-ref (hash-ref (assignments campaign-id) vehicle-id) 'state))
(define (assignment-id campaign-id vehicle-id)
  (hash-ref (hash-ref (assignments campaign-id) vehicle-id) 'assignment-id))
(define (campaign-state id)
  (hash-ref (hash-ref (call 'campaign-show (hash 'campaign-id id)) 'campaign) 'state))

;; Connects a vehicle and waits for the next command it receives.
(define (command-received sim)
  (sync/timeout 5 (simulator-commands sim)))

(eprintf "stage: create")
(define created
  (call 'campaign-create
        (hash 'name "radar-231" 'software-id "com.example.radar-app" 'version "2.3.1"
              'batches (list (hasheq 'name "canary" 'ratio 50) (hasheq 'name "full" 'ratio 100)))
        #:role 'operator))
(define c1 (hash-ref created 'campaign-id))
(check-equal? (hash-ref created 'state) "created")
(check-fails 'conflict
             (lambda () (call 'campaign-create (hash 'name "radar-231" 'software-id "com.example.radar-app" 'version "2.3.1")
                              #:role 'operator)))
(check-fails 'not-found
             (lambda () (call 'campaign-create (hash 'name "none" 'software-id "com.example.none" 'version "1.0.0") #:role 'operator)))
(check-fails 'invalid-argument
             (lambda () (call 'campaign-create (hash 'name "bad-1" 'software-id "com.example.radar-app" 'version "2.3.1"
                                                     'batches (list (hasheq 'name "canary" 'ratio 50)))
                              #:role 'operator)))
(check-fails 'invalid-argument
             (lambda () (call 'campaign-create (hash 'name "bad-2" 'software-id "com.example.radar-app" 'version "2.3.1"
                                                     'batches (list (hasheq 'name "canary" 'ratio 50) (hasheq 'name "canary" 'ratio 100)))
                              #:role 'operator)))
(check-fails 'invalid-argument
             (lambda () (call 'campaign-create (hash 'name "bad-3" 'software-id "com.example.radar-app" 'version "2.3.1"
                                                     'batches (list (hasheq 'name "a" 'ratio 100) (hasheq 'name "b" 'ratio 50)))
                              #:role 'operator)))
(check-fails 'permission-denied (lambda () (call 'campaign-create (hash 'name "x" 'software-id "s" 'version "1"))))
(check-fails 'not-found (lambda () (call 'campaign-show (hash 'campaign-id "none"))))

(define shown (call 'campaign-show (hash 'campaign-id c1)))
(check-equal? (map (lambda (b) (hash-ref b 'name)) (hash-ref shown 'batches)) '("canary" "full"))
(check-false (hash-ref (assignments c1) 'veh-a1 #f))
(check-equal? (length (hash-ref (call 'campaign-list (hash)) 'campaigns)) 1)
(check-equal? (length (hash-ref (call 'campaign-list (hash 'state "done")) 'campaigns)) 0)

(eprintf "stage: release")
(check-fails 'conflict (lambda () (call 'campaign-advance (hash 'campaign-id c1) #:role 'operator)))
(define started (call 'campaign-start (hash 'campaign-id c1) #:role 'operator))
(check-equal? (hash-ref started 'state) "releasing")
(check-equal? (map (lambda (b) (hash-ref b 'name)) (hash-ref started 'released)) '("canary"))
(check-fails 'conflict (lambda () (call 'campaign-start (hash 'campaign-id c1) #:role 'operator)))
;; The canary batch covers half of the three compatible vehicles.
(check-equal? (sort (hash-keys (assignments c1)) string<?) '("veh-a1" "veh-a2"))
(check-equal? (state-of c1 "veh-a1") "pending")
;; The downloads are queued until the vehicles connect.
(define queued (hash-ref (call 'command-list (hash 'vehicle-id "veh-a1")) 'commands))
(check-equal? (length queued) 1)
(check-equal? (hash-ref (car queued) 'type) "download")
(check-equal? (hash-ref (car queued) 'state) "queued")

(check-fails 'conflict (lambda () (call 'campaign-advance (hash 'campaign-id c1) #:role 'operator)))
(check-equal? (hash-ref (call 'campaign-pause (hash 'campaign-id c1) #:role 'operator) 'state) "paused")
(check-fails 'conflict (lambda () (call 'campaign-pause (hash 'campaign-id c1) #:role 'operator)))
(check-equal? (hash-ref (call 'campaign-resume (hash 'campaign-id c1) #:role 'operator) 'state) "releasing")

(eprintf "stage: download")
(define sim-a1
  (simulator-connect #:port channel-port #:vehicle-id "veh-a1" #:public-key pk
                     #:software (software "2.0.0")))
(define download (command-received sim-a1))
(check-equal? (hash-ref download 'type) "download")
(define a1 (hash-ref download 'payload))
(check-equal? (hash-ref a1 'assignment) (assignment-id c1 "veh-a1"))
(check-equal? (hash-ref (hash-ref a1 'package) 'id) "com.example.radar-app")
(check-equal? (length (hash-ref (hash-ref a1 'package) 'components)) 2)
(define urls (hash-ref a1 'urls))
(check-equal? (length urls) 2)
(define soc-url (hash-ref (first urls) 'url))
(check-true (string-suffix? soc-url "packages/com.example.radar-app/2.3.1/soc.bin"))
(check-equal? (string-length (hash-ref a1 'signature)) 128)
;; The image is served over HTTP and is the registered one.
(define (fetch url)
  (define u (string->url url))
  (define-values (status _ in)
    (http-sendrecv (url-host u)
                   (apply string-append (map (lambda (p) (string-append "/" (path/param-path p))) (url-path u))) #:port (url-port u)))
  (define body (port->bytes in))
  (close-input-port in)
  (cons (substring (bytes->string/utf-8 status) 9 12) body))
(check-equal? (fetch soc-url) (cons "200" (make-bytes 1024 65)))
(check-equal? (car (fetch (string-replace soc-url "soc.bin" "manifest.json"))) "404")

;; The previous software is kept for the rollback.
(check-equal? (hash-ref (hash-ref (assignments c1) "veh-a1") 'previous)
              (list (hasheq 'ecu "mcu" 'id "radar-fw" 'version "2.0.0")
                    (hasheq 'ecu "soc" 'id "radar-app" 'version "2.0.0")))

(check-equal? (simulator-send! sim-a1 "download-progress"
                              (hasheq 'assignment (hash-ref a1 'assignment) 'received-bytes 10 'total-bytes 1024))
             'ok)
(check-equal? (state-of c1 "veh-a1") "downloading")
(check-equal? (hash-ref (hash-ref (assignments c1) "veh-a1") 'received-bytes) 10)
(check-equal? (hash-ref (hash-ref (assignments c1) "veh-a1") 'total-bytes) 1024)

(eprintf "stage: install")
(check-equal? (simulator-send! sim-a1 "download-result"
                              (hasheq 'assignment (hash-ref a1 'assignment) 'result "ok"))
             'ok)
(check-equal? (state-of c1 "veh-a1") "downloaded")
(define install (command-received sim-a1))
(check-equal? (hash-ref install 'type) "install")
(check-equal? (hash-ref (hash-ref install 'payload) 'slot-policy) "activate")
(check-equal? (simulator-send! sim-a1 "install-result"
                              (hasheq 'assignment (hash-ref a1 'assignment) 'result "ok" 'reboot-required #t))
             'ok)
(check-equal? (state-of c1 "veh-a1") "pending-confirm")

;; After the reboot the vehicle reports the new software: confirmed.
(simulator-close! sim-a1)
(define sim-a1b
  (simulator-connect #:port channel-port #:vehicle-id "veh-a1" #:public-key pk
                     #:software (software "2.3.1")))
(check-equal? (state-of c1 "veh-a1") "installed")
(check-equal? (campaign-state c1) "releasing")

;; The second vehicle installs without a reboot and confirms directly.
(define sim-a2
  (simulator-connect #:port channel-port #:vehicle-id "veh-a2" #:public-key pk #:software (software "2.0.0")))
(define a2 (hash-ref (command-received sim-a2) 'payload))
(check-equal? (simulator-send! sim-a2 "download-result" (hasheq 'assignment (hash-ref a2 'assignment) 'result "ok")) 'ok)
(void (command-received sim-a2))
(check-equal? (simulator-send! sim-a2 "install-result" (hasheq 'assignment (hash-ref a2 'assignment) 'result "ok" 'confirmed #t)) 'ok)
(check-equal? (state-of c1 "veh-a2") "installed")

(eprintf "stage: advance")
(define advanced (call 'campaign-advance (hash 'campaign-id c1) #:role 'operator))
(check-equal? (map (lambda (b) (hash-ref b 'name)) (hash-ref advanced 'released)) '("full"))
(check-equal? (hash-ref advanced 'state) "installing")
(check-equal? (sort (hash-keys (assignments c1)) string<?) '("veh-a1" "veh-a2" "veh-b"))
(check-fails 'conflict (lambda () (call 'campaign-advance (hash 'campaign-id c1) #:role 'operator)))

;; A download that fails leaves the assignment failed; the campaign
;; completes when every other assignment is installed.
(define sim-b
  (simulator-connect #:port channel-port #:vehicle-id "veh-b" #:public-key pk #:software (software "2.0.0")))
(define b (hash-ref (command-received sim-b) 'payload))
(check-equal? (simulator-send! sim-b "download-result" (hasheq 'assignment (hash-ref b 'assignment) 'result "hash-mismatch")) 'ok)
(check-equal? (state-of c1 "veh-b") "failed")
(check-equal? (hash-ref (hash-ref (assignments c1) "veh-b") 'detail) "download hash-mismatch")
(check-equal? (campaign-state c1) "installing")

(eprintf "stage: rollback")
(define rolled (call 'campaign-rollback (hash 'campaign-id c1) #:role 'operator))
(check-equal? (hash-ref rolled 'state) "rolling-back")
(check-equal? (hash-ref rolled 'rolling-back) 2)
(define revert (command-received sim-a1b))
(check-equal? (hash-ref (hash-ref revert 'payload) 'slot-policy) "revert")
(check-equal? (state-of c1 "veh-a1") "rolling-back")
(check-equal? (simulator-send! sim-a1b "install-result" (hasheq 'assignment (hash-ref (hash-ref revert 'payload) 'assignment) 'result "ok")) 'ok)
(check-equal? (state-of c1 "veh-a1") "rolled-back")
(define revert-a2 (command-received sim-a2))
(check-equal? (simulator-send! sim-a2 "install-result" (hasheq 'assignment (hash-ref (hash-ref revert-a2 'payload) 'assignment) 'result "ok")) 'ok)
(check-equal? (hash-ref (hash-ref (call 'campaign-show (hash 'campaign-id c1)) 'campaign) 'state) "rolled-back")
(check-fails 'conflict (lambda () (call 'campaign-start (hash 'campaign-id c1) #:role 'operator)))

(simulator-close! sim-a1b)
(simulator-close! sim-a2)
(simulator-close! sim-b)

(eprintf "stage: cancel")
(define c2
  (hash-ref (call 'campaign-create (hash 'name "radar-232" 'software-id "com.example.radar-app" 'version "2.3.1") #:role 'operator)
            'campaign-id))
(check-fails 'conflict (lambda () (call 'campaign-cancel (hash 'campaign-id c2) #:role 'operator)))
(void (call 'campaign-start (hash 'campaign-id c2) #:role 'operator))
(define cancelled (call 'campaign-cancel (hash 'campaign-id c2) #:role 'operator))
(check-equal? (hash-ref cancelled 'state) "cancelled")
(check-equal? (hash-ref cancelled 'aborted) 3)
(check-equal? (state-of c2 "veh-a1") "aborted")
(define c2-queued (hash-ref (call 'command-list (hash 'vehicle-id "veh-a1")) 'commands))
(define c2-a1 (assignment-id c2 "veh-a1"))
(check-true (andmap (lambda (c) (equal? (hash-ref c 'state) "cancelled"))
                    (filter (lambda (c) (equal? (hash-ref (hash-ref c 'payload) 'assignment #f) c2-a1)) c2-queued)))
(check-equal? (length (filter (lambda (c) (equal? (hash-ref c 'state #f) "queued")) c2-queued)) 0)

(serve-stop)

(eprintf "stage: cli")
(define (root)
  (let loop ([dir (current-directory)])
    (if (file-exists? (build-path dir "dispatch.rkt"))
        dir
        (loop (build-path dir "..")))))
(define (cli . args)
  (define out (make-temporary-file "dispatch-cli-~a" #f tmp))
  (define stdout (open-output-file out #:exists 'truncate))
  (define-values (p _in _out _err)
    (apply subprocess stdout #f stdout (find-executable-path "racket")
           (path->string (build-path (root) "dispatch.rkt")) (map ~a args)))
  (subprocess-wait p)
  (close-output-port stdout)
  (unless (zero? (subprocess-status p))
    (begin (define t (file->string out)) (delete-file out) (raise-user-error "dispatch ~a failed: ~a" args t)))
  (define text (string-trim (file->string out)))
  (delete-file out)
  text)
(define db (tmp-path "ota.db"))
(check-equal? (length (hash-ref (string->jsexpr (cli "campaign" "list" "--db" db)) 'campaigns)) 2)
(check-equal? (length (hash-ref (string->jsexpr (cli "campaign" "list" "--db" db "--state" "rolled-back")) 'campaigns)) 1)
(define cli-c3
  (string->jsexpr (cli "campaign" "create" "--db" db "--name" "radar-233" "--software-id" "com.example.radar-app"
                       "--version" "2.3.1" "--batches" "[{\"name\":\"canary\",\"ratio\":50},{\"name\":\"full\",\"ratio\":100}]")))
(define c3 (hash-ref cli-c3 'campaign-id))
(check-equal? (length (hash-ref (string->jsexpr (cli "campaign" "show" "--db" db c3)) 'batches)) 2)
(check-equal? (hash-ref (string->jsexpr (cli "campaign" "start" "--db" db c3)) 'state) "releasing")
(check-equal? (hash-ref (string->jsexpr (cli "campaign" "pause" "--db" db c3)) 'state) "paused")
(check-equal? (hash-ref (string->jsexpr (cli "campaign" "resume" "--db" db c3)) 'state) "releasing")
(check-equal? (hash-ref (string->jsexpr (cli "campaign" "cancel" "--db" db c3)) 'state) "cancelled")

(delete-directory/files tmp)
(eprintf "ota tests done\n")
