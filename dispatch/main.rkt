; dispatch/main.rkt
;
; Command line entry point, a thin adapter over the operation table.
;
;   dispatch --help                         Print the operation table as JSON
;   dispatch version                        Run the version operation
;   dispatch serve --db <file> [--port <n>] [--packages-dir <dir>]
;   dispatch vehicle list --db <file> [--group <name>]
;   dispatch vehicle show --db <file> <vehicle-id>
;   dispatch vehicle create --vehicle-id <id> --vin <vin> --hardware <h>
;                          --certificate-subject <s> --db <file>
;   dispatch group list --db <file>
;   dispatch group show --db <file> <name>
;   dispatch group create --name <n> --model <m> --hardware <h> --region <r>
;                          --vehicle <id> ... --db <file>
;   dispatch package list --db <file>
;   dispatch package show --db <file> <software-id> <version>
;   dispatch package register --db <file> --packages-dir <dir> [--public-key <hex>]
;                          <directory>
;
; Every command runs one operation of dispatch/core.rkt and prints its result
; as JSON. The exit code is 0 on success, 1 when the operation fails and 2 on
; a usage error. A command that touches the storage takes --db; the database
; is opened for the command and is not part of the operation's input.

#lang racket/base

(require json
         racket/cmdline
         racket/list
         racket/match
         "core.rkt"
         "software.rkt"
         "store.rkt")

(provide main)

;; Prints a value as one line of JSON.
(define (emit v)
  (displayln (jsexpr->string v)))


