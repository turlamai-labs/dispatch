; dispatch/fleet.rkt
;
; The fleet: vehicles, their software state and the groups that select
; them for a campaign.
;
; A vehicle is keyed by the `vehicle-id` it sends in `hello`. An operator
; registers it with its VIN, hardware and the subject of its device
; certificate; the channel module registers a vehicle it has not seen
; before with what the connection knows and the operator completes the
; record later. The software state is replaced by every `software-report`.
;
; Every use case is one operation of the table. The channel module uses
; the three functions at the end directly: they are the write side of the
; events, not use cases an operator runs.

#lang racket/base

(require racket/contract
         racket/format
         racket/list
         racket/match
         racket/string
         db
         "store.rkt"
         "table.rkt"
         "time.rkt")

(provide fleet-operations
         fleet-ensure-vehicle!
         fleet-record-software!
         fleet-touch!)

;; ------------------------------------------------------------- predicates
;; Identifiers and names: 1 to 64 characters from a conservative set, so
;; that they are safe in file names, URLs and SQL alike.
(define (identifier? v)
  (and (string? v)
       (regexp-match? #px"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$" v)))

;; A VIN (ISO 3779): 17 characters, digits and capital letters without
;; I, O and Q.
(define (vin? v)
  (and (string? v)
       (= (string-length v) 17)
       (regexp-match? #px"^[A-HJ-NPR-Z0-9]{17}$" v)))

;; A non-empty text of at most 256 characters.
(define (text? v)
  (and (string? v)
       (<= 1 (string-length v) 256)
       (not (equal? (string-trim v) ""))))

;; A non-empty list of identifiers.
(define (identifier-list? v)
  (and (list? v) (andmap identifier? v)))

;; One software entry of a `software-report`: ecu, id and version.
(define (software-entry? v)
  (and (hash? v)
       (hash-has-key? v 'ecu) (hash-has-key? v 'id) (hash-has-key? v 'version)
       (andmap (lambda (k) (text? (hash-ref v k))) '(ecu id version))))

;; A list of software entries.
(define (software-list? v)
  (and (list? v) (andmap software-entry? v)))

;; ------------------------------------------------------------- access
;; Returns the open store or fails with not-ready.
(define (require-store)
  (define s (current-store))
  (unless s
    (fail 'not-ready "no database is open"))
  s)

;; Runs `body` inside one transaction of the store.
(define (with-transaction body)
  (define conn (store-connection (require-store)))
  (start-transaction conn)
  (with-handlers ([exn? (lambda (e) (rollback-transaction conn) (raise e))])
    (define result (body conn))
    (commit-transaction conn)
    result))

;; Whether a vehicle exists.
(define (vehicle-exists? conn vehicle-id)
  (not (null? (query-rows conn "SELECT 1 FROM vehicle WHERE vehicle_id = $1" vehicle-id))))

;; The groups a vehicle belongs to, by name.
(define (vehicle-groups conn vehicle-id)
  (map (lambda (row) (vector-ref row 0))
       (query-rows conn
         "SELECT g.name FROM vehicle_group g
          JOIN vehicle_group_member m ON m.group_name = g.name
          WHERE m.vehicle_id = $1 ORDER BY g.name" vehicle-id)))

;; The software state of a vehicle as a JSON list.
(define (vehicle-software conn vehicle-id)
  (for/list ([row (in-list (query-rows conn
                          "SELECT ecu, software_id, version, reported FROM vehicle_software
                           WHERE vehicle_id = $1 ORDER BY ecu, software_id" vehicle-id))])
    (match-define (vector ecu software-id version reported) row)
    (hasheq 'ecu ecu 'id software-id 'version version 'reported reported)))

;; One vehicle as JSON without its software state.
(define (vehicle-summary conn row)
  (match-define (vector vehicle-id vin hardware subject created last-seen) row)
  (define base (hasheq 'vehicle-id vehicle-id
                       'created created
                       'groups (vehicle-groups conn vehicle-id)))
  (define (with v k h) (if (present? v) (hash-set h k v) h))
  (with hardware 'hardware
    (with subject 'certificate-subject
      (with vin 'vin
        (with last-seen 'last-seen base)))))

;; Whether a nullable column holds a value.
(define (present? v)
  (and v (not (sql-null? v))))

;; Whether the group `name` exists.
(define (group-exists? conn name)
  (not (null? (query-rows conn "SELECT 1 FROM vehicle_group WHERE name = $1" name))))

;; The members of a group as a list of vehicle ids.
(define (group-members conn name)
  (map (lambda (row) (vector-ref row 0))
       (query-rows conn
         "SELECT vehicle_id FROM vehicle_group_member WHERE group_name = $1 ORDER BY vehicle_id"
         name)))

;; One group as JSON.
(define (group-summary conn row)
  (match-define (vector name model hardware region created) row)
  (hasheq 'name name
          'model model
          'hardware hardware
          'region region
          'created created
          'vehicles (group-members conn name)))

;; ------------------------------------------------------------- operations
;; Lists the vehicles, optionally only the members of one group.
(define op-vehicle-list
  (operation
   'vehicle-list 'read
   (list (field 'group #f identifier? "string" "Only the members of this group"))
   "List the vehicles, optionally only the members of one group."
   (hasheq 'vehicles "array of vehicle")
   (lambda (input)
     (define conn (store-connection (require-store)))
     (define group (hash-ref input 'group #f))
     (when group
       (unless (group-exists? conn group)
         (fail 'not-found "group ~a" group)))
     (define rows
       (if group
           (query-rows conn
             "SELECT v.vehicle_id, v.vin, v.hardware, v.certificate_subject, v.created, v.last_seen
              FROM vehicle v
              JOIN vehicle_group_member m ON m.vehicle_id = v.vehicle_id
              WHERE m.group_name = $1 ORDER BY v.vehicle_id" group)
           (query-rows conn
             "SELECT vehicle_id, vin, hardware, certificate_subject, created, last_seen
              FROM vehicle ORDER BY vehicle_id")))
     (hasheq 'vehicles (map (lambda (row) (vehicle-summary conn row)) rows)))))

;; Shows one vehicle with its software state and groups.
(define op-vehicle-show
  (operation
   'vehicle-show 'read
   (list (field 'vehicle-id #t identifier? "string" "Id the vehicle sends in hello"))
   "Show one vehicle: its registration, software state and groups."
   (hasheq 'vehicle-id "string" 'vin "string" 'software "array" 'groups "array of string")
   (lambda (input)
     (define conn (store-connection (require-store)))
     (define rows (query-rows conn
                    "SELECT vehicle_id, vin, hardware, certificate_subject, created, last_seen
                     FROM vehicle WHERE vehicle_id = $1" (hash-ref input 'vehicle-id)))
     (when (null? rows)
       (fail 'not-found "vehicle ~a" (hash-ref input 'vehicle-id)))
     (hash-set (vehicle-summary conn (car rows))
               'software (vehicle-software conn (hash-ref input 'vehicle-id))))))

;; Registers a vehicle.
(define op-vehicle-create
  (operation
   'vehicle-create 'operator
   (list (field 'vehicle-id #t identifier? "string" "Id the vehicle sends in hello")
         (field 'vin #t vin? "string" "Vehicle identification number, 17 characters")
         (field 'hardware #t text? "string" "Hardware variant, for example the board name")
         (field 'certificate-subject #f text? "string" "Subject of the device certificate; until one is recorded the vehicle may connect without TLS"))
   "Register a vehicle with its VIN, hardware and certificate subject."
   (hasheq 'vehicle-id "string")
   (lambda (input)
     (define conn (store-connection (require-store)))
     (define id (hash-ref input 'vehicle-id))
     (when (vehicle-exists? conn id)
       (fail 'conflict "vehicle ~a" id))
     (with-transaction
      (lambda (conn)
        (with-handlers ([exn:fail:sql? (lambda (e) (fail 'conflict "vin ~a" (hash-ref input 'vin)))])
          (query-exec conn
            "INSERT INTO vehicle (vehicle_id, vin, hardware, certificate_subject, created)
             VALUES ($1, $2, $3, $4, $5)"
            id (hash-ref input 'vin) (hash-ref input 'hardware)
            (or (hash-ref input 'certificate-subject #f) sql-null) (now-iso)))))
     (hasheq 'vehicle-id id))))

;; Lists the groups.
(define op-group-list
  (operation
   'group-list 'read '()
   "List the vehicle groups."
   (hasheq 'groups "array of group")
   (lambda (input)
     (define conn (store-connection (require-store)))
     (hasheq 'groups
             (for/list ([row (in-list (query-rows conn
                                     "SELECT name, model, hardware, region, created
                                      FROM vehicle_group ORDER BY name"))])
               (group-summary conn row))))))

;; Shows one group with its members.
(define op-group-show
  (operation
   'group-show 'read
   (list (field 'name #t identifier? "string" "Name of the group"))
   "Show one group with the vehicles it selects."
   (hasheq 'name "string" 'vehicles "array of string")
   (lambda (input)
     (define conn (store-connection (require-store)))
     (define rows (query-rows conn
                    "SELECT name, model, hardware, region, created
                     FROM vehicle_group WHERE name = $1" (hash-ref input 'name)))
     (when (null? rows)
       (fail 'not-found "group ~a" (hash-ref input 'name)))
     (group-summary conn (car rows)))))

;; Creates a group with its explicit members.
(define op-group-create
  (operation
   'group-create 'operator
   (list (field 'name #t identifier? "string" "Name of the group")
         (field 'model #t text? "string" "Vehicle model the group describes")
         (field 'hardware #t text? "string" "Hardware the group describes")
         (field 'region #t text? "string" "Region the vehicles of the group operate in")
         (field 'vehicles #t identifier-list? "array of string" "Vehicle ids, every one registered"))
   "Create a group of registered vehicles by model, hardware and region."
   (hasheq 'name "string")
   (lambda (input)
     (define conn (store-connection (require-store)))
     (define name (hash-ref input 'name))
     (define vehicles (hash-ref input 'vehicles))
     (when (group-exists? conn name)
       (fail 'conflict "group ~a" name))
     (define missing (filter (lambda (v) (not (vehicle-exists? conn v))) vehicles))
     (unless (null? missing)
       (fail 'not-found "vehicle ~a" (first missing)))
     (with-transaction
      (lambda (conn)
        (query-exec conn
          "INSERT INTO vehicle_group (name, model, hardware, region, created)
           VALUES ($1, $2, $3, $4, $5)"
          name (hash-ref input 'model) (hash-ref input 'hardware)
          (hash-ref input 'region) (now-iso))
        (for ([v (in-list (remove-duplicates vehicles))]
              [i (in-naturals)])
          (query-exec conn
            "INSERT INTO vehicle_group_member (group_name, vehicle_id) VALUES ($1, $2)"
            name v))))
     (hasheq 'name name))))

;; The operations of the fleet, in the order of the documentation.
(define fleet-operations
  (list op-vehicle-list
        op-vehicle-show
        op-vehicle-create
        op-group-list
        op-group-show
        op-group-create))

;; ---------------------------------------------------------- channel side
;; Makes sure a vehicle is registered. A vehicle seen for the first time
;; gets an incomplete record (no VIN, no hardware) that the operator
;; completes; the certificate subject is what the connection presented.
;; Returns 'created or 'existing.
(define (fleet-ensure-vehicle! vehicle-id #:certificate-subject [subject #f])
  (unless (identifier? vehicle-id)
    (fail 'invalid-argument "vehicle-id ~a" vehicle-id))
  (with-transaction
   (lambda (conn)
     (cond
       [(vehicle-exists? conn vehicle-id) 'existing]
       [else
        (query-exec conn
          "INSERT INTO vehicle (vehicle_id, vin, hardware, certificate_subject, created)
           VALUES ($1, NULL, NULL, $2, $3)"
          vehicle-id (if subject subject sql-null) (now-iso))
        'created]))))

;; Replaces the software state of a vehicle with the entries of a
;; `software-report` or `hello`. Returns the number of entries stored.
(define (fleet-record-software! vehicle-id entries)
  (unless (identifier? vehicle-id)
    (fail 'invalid-argument "vehicle-id ~a" vehicle-id))
  (unless (software-list? entries)
    (fail 'invalid-argument "software entries"))
  (with-transaction
   (lambda (conn)
     (unless (vehicle-exists? conn vehicle-id)
       (fail 'not-found "vehicle ~a" vehicle-id))
     (query-exec conn "DELETE FROM vehicle_software WHERE vehicle_id = $1" vehicle-id)
     (define reported (now-iso))
     (for ([e (in-list entries)])
       (query-exec conn
         "INSERT INTO vehicle_software (vehicle_id, ecu, software_id, version, reported)
          VALUES ($1, $2, $3, $4, $5)"
         vehicle-id (hash-ref e 'ecu) (hash-ref e 'id) (hash-ref e 'version) reported))
     (length entries))))

;; Records that the vehicle was seen now.
(define (fleet-touch! vehicle-id)
  (with-transaction
   (lambda (conn)
     (query-exec conn "UPDATE vehicle SET last_seen = $1 WHERE vehicle_id = $2"
                 (now-iso) vehicle-id))))
