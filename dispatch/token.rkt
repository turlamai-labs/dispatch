; dispatch/token.rkt
;
; API tokens. A token names an agent and carries a role; the REST API maps
; the bearer token of a request to that role and runs the operation with it.
; Only the SHA-256 of a token is stored, the token itself is shown once, when
; it is created. A revoked token stays in the table as the audit record.

#lang racket/base

(require db
         racket/format
         racket/match
         racket/random
         racket/string
         "ed25519.rkt"
         "hash.rkt"
         "message.rkt"
         "store.rkt"
         "table.rkt"
         "time.rkt")

(provide token-operations
         token-role)

;; ------------------------------------------------------------- predicates
;; A token name: 1 to 64 characters.
(define (token-name? v)
  (and (string? v) (<= 1 (string-length v) 64) (not (equal? (string-trim v) ""))))

;; A role name of the table.
;; A role as the API and the CLI name it: a string.
(define (role? v) (and (string? v) (member (string->symbol v) roles) #t))

;; A bearer token as handed out: `dpt_` and 64 hexadecimal characters.
(define (bearer? v)
  (and (string? v) (regexp-match? #px"^dpt_[0-9a-f]{64}$" v)))

;; ------------------------------------------------------------- helpers
;; The hex SHA-256 of a token.
(define (token-hash token)
  (bytes->hex (sha256 (string->bytes/utf-8 token))))

;; One token as JSON, without anything that could be used to log in.
(define (token-summary row)
  (match-define (vector name role created last-used revoked) row)
  (define h (hasheq 'name name 'role role 'created created))
  (for/fold ([h h]) ([(k v) (in-hash (hasheq 'last-used last-used 'revoked revoked))])
    (if (sql-null? v) h (hash-set h k v))))

;; ------------------------------------------------------------- lookup
;; The role of a bearer token, or #f when it is unknown or revoked. The
;; time of the lookup is recorded as the last use.
(define (token-role token)
  (and (bearer? token)
       (let ()
         (define conn (store-connection (require-store)))
         (define rows
           (query-rows conn
             "SELECT role FROM api_token WHERE token_hash = $1 AND revoked IS NULL"
             (token-hash token)))
         (unless (null? rows)
           (query-exec conn "UPDATE api_token SET last_used = $1 WHERE token_hash = $2"
                       (now-iso) (token-hash token)))
         (and (pair? rows) (string->symbol (vector-ref (car rows) 0))))))

;; ------------------------------------------------------------- operations
(define op-token-create
  (operation
   'token-create 'admin
   (list (field 'name #t token-name? "string" "Name of the agent, unique")
         (field 'role #t role? "string" "Role of the agent: read, operator or admin"))
   "Create an API token; the token is returned once and not stored."
   (hasheq 'name "string" 'role "string" 'token "string" 'created "string")
   (lambda (input)
     (define role (hash-ref input (quote role)))
     (define token (string-append "dpt_" (bytes->hex (crypto-random-bytes 32))))
     (define created (now-iso))
     (with-transaction
      (lambda (conn)
        (define rows (query-rows conn "SELECT revoked FROM api_token WHERE name = $1"
                                  (hash-ref input 'name)))
        (unless (or (null? rows) (not (sql-null? (vector-ref (car rows) 0))))
          (fail 'conflict "token ~a already exists, revoke it first" (hash-ref input 'name)))
        (query-exec conn
          "INSERT OR REPLACE INTO api_token (token_hash, name, role, created, last_used, revoked)
           VALUES ($1, $2, $3, $4, NULL, NULL)"
          (token-hash token) (hash-ref input 'name) role created)))
     (hasheq 'name (hash-ref input 'name) 'role role 'token token 'created created))))

(define op-token-list
  (operation
   'token-list 'admin
   '()
   "List the API tokens without their secrets, newest first."
   (hasheq 'tokens "array of token")
   (lambda (input)
     (hasheq 'tokens
             (for/list ([row (in-list (query-rows (store-connection (require-store))
                                        "SELECT name, role, created, last_used, revoked FROM api_token
                                         ORDER BY created DESC"))])
               (token-summary row))))))

(define op-token-revoke
  (operation
   'token-revoke 'admin
   (list (field 'name #t token-name? "string" "Name of the token"))
   "Revoke an API token; it stops working at once and stays in the record."
   (hasheq 'name "string" 'revoked "string")
   (lambda (input)
     (define conn (store-connection (require-store)))
     (define rows (query-rows conn "SELECT 1 FROM api_token WHERE name = $1 AND revoked IS NULL"
                               (hash-ref input 'name)))
     (when (null? rows)
       (fail 'not-found "token ~a" (hash-ref input 'name)))
     (define revoked (now-iso))
     (query-exec conn "UPDATE api_token SET revoked = $1 WHERE name = $2"
                 revoked (hash-ref input 'name))
     (hasheq 'name (hash-ref input 'name) 'revoked revoked))))

(define token-operations
  (list op-token-create
        op-token-list
        op-token-revoke))