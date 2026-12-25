; test/fleet-test.rkt
;
; Table-level tests of the fleet operations: registration, listing, the
; software state written by the channel side, groups and their errors;
; the migration of a schema version 1 database; the CLI commands.

#lang racket/base

(require db
         json
         racket/cmdline
         racket/file
         racket/format
         racket/list
         racket/path
         racket/port
         racket/string
         racket/system
         (except-in rackunit fail)
         "../dispatch/core.rkt"
         "../dispatch/fleet.rkt"
         "../dispatch/store.rkt"
         "../dispatch/time.rkt")

(define tmp (make-temporary-file "dispatch-fleet-~a"))
(delete-file tmp)
(make-directory tmp)
(define db-path (build-path tmp "fleet.db"))

(define store (open-store db-path))
(current-store store)

(eprintf "stage: time")
;; Time stamps are ISO 8601 in UTC with milliseconds.
(check-equal? (instant->iso 123)
              "1970-01-01T00:00:00.123Z")
(check-true (iso-timestamp? (now-iso)))
(check-false (iso-timestamp? "2026-12-25 08:00:00"))

(eprintf "stage: not-ready")
;; Without a database every fleet operation fails with not-ready.
(parameterize ([current-store #f])
  (check-exn #rx"not-ready" (lambda () (call 'vehicle-list (hash) #:role 'admin))))

(eprintf "stage: register")
;; An operator registers a vehicle; a duplicate is a conflict, a VIN with a
;; forbidden letter is refused before the operation runs.
(define created (call 'vehicle-create
                      (hash 'vehicle-id "veh-0001" 'vin "LSVAA1234ABC56789" ; synthetic
                            'hardware "board-a" 'certificate-subject "CN=veh-0001")
                      #:role 'operator))
(check-equal? (hash-ref created 'vehicle-id) "veh-0001")
(check-exn #rx"conflict" (lambda () (call 'vehicle-create
                                          (hash 'vehicle-id "veh-0001" 'vin "LSVAA1234ABC56790"
                                                'hardware "board-a" 'certificate-subject "CN=x")
                                          #:role 'operator)))
(check-exn #rx"invalid-argument: field vin must be a string"
           (lambda () (call 'vehicle-create
                            (hash 'vehicle-id "veh-x" 'vin "LSVAA1234ABC56789O" ; O is forbidden
                                  'hardware "board-a" 'certificate-subject "CN=x")
                            #:role 'operator)))
(check-exn #rx"permission-denied" (lambda () (call 'vehicle-create (hash) #:role 'read)))

(eprintf "stage: channel side")
;; The channel registers a vehicle it has not seen and records its software.
(check-equal? (fleet-ensure-vehicle! "veh-0002" #:certificate-subject "CN=veh-0002") 'created)
(check-equal? (fleet-ensure-vehicle! "veh-0002") 'existing)
(define software (list (hasheq 'ecu "soc" 'id "com.example.radar-app" 'version "2.3.1")
                       (hasheq 'ecu "mcu" 'id "com.example.radar-mcu" 'version "1.0.4")))
(check-equal? (fleet-record-software! "veh-0002" software) 2)
(fleet-touch! "veh-0002")
;; A second report replaces the state instead of appending to it.
(check-equal? (fleet-record-software! "veh-0002" (list (car software))) 1)
(check-exn #rx"not-found" (lambda () (fleet-record-software! "veh-none" software)))
(check-exn #rx"invalid-argument" (lambda () (fleet-record-software! "veh-0002" (list (hasheq 'ecu "soc")))))

(eprintf "stage: show")
(define shown (call 'vehicle-show (hash 'vehicle-id "veh-0002") #:role 'read))
(check-false (hash-has-key? shown 'vin))
(check-equal? (hash-ref shown 'certificate-subject) "CN=veh-0002")
(check-equal? (hash-ref shown 'software)
              (list (hasheq 'ecu "soc" 'id "com.example.radar-app" 'version "2.3.1"
                            'reported (hash-ref (first (hash-ref shown 'software)) 'reported))))
(check-true (iso-timestamp? (hash-ref shown 'last-seen)))
(check-exn #rx"not-found" (lambda () (call 'vehicle-show (hash 'vehicle-id "veh-none"))))

(eprintf "stage: groups")
;; A group lists its members; a member must be registered; names are unique.
(define g (call 'group-create (hash 'name "radar-a" 'model "radar" 'hardware "board-a"
                                   'region "cn" 'vehicles '("veh-0001" "veh-0002" "veh-0001"))
                #:role 'operator))
(check-equal? (hash-ref g 'name) "radar-a")
(define shown-group (call 'group-show (hash 'name "radar-a")))
(check-equal? (hash-ref shown-group 'vehicles) '("veh-0001" "veh-0002"))
(check-exn #rx"not-found" (lambda () (call 'group-create
                                          (hash 'name "radar-b" 'model "radar" 'hardware "board-a"
                                                'region "cn" 'vehicles '("veh-none"))
                                          #:role 'operator)))
(check-exn #rx"conflict" (lambda () (call 'group-create
                                         (hash 'name "radar-a" 'model "radar" 'hardware "board-a"
                                               'region "cn" 'vehicles '())
                                         #:role 'operator)))
(check-equal? (map (lambda (x) (hash-ref x 'name)) (hash-ref (call 'group-list (hash)) 'groups))
              '("radar-a"))
(check-exn #rx"not-found" (lambda () (call 'group-show (hash 'name "radar-b"))))

(eprintf "stage: list")
;; The list shows every vehicle or the members of one group; a group that
;; does not exist is not-found; an unknown input field is refused.
(check-equal? (map (lambda (v) (hash-ref v 'vehicle-id)) (hash-ref (call 'vehicle-list (hash)) 'vehicles))
              '("veh-0001" "veh-0002"))
(check-equal? (map (lambda (v) (hash-ref v 'vehicle-id))
                   (hash-ref (call 'vehicle-list (hash 'group "radar-a")) 'vehicles))
              '("veh-0001" "veh-0002"))
(check-equal? (hash-ref (first (hash-ref (call 'vehicle-list (hash)) 'vehicles)) 'groups) '("radar-a"))
(check-exn #rx"not-found" (lambda () (call 'vehicle-list (hash 'group "radar-b"))))
(check-exn #rx"invalid-argument: field limit is not an input of vehicle-list"
           (lambda () (call 'vehicle-list (hash 'limit 10))))

(eprintf "stage: schema")
(check-equal? (store-schema-version store) 7)
(store-close store)
(current-store #f)

(eprintf "stage: migration")
;; A database of schema version 1 (the core release) migrates to the
;; current version and keeps its records.
(define old-path (build-path tmp "old.db"))
(define old (sqlite3-connect #:database old-path #:mode 'create))
(query-exec old "CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
(query-exec old "CREATE TABLE audit (
                  id INTEGER PRIMARY KEY AUTOINCREMENT,
                  time TEXT NOT NULL,
                  actor TEXT NOT NULL,
                  operation TEXT NOT NULL,
                  result TEXT NOT NULL)")
(query-exec old "INSERT INTO meta VALUES ('schema-version', '1')")
(query-exec old "INSERT INTO audit (time, actor, operation, result) VALUES ('t', 'a', 'version', 'ok')")
(disconnect old)
(define migrated (open-store old-path))
(check-equal? (store-schema-version migrated) 7)
(check-equal? (query-value (store-connection migrated) "SELECT COUNT(*) FROM audit") 1)
(check-equal? (query-value (store-connection migrated) "SELECT COUNT(*) FROM vehicle") 0)
(store-close migrated)
;; A database from a newer release is refused.
(define new-path (build-path tmp "new.db"))
(define newer (sqlite3-connect #:database new-path #:mode 'create))
(query-exec newer "CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
(query-exec newer "INSERT INTO meta VALUES ('schema-version', '99')")
(disconnect newer)
(check-exn #rx"newer than this release" (lambda () (open-store new-path)))

(eprintf "stage: cli")
;; The CLI runs the same operations against the database.
(define (root)
  (let loop ([dir (current-directory)])
    (if (file-exists? (build-path dir "dispatch.rkt"))
        dir
        (loop (build-path dir "..")))))
(define (cli . args)
  (define out (make-temporary-file "dispatch-cli-~a" #f tmp))
  (define racket (find-executable-path "racket"))
  (define stdout (open-output-file out #:exists (quote truncate)))
  (define-values (p _in _out _err)
    (apply subprocess stdout #f stdout racket
           (path->string (build-path (root) "dispatch.rkt")) (map ~a args)))
  (subprocess-wait p)
  (close-output-port stdout)
  (define ok (zero? (subprocess-status p)))
  (define text (file->string out))
  (delete-file out)
  (values ok text))
(define-values (ok text) (cli "vehicle" "list" "--db" (path->string db-path)))
(check-true ok)
(check-equal? (map (lambda (v) (hash-ref v 'vehicle-id))
                   (hash-ref (with-input-from-string text read-json) 'vehicles))
              '("veh-0001" "veh-0002"))
(define-values (ok2 text2) (cli "vehicle" "show" "--db" (path->string db-path) "veh-none"))
(check-false ok2)
(check-true (string-contains? text2 "not-found"))
(define-values (ok3 text3) (cli "vehicle" "list" "--db" (path->string db-path) "--limit" "5"))
(check-false ok3)

(delete-directory/files tmp)
