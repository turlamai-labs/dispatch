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
         racket/path
         "table.rkt")

(provide (struct-out store)
         current-store
         open-store
         store-close
         store-schema-version
         require-store

         with-transaction)
;; The database connection of a running backend.
(struct store (connection) #:transparent)

;; The open store; not-ready when none is open.
(define (require-store)
  (define s (current-store))
  (unless s
    (fail 'not-ready "no database is open"))
  s)

;; Runs `body` with the connection inside one transaction of the store; a
;; failure of `body` rolls the transaction back before it is raised again.
;; The body returns one value.
(define (with-transaction body)
  (define conn (store-connection (require-store)))
  (start-transaction conn)
  (with-handlers ([exn? (lambda (e) (rollback-transaction conn) (raise e))])
    (define result (body conn))
    (commit-transaction conn)
    result))

;; The store the operations of the current use case work on, #f when none
;; is open.
(define current-store (make-parameter #f))

;; Schema version written by this release. Bump it with every schema change
;; and add the matching step to `schema-steps`.
;; The current schema version.
(define current-schema-version 7)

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

;; Step 4: the channel. A command is queued for one vehicle and stays
;; queued until the vehicle's session delivers it (`sent`); the modules
;; that created it close it when the result event arrives. `sequence` is
;; the number the channel assigned when the command was signed and
;; written; the vehicle refuses a number that does not increase. The last
;; number written per vehicle is kept in `vehicle.last_sequence` so that
;; a restarted backend never goes backwards. An event is what a vehicle
;; reported; a resent event is recognised by its id and not stored twice.
(define (schema-step-4 conn)
  (query-exec conn
    "CREATE TABLE command (
       command_id TEXT PRIMARY KEY,
       vehicle_id TEXT NOT NULL REFERENCES vehicle(vehicle_id) ON DELETE CASCADE,
       type TEXT NOT NULL,
       payload TEXT NOT NULL,
       state TEXT NOT NULL,
       sequence INTEGER,
       created TEXT NOT NULL,
       sent TEXT)")
  (query-exec conn
    "CREATE INDEX command_vehicle ON command (vehicle_id, state)")
  (query-exec conn
    "CREATE TABLE event (
       event_id TEXT PRIMARY KEY,
       vehicle_id TEXT NOT NULL REFERENCES vehicle(vehicle_id) ON DELETE CASCADE,
       type TEXT NOT NULL,
       payload TEXT NOT NULL,
       received TEXT NOT NULL)")
  (query-exec conn
    "CREATE INDEX event_vehicle ON event (vehicle_id, received)")
  (query-exec conn "ALTER TABLE vehicle ADD COLUMN last_sequence INTEGER NOT NULL DEFAULT 0"))
;; Step 5: the OTA campaigns. A campaign releases one package through
;; ordered batches; an assignment is one vehicle of one campaign, from
;; the download to the installed (or rolled back) software. `previous`
;; is the software the vehicle reported before the download, kept for
;; the rollback. The state of an assignment follows the events of the
;; vehicle: pending, downloading, downloaded, installing,
;; pending-confirm (installed, waiting for the confirmation after a
;; reboot), installed, rolling-back, rolled-back, failed, aborted.
(define (schema-step-5 conn)
  ;; The signature of the manifest is kept with the package so that a
  ;; download can be queued without the package directory.
  (query-exec conn "ALTER TABLE package ADD COLUMN signature TEXT")
  (query-exec conn
    "CREATE TABLE campaign (
       campaign_id TEXT PRIMARY KEY,
       name TEXT NOT NULL UNIQUE,
       software_id TEXT NOT NULL,
       version TEXT NOT NULL,
       state TEXT NOT NULL,
       created TEXT NOT NULL,
       started TEXT,
       finished TEXT,
       detail TEXT)")
  (query-exec conn
    "CREATE TABLE batch (
       batch_id TEXT PRIMARY KEY,
       campaign_id TEXT NOT NULL REFERENCES campaign(campaign_id) ON DELETE CASCADE,
       position INTEGER NOT NULL,
       name TEXT NOT NULL,
       ratio INTEGER NOT NULL,
       state TEXT NOT NULL,
       released TEXT,
       UNIQUE (campaign_id, position))")
  (query-exec conn
    "CREATE TABLE assignment (
       assignment_id TEXT PRIMARY KEY,
       campaign_id TEXT NOT NULL REFERENCES campaign(campaign_id) ON DELETE CASCADE,
       batch_id TEXT NOT NULL REFERENCES batch(batch_id) ON DELETE CASCADE,
       vehicle_id TEXT NOT NULL REFERENCES vehicle(vehicle_id) ON DELETE CASCADE,
       state TEXT NOT NULL,
       previous TEXT,
       received_bytes INTEGER,
       total_bytes INTEGER,
       result TEXT,
       detail TEXT,
       created TEXT NOT NULL,
       updated TEXT NOT NULL,
       UNIQUE (campaign_id, vehicle_id))")
  (query-exec conn
    "CREATE INDEX assignment_campaign ON assignment (campaign_id, state)")
  (query-exec conn
    "CREATE INDEX assignment_vehicle ON assignment (vehicle_id, state)"))
;; Schema step 6: the remote diagnostic sessions and their requests.
(define (schema-step-6 conn)
  (query-exec conn
    "CREATE TABLE diag_session (
       session_id TEXT PRIMARY KEY,
       vehicle_id TEXT NOT NULL,
       mode TEXT NOT NULL,
       resources TEXT NOT NULL,
       state TEXT NOT NULL,
       engineer TEXT NOT NULL,
       created TEXT NOT NULL,
       opened TEXT,
       closed TEXT,
       detail TEXT,
       FOREIGN KEY (vehicle_id) REFERENCES vehicle(vehicle_id) ON DELETE CASCADE)")
  (query-exec conn
    "CREATE INDEX diag_session_vehicle ON diag_session (vehicle_id, state)")
  (query-exec conn
    "CREATE TABLE diag_request (
       request_id TEXT PRIMARY KEY,
       session_id TEXT NOT NULL,
       method TEXT NOT NULL,
       path TEXT NOT NULL,
       body TEXT,
       state TEXT NOT NULL,
       status INTEGER,
       response TEXT,
       detail TEXT,
       created TEXT NOT NULL,
       answered TEXT,
       FOREIGN KEY (session_id) REFERENCES diag_session(session_id) ON DELETE CASCADE)")
  (query-exec conn
    "CREATE INDEX diag_request_session ON diag_request (session_id, created)"))

;; Schema step 7: the API tokens. Only the SHA-256 of a token is stored.
(define (schema-step-7 conn)
  (query-exec conn
    "CREATE TABLE api_token (
       token_hash TEXT PRIMARY KEY,
       name TEXT NOT NULL UNIQUE,
       role TEXT NOT NULL,
       created TEXT NOT NULL,
       last_used TEXT,
       revoked TEXT)"))

;; The schema steps in order; step n brings the schema from version n-1 to n.
  (define schema-steps
    (vector schema-step-1 schema-step-2 schema-step-3 schema-step-4 schema-step-5 schema-step-6 schema-step-7))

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