;; Parses the arguments of serve into the input of the operation.
(define (serve-input)
  (define input (make-hash))
  (command-line
   #:program "dispatch serve"
   #:usage-help "Run the backend until interrupted."
   #:once-each
   [("-d" "--db") d "Path of the SQLite file" (hash-set! input (quote db) d)]
   [("-p" "--port") p "TCP port of the HTTP server (default 8080)" (hash-set! input 'port (string->number p))]
   [("--packages-dir") d "Directory holding the uploaded packages" (hash-set! input 'packages-dir d)])
  (unless (hash-has-key? input 'port) (hash-set! input 'port 8080))
  input)

;; The parsers of the commands with storage. Each returns the input of its
;; operation; positional arguments fill the keys after `#:args`.
(define (vehicle-list-input)
  (define input (make-hash))
  (command-line
   #:program "dispatch vehicle list"
   #:once-each [("-d" "--db") d "Path of the SQLite file" (hash-set! input (quote db) d)]
   [("--group") g "Only the members of this group" (hash-set! input 'group g)])
  input)

(define (vehicle-show-input)
  (define input (make-hash))
  (command-line
   #:program "dispatch vehicle show"
   #:once-each [("-d" "--db") d "Path of the SQLite file" (hash-set! input (quote db) d)]
   #:args (vehicle-id) (hash-set! input 'vehicle-id vehicle-id))
  input)

(define (vehicle-create-input)
  (define input (make-hash))
  (command-line
   #:program "dispatch vehicle create"
   #:once-each [("-d" "--db") d "Path of the SQLite file" (hash-set! input (quote db) d)]
   [("--vehicle-id") v "Id the vehicle sends in hello" (hash-set! input 'vehicle-id v)]
   [("--vin") v "Vehicle identification number, 17 characters" (hash-set! input 'vin v)]
   [("--hardware") v "Hardware variant" (hash-set! input 'hardware v)]
   [("--certificate-subject") v "Subject of the device certificate" (hash-set! input 'certificate-subject v)])
  input)

(define (group-list-input)
  (define input (make-hash))
  (command-line #:program "dispatch group list" #:once-each [("-d" "--db") d "Path of the SQLite file" (hash-set! input (quote db) d)])
  input)

(define (group-show-input)
  (define input (make-hash))
  (command-line
   #:program "dispatch group show"
   #:once-each [("-d" "--db") d "Path of the SQLite file" (hash-set! input (quote db) d)]
   #:args (name) (hash-set! input 'name name))
  input)

(define (group-create-input)
  (define input (make-hash))
  (command-line
   #:program "dispatch group create"
   #:once-each [("-d" "--db") d "Path of the SQLite file" (hash-set! input (quote db) d)]
   [("--name") v "Name of the group" (hash-set! input 'name v)]
   [("--model") v "Vehicle model" (hash-set! input 'model v)]
   [("--hardware") v "Hardware" (hash-set! input 'hardware v)]
   [("--region") v "Region" (hash-set! input 'region v)]
   #:multi
   [("--vehicle") v "Member of the group, repeatable" (hash-update! input 'vehicles (lambda (l) (append l (list v))) '())])
  input)

(define (package-list-input)
  (define input (make-hash))
  (command-line #:program "dispatch package list" #:once-each [("-d" "--db") d "Path of the SQLite file" (hash-set! input (quote db) d)])
  input)

(define (package-show-input)
  (define input (make-hash))
  (command-line
   #:program "dispatch package show"
   #:once-each [("-d" "--db") d "Path of the SQLite file" (hash-set! input (quote db) d)]
   #:args (software-id version)
   (hash-set! input 'software-id software-id)
   (hash-set! input 'version version))
  input)

(define (package-register-input)
  (define input (make-hash))
  (command-line
   #:program "dispatch package register"
   #:once-each
   [("-d" "--db") d "Path of the SQLite file" (hash-set! input (quote db) d)]
   [("--packages-dir") d "Directory the verified package is stored under" (hash-set! input 'packages-dir d)]
   [("--public-key") k "Ed25519 public key as 64 hex digits (default: the key recorded for the software id)" (hash-set! input 'public-key k)]
   #:args (directory) (hash-set! input 'directory directory))
  input)

;; The commands with storage: the two words that select the command, their
;; operation and the parser of the arguments.
;; operation and the parser of the arguments.
(define commands
  (hash '("vehicle" "list") (cons 'vehicle-list vehicle-list-input)
        '("vehicle" "show") (cons 'vehicle-show vehicle-show-input)
        '("vehicle" "create") (cons 'vehicle-create vehicle-create-input)
        '("group" "list") (cons 'group-list group-list-input)
        '("group" "show") (cons 'group-show group-show-input)
        '("group" "create") (cons 'group-create group-create-input)
        '("package" "list") (cons 'package-list package-list-input)
        '("package" "show") (cons 'package-show package-show-input)
        '("package" "register") (cons 'package-register package-register-input)))

;; Opens the database named in `input`, runs the operation with the database
;; bound and closes the database again. The `db` and `packages-dir` inputs
;; are not part of the operation's input.
(define (run-with-db operation input)
  (define db (hash-ref input 'db #f))
  (unless db
    (raise-user-error "~a: --db is required" operation))
  (define store (open-store db))
  (define clean (for/hash ([(k v) (in-hash input)] #:unless (memq k '(db packages-dir))) (values k v)))
  (dynamic-wind
    void
    (lambda ()
      (parameterize ([current-store store]
                     [current-packages-dir (hash-ref input 'packages-dir #f)])
        (call operation clean #:role 'admin)))
    (lambda () (store-close store))))

;; Runs one operation and prints its result. Returns the exit code.
(define (run thunk)
  (with-handlers ([exn:fail? (lambda (e)
                               (eprintf "~a\n" (exn-message e))
                               1)])
    (emit (thunk))
    0))

;; The usage line printed on a usage error.
(define usage "usage: dispatch [--help | version | serve | vehicle ... | group ... | package ...]")

;; Entry point. `argv` defaults to the command line of the process.
(define (main . argv)
  (define args (if (null? argv) (vector->list (current-command-line-arguments)) argv))
  (with-handlers ([exn:fail? (lambda (e) (eprintf "~a\n" (exn-message e)) 2)])
    (match args
      [(or (list "--help") (list "-h") (list)) (emit (table->jsexpr)) 0]
      [(list "version") (run (lambda () (call 'version (hash) #:role 'admin)))]
      [(list "serve" rest ...)
       (define input (parameterize ([current-command-line-arguments (list->vector rest)])
                       (serve-input)))
       (run (lambda ()
              (define result (call 'serve input #:role 'admin))
              (do () (#f) (sleep 60)) ; serve runs until interrupted
              result))]
      [(list _ _ rest ...)
       (define entry (hash-ref commands (take args 2) #f))
       (unless entry
         (raise-user-error usage))
       (define input (parameterize ([current-command-line-arguments (list->vector rest)])
                       ((cdr entry))))
       (run (lambda () (run-with-db (car entry) input)))]
      [_ (raise-user-error usage)])))
