; dispatch/store.rkt
;
; Storage. Every persistent record (vehicles, packages, campaigns, sessions)
; lives in one SQLite file; the operation table never exposes SQL.
;
; The schema is versioned by the `meta` table. Opening an existing file
; migrates it forward, one step per version; opening a new file creates the
; current schema by running every step.
;
; Operations reach the database through the `current-store` parameter: the
; `serve` operation sets it for the lifetime of the server, the CLI sets it
; around one command.

#lang racket/base

(require db
         racket/contract
         racket/file
         racket/format
         racket/path)

(provide (struct-out store)
         current-store
         open-store
         store-close
         store-schema-version)

;; The database connection of a running backend.
(struct store (connection) #:transparent)

;; The store the operations of the current use case work on, #f when none
;; is open.
(define current-store (make-parameter #f))

;; Schema version written by this release. Bump it with every schema change
;; and add the matching step to `schema-steps`.
(define current-schema-version 3)

;; Step 1: the metadata table and the audit trail.
(define (schema-step-1 conn)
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

;; Step 2: the fleet. A vehicle is identified by the id the vehicle sends
;; in `hello`; its VIN, hardware and certificate subject are registered by
;; the operator. The software state is what the vehicle last reported; a
;; group selects vehicles by model, hardware and region or by an explicit
;; list of vehicles.
(define (schema-step-2 conn)
  (query-exec conn
    "CREATE TABLE vehicle (
       vehicle_id TEXT PRIMARY KEY,
       vin TEXT UNIQUE,
       hardware TEXT,
       certificate_subject,
       created TEXT NOT NULL,
       last_seen TEXT)")
  (query-exec conn
    "CREATE TABLE vehicle_software (
       vehicle_id TEXT NOT NULL REFERENCES vehicle(vehicle_id) ON DELETE CASCADE,
       ecu TEXT NOT NULL,
       software_id TEXT NOT NULL,
       version TEXT NOT NULL,
       reported TEXT NOT NULL,
       PRIMARY KEY (vehicle_id, ecu, software_id))")
  (query-exec conn
    "CREATE TABLE vehicle_group (
       name TEXT PRIMARY KEY,
       model TEXT NOT NULL,
       hardware TEXT NOT NULL,
       region TEXT NOT NULL,
       created TEXT NOT NULL)")
  (query-exec conn
    "CREATE TABLE vehicle_group_member (
       group_name TEXT NOT NULL REFERENCES vehicle_group(name) ON DELETE CASCADE,
       vehicle_id TEXT NOT NULL REFERENCES vehicle(vehicle_id) ON DELETE CASCADE,
       PRIMARY KEY (group_name, vehicle_id))")
  (query-exec conn
    "CREATE INDEX vehicle_software_vehicle ON vehicle_software (vehicle_id)"))

;; Step 3: the software packages. A package is one version of a software
;; id, stored under the packages directory; its components are what the
;; manifest lists for the vehicles. The signing key is the public key of
;; the `machining` instance that signed the first version of a software
;; id; every later version must be signed with the same key.
(define (schema-step-3 conn)
  (query-exec conn
    "CREATE TABLE package (
       software_id TEXT NOT NULL,
       version TEXT NOT NULL,
       compatible_hardware TEXT NOT NULL,
       registered TEXT NOT NULL,
       PRIMARY KEY (software_id, version))")
  (query-exec conn
    "CREATE TABLE package_component (
       software_id TEXT NOT NULL,
       version TEXT NOT NULL,
       position INTEGER NOT NULL,
       ecu TEXT NOT NULL,
       slot TEXT,
       address TEXT,
       image TEXT NOT NULL,
       size INTEGER NOT NULL,
       sha256 TEXT NOT NULL,
       PRIMARY KEY (software_id, version, position),
       FOREIGN KEY (software_id, version) REFERENCES package(software_id, version) ON DELETE CASCADE)")
  (query-exec conn
    "CREATE TABLE signing_key (
       software_id TEXT PRIMARY KEY,
       public_key TEXT NOT NULL)"))

;; The schema steps in order; step n brings the schema from version n-1 to n.
(define schema-steps (vector schema-step-1 schema-step-2 schema-step-3))

;; Runs the schema steps from `from` (exclusive) to `to` (inclusive).
(define (apply-steps conn from to)
  (for ([step (in-vector schema-steps from to)])
    (step conn))
  (query-exec conn
    "INSERT OR REPLACE INTO meta (key, value) VALUES ('schema-version', $1)"
    (number->string to)))

;; Brings the schema of `conn` up to current-schema-version. Returns the
;; version found before the migration.
(define (migrate conn)
  (define version (schema-version conn))
  (cond
    [(> version current-schema-version)
     (error 'store "database schema version ~a is newer than this release" version)]
    [(< version current-schema-version)
     (apply-steps conn version current-schema-version)]))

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
  (unless (path-string? path)
    (error 'store "database path must be a path or a string"))
  (define file (path->complete-path (if (path? path) (path->string path) path)))
  (make-directory* (path-only file))
  (define conn (sqlite3-connect #:database file #:mode 'create))
  (migrate conn)
  (store conn))

;; Closes the database.
(define (store-close s)
  (disconnect (store-connection s)))
