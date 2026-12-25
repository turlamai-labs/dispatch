; dispatch/main.rkt
;
; Command line entry point, a thin adapter over the operation table.
;
;   dispatch --help                         Print the operation table as JSON
;   dispatch version                        Run the version operation
;   dispatch serve --db <file> [--port <n>] [--channel-port <n>] [--packages-dir <dir>]
;                  [--signing-key <file>] [--heartbeat <ms>]
;                  [--tls-cert <c> --tls-key <k> --tls-ca <ca>]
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
;   dispatch command list --db <file> [--vehicle <id>]
;   dispatch command show --db <file> <command-id>
;   dispatch command create --db <file> --vehicle <id> --type <t> [--payload <json>]
;   dispatch command cancel --db <file> <command-id>
;   dispatch event list --db <file> [--vehicle <id>] [--limit <n>]
;   dispatch session list --db <file>
;   dispatch key create --output <file>
;   dispatch campaign list --db <file> [--state <s>]
;   dispatch campaign show --db <file> <campaign-id>
;   dispatch campaign create --db <file> --name <n> --software-id <s> --version <v> [--batches <json>]
;   dispatch campaign start|advance|pause|resume|cancel|rollback --db <file> <campaign-id>
;   dispatch simulate --port <n> --vehicle-id <id> [--public-key <hex>] [--event <t>]
;
; Every command but simulate runs one operation of dispatch/core.rkt and
; prints its result as JSON; simulate runs the vehicle simulator of
; dispatch/simulator.rkt against a running backend. The exit code is 0 on
; success, 1 when the operation fails and 2 on a usage error. A command
; that touches the storage takes --db; the database is opened for the
; command and is not part of the operation's input.

#lang racket/base

(require json
         racket/cmdline
         racket/list
         racket/match
         "core.rkt"
         "simulator.rkt"
         "software.rkt"
         "store.rkt")

(provide main)

;; Prints a value as one line of JSON.
(define (emit v)
  (displayln (jsexpr->string v))
  (flush-output))

