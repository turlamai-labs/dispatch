; dispatch/main.rkt
;
; Command line entry point, a thin adapter over the operation table.
;
;   dispatch --help                      Print the operation table as JSON
;   dispatch version                     Run the version operation
;   dispatch serve --port <n> --db <file> [--packages-dir <dir>]
;
; Every command runs one operation of dispatch/core.rkt and prints its result
; as JSON. The exit code is 0 on success, 1 when the operation fails and 2 on
; a usage error.

#lang racket/base

(require json
         racket/cmdline
         racket/match
         "core.rkt")

(provide main)

;; Prints a value as one line of JSON.
(define (emit v)
  (displayln (jsexpr->string v)))

;; Parses the arguments of serve into the input of the operation.
(define (serve-input)
  (define port 8080)
  (define db #f)
  (define packages-dir #f)
  (command-line
   #:program "dispatch serve"
   #:usage-help "Run the backend until interrupted."
   #:once-each
   [("-p" "--port") p "TCP port of the HTTP server (default 8080)" (set! port (string->number p))]
   [("-d" "--db") d "Path of the SQLite file" (set! db d)]
   [("--packages-dir") d "Directory holding the uploaded packages" (set! packages-dir d)])
  (unless db
    (raise-user-error "serve: --db is required"))
  (define input (hash 'port port 'db db))
  (if packages-dir (hash-set input 'packages-dir packages-dir) input))

;; Runs one operation and prints its result. Returns the exit code.
(define (run name input)
  (with-handlers ([exn:fail? (lambda (e)
                               (eprintf "~a\n" (exn-message e))
                               1)])
    (define result (call name input #:role (quote admin)))
    (emit result)
    (when (eq? name (quote serve)) (do () (#f) (sleep 60))) ; Runs until interrupted.
    0))

;; Entry point. `argv` defaults to the command line of the process.
(define (main . argv)
  (define args (if (null? argv) (vector->list (current-command-line-arguments)) argv))
  (with-handlers ([exn:fail? (lambda (e) (eprintf "~a\n" (exn-message e)) 2)])
    (match args
      [(or (list "--help") (list "-h") (list)) (emit (table->jsexpr)) 0]
      [(list "version") (run 'version (hash))]
      [(list "serve" rest ...)
       (define input (parameterize ([current-command-line-arguments (list->vector rest)])
                       (serve-input)))
       (run 'serve input)]
      [_ (eprintf "usage: dispatch [--help | version | serve]\n") 2])))
