; dispatch/store.rkt
;
; Storage. Every persistent record (vehicles, packages, campaigns, sessions)
; lives in one SQLite file; the operation table never exposes SQL.
;
; The schema is versioned by the `meta` table. Opening an existing file
; migrates it forward; opening a new file creates the current schema.

#lang racket/base

(require racket/file racket/path db)

(provide (struct-out store)
         open-store
         store-close
         store-schema-version)

;; The database connection of a running backend.
(struct store (connection) #:transparent)

;; Schema version written by this release. Bump it with every schema change
;; and add the matching migration step in migrate.
(define current-schema-version 1)

;; Creates the schema of an empty database.
(define (create-schema conn)
  (query-exec conn
    "CREATE TABLE meta (
       key TEXT PRIMARY KEY,
       value TEXT NOT NULL)")
  (query-exec conn
    "CREATE TABLE audit (
       id INTEGER PRIMARY KEY AUTOINCREMENT,
       time TEXT NOT NULL,
       actor TEXT NOT NULL,
       operation TEXT NOT NULL,
       result TEXT NOT NULL)"))

;; Brings the schema of `conn` up to current-schema-version. Returns the
;; version found before the migration.
(define (migrate conn)
  (define version (schema-version conn))
  (cond
    [(> version current-schema-version)
     (error (quote store) "database schema version ~a is newer than this release" version)]
    [(and (> version 0) (< version current-schema-version))
     (error (quote store) "no migration from schema version ~a" version)])
  version)

;; Returns the schema version recorded in the database, 0 for a new file.
(define (schema-version conn)
  (define tables (query-rows conn "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'meta'"))
  (if (null? tables)
      0
      (string->number (query-value conn "SELECT value FROM meta WHERE key = 'schema-version'"))))

;; Reads the schema version of a store.
(define (store-schema-version s)
  (schema-version (store-connection s)))

;; Opens the database at `path`, creating it and its directory when needed.
(define (open-store path)
  (define file (if (path-string? path) path (error 'store "database path must be a string")))
  (define parent (path-only (path->complete-path file)))
  (when parent (make-directory* parent))
  (define conn (sqlite3-connect #:database file #:mode (quote create)))
  (define version (migrate conn))
  (when (zero? version)
    (create-schema conn)
    (query-exec conn "INSERT INTO meta (key, value) VALUES ('schema-version', $1)"
                 (number->string current-schema-version)))
  (store conn))

;; Closes the database.
(define (store-close s)
  (disconnect (store-connection s)))