;; Prints the log of the backend to stderr while serve runs.
(define (log-to-stderr)
  (define receiver (make-log-receiver (current-logger) 'info))
  (thread
   (lambda ()
     (let loop ()
       (define record (sync receiver))
       ;; The Racket internals log at info too; only the backend is shown.
       (unless (regexp-match? #px"racket/contract|collapsible|cm-accomplice" (format "~a" (vector-ref record 1)))
         (eprintf "~a: ~a\n" (vector-ref record 0) (vector-ref record 1)))
       (loop)))))

;; Parses the arguments of serve into the input of the operation.
(define (serve-input)
  (define input (make-hash))
  (command-line
   #:program "dispatch serve"
   #:usage-help "Run the backend until interrupted."
   #:once-each
   [("-d" "--db") d "Path of the SQLite file" (hash-set! input (quote db) d)]
   [("-p" "--port") p "TCP port of the HTTP server (default 8080)" (hash-set! input 'port (string->number p))]
   [("-c" "--channel-port") p "TCP port of the vehicle channel (default 8100, 0 picks a free port)" (hash-set! input 'channel-port (string->number p))]
   [("--packages-dir") d "Directory holding the uploaded packages" (hash-set! input 'packages-dir d)]
   [("--signing-key") k "File holding the 64 hex digits of the seed commands are signed with" (hash-set! input 'signing-key k)]
   [("--heartbeat") h "Heartbeat in milliseconds announced to the vehicles (default 10000)" (hash-set! input 'heartbeat (string->number h))]
   [("--tls-cert") c "Server certificate of the channel; with --tls-key and --tls-ca the channel takes TLS connections only" (hash-set! input 'tls-cert c)]
   [("--tls-key") k "Key of the server certificate" (hash-set! input 'tls-key k)]
   [("--tls-ca") c "CA that issued the device certificates" (hash-set! input 'tls-ca c)]
   [("--download-base") u "Base URL the vehicles download the images from; default the URL of this server" (hash-set! input 'download-base u)])
  (unless (hash-has-key? input 'port) (hash-set! input 'port 8080))
  (unless (hash-has-key? input 'channel-port) (hash-set! input 'channel-port 8100))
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

(define (command-list-input)
  (define input (make-hash))
  (command-line
   #:program "dispatch command list"
   #:once-each [("-d" "--db") d "Path of the SQLite file" (hash-set! input (quote db) d)]
   [("--vehicle") v "Only the commands of this vehicle" (hash-set! input 'vehicle-id v)])
  input)

(define (command-show-input)
  (define input (make-hash))
  (command-line
   #:program "dispatch command show"
   #:once-each [("-d" "--db") d "Path of the SQLite file" (hash-set! input (quote db) d)]
   #:args (command-id) (hash-set! input 'command-id command-id))
  input)

(define (command-create-input)
  (define input (make-hash))
  (command-line
   #:program "dispatch command create"
   #:once-each
   [("-d" "--db") d "Path of the SQLite file" (hash-set! input (quote db) d)]
   [("--vehicle") v "Vehicle the command is for" (hash-set! input 'vehicle-id v)]
   [("--type") t "Command type" (hash-set! input 'type t)]
   [("--payload") p "Payload of the command as JSON, default {}" (hash-set! input 'payload (string->jsexpr p))])
  (unless (hash-has-key? input 'payload) (hash-set! input 'payload (hasheq)))
  input)

(define (command-cancel-input)
  (define input (make-hash))
  (command-line
   #:program "dispatch command cancel"
   #:once-each [("-d" "--db") d "Path of the SQLite file" (hash-set! input (quote db) d)]
   #:args (command-id) (hash-set! input 'command-id command-id))
  input)

(define (event-list-input)
  (define input (make-hash))
  (command-line
   #:program "dispatch event list"
   #:once-each [("-d" "--db") d "Path of the SQLite file" (hash-set! input (quote db) d)]
   [("--vehicle") v "Only the events of this vehicle" (hash-set! input 'vehicle-id v)]
   [("--limit") n "At most this many events" (hash-set! input 'limit (string->number n))])
  input)

(define (session-list-input)
  (define input (make-hash))
  (command-line
   #:program "dispatch session list"
   #:once-each [("-d" "--db") d "Path of the SQLite file" (hash-set! input (quote db) d)])
  input)

(define (signing-key-create-input)
  (define input (make-hash))
  (command-line
   #:program "dispatch key create"
   #:once-each
   [("--output") o "New file the seed is written to" (hash-set! input 'output o)])
  input)

;; The input of a command that takes --db and the campaign id.
(define (campaign-id-input program)
  (define input (make-hash))
  (command-line
   #:program program
   #:once-each [("-d" "--db") d "Path of the SQLite file" (hash-set! input 'db d)]
   #:args (campaign-id) (hash-set! input 'campaign-id campaign-id))
  input)

(define (campaign-list-input)
  (define input (make-hash))
  (command-line
   #:program "dispatch campaign list"
   #:once-each
   [("-d" "--db") d "Path of the SQLite file" (hash-set! input 'db d)]
   [("--state") s "Only the campaigns in this state" (hash-set! input 'state s)])
  input)

(define (campaign-show-input) (campaign-id-input "dispatch campaign show"))
(define (campaign-start-input) (campaign-id-input "dispatch campaign start"))
(define (campaign-advance-input) (campaign-id-input "dispatch campaign advance"))
(define (campaign-pause-input) (campaign-id-input "dispatch campaign pause"))
(define (campaign-resume-input) (campaign-id-input "dispatch campaign resume"))
(define (campaign-cancel-input) (campaign-id-input "dispatch campaign cancel"))
(define (campaign-rollback-input) (campaign-id-input "dispatch campaign rollback"))

(define (campaign-create-input)
  (define input (make-hash))
  (command-line
   #:program "dispatch campaign create"
   #:once-each
   [("-d" "--db") d "Path of the SQLite file" (hash-set! input 'db d)]
   [("--name") n "Name of the campaign, unique" (hash-set! input 'name n)]
   [("--software-id") s "Software of the package to release" (hash-set! input 'software-id s)]
   [("--version") v "Version of the package to release" (hash-set! input 'version v)]
   [("--batches") b "Ordered batches as JSON: [{\"name\":\"canary\",\"ratio\":5},{\"name\":\"full\",\"ratio\":100}]"
    (hash-set! input 'batches (string->jsexpr b))])
  input)

;; The input of a command that takes --db and a positional id.
(define (diag-id-input program key)
  (define input (make-hash))
  (command-line
   #:program program
   #:once-each [("-d" "--db") d "Path of the SQLite file" (hash-set! input 'db d)]
   #:args (id) (hash-set! input key id))
  input)

(define (diag-session-list-input)
  (define input (make-hash))
  (command-line
   #:program "dispatch diag session list"
   #:once-each
   [("-d" "--db") d "Path of the SQLite file" (hash-set! input 'db d)]
   [("--vehicle") v "Only the sessions of this vehicle" (hash-set! input 'vehicle-id v)]
   [("--state") s "Only the sessions in this state (opening, open, closed, failed)"
    (hash-set! input 'state s)])
  input)

(define (diag-session-show-input)
  (diag-id-input "dispatch diag session show" 'session-id "<session-id>"))

(define (diag-session-create-input)
  (define input (make-hash))
  (hash-set! input 'mode "read-only")
  (command-line
   #:program "dispatch diag session create"
   #:once-each
   [("-d" "--db") d "Path of the SQLite file" (hash-set! input 'db d)]
   [("--vehicle") v "Vehicle of the session" (hash-set! input 'vehicle-id v)]
   [("--engineer") e "Name of the engineer who opens the session" (hash-set! input 'engineer e)]
   [("--mode") m "read-only (default) or read-write (needs admin)" (hash-set! input 'mode m)]
   #:multi
   [("--resource") r "Path prefix the session may reach; repeatable, at least one"
    (hash-update! input 'resources (lambda (l) (append l (list r))) '())])
  input)

(define (diag-session-close-input)
  (diag-id-input "dispatch diag session close" 'session-id "<session-id>"))

(define (diag-request-create-input)
  (define input (make-hash))
  (hash-set! input 'method "GET")
  (command-line
   #:program "dispatch diag request create"
   #:once-each
   [("-d" "--db") d "Path of the SQLite file" (hash-set! input 'db d)]
   [("--session") s "Id of an open session" (hash-set! input 'session-id s)]
   [("--method") m "HTTP method (GET, POST, PUT, PATCH, DELETE); GET by default"
    (hash-set! input 'method m)]
   [("--body") b "Request body as JSON text" (hash-set! input 'body b)]
   #:args (path) (hash-set! input 'path path))
  input)

(define (diag-request-show-input)
  (diag-id-input "dispatch diag request show" 'request-id "<request-id>"))

;; The input of `token list`: --db only.
(define (token-list-input)
  (define input (make-hash))
  (command-line
   #:program "dispatch token list"
   #:once-each [("-d" "--db") d "Path of the SQLite file" (hash-set! input 'db d)])
  input)

;; The input of `token create`: --db, --role and the name.
(define (token-create-input)
  (define input (make-hash))
  (command-line
   #:program "dispatch token create"
   #:once-each
   [("-d" "--db") d "Path of the SQLite file" (hash-set! input 'db d)]
   [("--role") r "Role of the token: read, operator or admin (operator)"
    (hash-set! input 'role r)]
   #:args (name) (hash-set! input 'name name))
  (unless (hash-has-key? input 'role) (hash-set! input 'role "operator"))
  input)

(define (token-revoke-input)
  (diag-id-input "dispatch token revoke" 'name "<name>"))
;; Runs the vehicle simulator against a running backend: connects, sends
;; one event when `--event` is given and otherwise stays online and
;; prints every command it receives.
(define (simulate)
  (define host "127.0.0.1")
  (define port #f)
  (define vehicle-id #f)
  (define key #f)
  (define software '())
  (define event #f)
  (define payload (hasheq))
  (command-line
   #:program "dispatch simulate"
   #:once-each
   [("--host") h "Host of the backend, default 127.0.0.1" (set! host h)]
   [("-p" "--port") p "Channel port of the backend" (set! port (string->number p))]
   [("--vehicle-id") v "Id the vehicle sends in hello" (set! vehicle-id v)]
   [("--public-key") k "Backend public key as 64 hex digits" (set! key k)]
   [("--software") s "Software list as JSON, default []" (set! software (string->jsexpr s))]
   [("--event") e "Send one event of this type and exit" (set! event e)]
   [("--payload") p "Payload of the event as JSON, default {}" (set! payload (string->jsexpr p))]
   #:args () (void))
  (unless (and port vehicle-id)
    (raise-user-error "dispatch simulate: --port and --vehicle-id are required"))
  (define sim (simulator-connect #:host host #:port port #:vehicle-id vehicle-id
                                 #:software software #:public-key key))
  (if event
      (begin (emit (hasheq 'event event 'result (symbol->string (simulator-send! sim event payload))))
             (simulator-close! sim)
             0)
      (begin
        (let loop ()
          (define command (sync (simulator-commands sim)))
          (when (eof-object? command) (raise-user-error "dispatch simulate: disconnected"))
          (emit command)
          (loop)))))

;; The commands with storage: the two words that select the command, their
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
        '("package" "register") (cons 'package-register package-register-input)
        '("command" "list") (cons 'command-list command-list-input)
        '("command" "show") (cons 'command-show command-show-input)
        '("command" "create") (cons 'command-create command-create-input)
        '("command" "cancel") (cons 'command-cancel command-cancel-input)
        '("event" "list") (cons 'event-list event-list-input)
        '("session" "list") (cons 'session-list session-list-input)
        '("key" "create") (cons 'signing-key-create signing-key-create-input)
        '("campaign" "list") (cons 'campaign-list campaign-list-input)
        '("campaign" "show") (cons 'campaign-show campaign-show-input)
        '("campaign" "create") (cons 'campaign-create campaign-create-input)
        '("campaign" "start") (cons 'campaign-start campaign-start-input)
        '("campaign" "advance") (cons 'campaign-advance campaign-advance-input)
        '("campaign" "pause") (cons 'campaign-pause campaign-pause-input)
        '("campaign" "resume") (cons 'campaign-resume campaign-resume-input)
        '("campaign" "cancel") (cons 'campaign-cancel campaign-cancel-input)
        '("campaign" "rollback") (cons 'campaign-rollback campaign-rollback-input)
        '("diag" "session" "list") (cons 'diag-session-list diag-session-list-input)
        '("diag" "session" "show") (cons 'diag-session-show diag-session-show-input)
        '("diag" "session" "create") (cons 'diag-session-create diag-session-create-input)
        '("diag" "session" "close") (cons 'diag-session-close diag-session-close-input)
        '("diag" "request" "create") (cons 'diag-request-create diag-request-create-input)
        '("diag" "request" "show") (cons 'diag-request-show diag-request-show-input)
        '("token" "create") (cons 'token-create token-create-input)
        '("token" "list") (cons 'token-list token-list-input)
        '("token" "revoke") (cons 'token-revoke token-revoke-input)))

;; Opens the database named in `input`, runs the operation with the database
;; bound and closes the database again. The `db` and `packages-dir` inputs
;; are not part of the operation's input.
;; The operations that need no database.
(define storage-free '(signing-key-create))

(define (run-with-db operation input)
  (define db (hash-ref input 'db #f))
  (define clean (for/hash ([(k v) (in-hash input)] #:unless (memq k '(db packages-dir))) (values k v)))
  (cond
    [(and (not db) (memq operation storage-free)) (call operation clean #:role 'admin)]
    [else
     (unless db
       (raise-user-error "~a: --db is required" operation))
     (define store (open-store db))
     (dynamic-wind
       void
       (lambda ()
         (parameterize ([current-store store]
                        [current-packages-dir (hash-ref input 'packages-dir #f)])
           (call operation clean #:role 'admin)))
       (lambda () (store-close store)))]))

;; Runs one operation and prints its result. Returns the exit code.
(define (run thunk)
  (with-handlers ([exn:fail? (lambda (e)
                               (eprintf "~a\n" (exn-message e))
                               1)])
    (emit (thunk))
    0))

;; The usage line printed on a usage error.
(define usage "usage: dispatch [--help | version | serve | vehicle ... | group ... | package ... | command ... | event ... | session ... | key ... | campaign ... | diag ... | token ... | simulate]")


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
       (log-to-stderr)
       (run (lambda ()
              (define result (call 'serve input #:role 'admin))
              (emit result)
              (do () (#f) (sleep 60)) ; serve runs until interrupted
              result))]
      [(list "simulate" rest ...)
       (with-handlers ([exn:fail? (lambda (e) (eprintf "~a\n" (exn-message e)) 1)])
         (parameterize ([current-command-line-arguments (list->vector rest)])
           (simulate)))]
      [(list _ _ rest ...)
       ;; Three words name a command of a sub-group (`diag session create`),
       ;; two words a command of a group.
       (define nested (and (pair? rest) (hash-ref commands (take args 3) #f)))
       (define entry (or nested (hash-ref commands (take args 2) #f)))
       (unless entry
         (raise-user-error usage))
       (define input (parameterize ([current-command-line-arguments
                                     (list->vector (if nested (cdr rest) rest))])
                       ((cdr entry))))
       (run (lambda () (run-with-db (car entry) input)))]
      [_ (raise-user-error usage)])))