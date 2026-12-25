; dispatch/software.rkt
;
; The software packages: what `machining` builds, the backend verifies
; and the vehicles download.
;
; A package is a directory with a `manifest.json` (contract section 5)
; and the images it lists. The backend verifies, in this order: the
; manifest against the contract, the Ed25519 signature over the manifest
; text without the `signature` member, and the size and SHA-256 of every
; image. A package that passes is copied under the packages directory as
; <software-id>/<version>/ and recorded with its components.
;
; The signing key of a software id is recorded with its first package;
; later packages of the same software id are verified with that key, so
; an operator who has it can pass a key explicitly, otherwise the
; recorded key is used and a software id seen for the first time needs
; the key.

#lang racket/base

(require db
         json
         racket/contract
         racket/file
         racket/format
         racket/list
         racket/match
         racket/path
         racket/string
         "ed25519.rkt"
         "hash.rkt"
         "store.rkt"
         "table.rkt"
         "time.rkt"
         "version.rkt")

(provide current-packages-dir
         software-operations
         package-directory
         package-components)

;; ------------------------------------------------------------- predicates
;; Identifiers and names: 1 to 64 characters from a conservative set, so
;; that they are safe in file names, URLs and SQL alike.
(define (identifier? v)
  (and (string? v)
       (regexp-match? #px"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$" v)))

;; A non-empty text of at most 256 characters.
(define (text? v)
  (and (string? v)
       (<= 1 (string-length v) 256)
       (not (equal? (string-trim v) ""))))

;; A SHA-256 as 64 hex digits.
(define (sha256-hex? v)
  (and (string? v) (regexp-match? #px"^[0-9a-fA-F]{64}$" v)))

;; An Ed25519 public key as 64 hex digits.
(define (public-key-hex? v)
  (and (string? v) (regexp-match? #px"^[0-9a-fA-F]{64}$" v)))

;; An existing directory.
(define (directory? v)
  (and (string? v) (directory-exists? v)))

;; The directory the packages are stored under, #f when none is set.
(define current-packages-dir (make-parameter #f))

;; Returns the open store or fails with not-ready.
(define (require-store)
  (define s (current-store))
  (unless s
    (fail 'not-ready "no database is open"))
  s)

;; Returns the packages directory or fails with not-ready.
(define (require-packages-dir)
  (define d (current-packages-dir))
  (unless d
    (fail 'not-ready "no packages directory is set"))
  d)

;; Runs `body` inside one transaction of the store.
(define (with-transaction body)
  (define conn (store-connection (require-store)))
  (start-transaction conn)
  (with-handlers ([exn? (lambda (e) (rollback-transaction conn) (raise e))])
    (define result (body conn))
    (commit-transaction conn)
    result))

;; ------------------------------------------------------------- manifest
;; Fails with invalid-argument naming the manifest member.
(define (bad-manifest what . args)
  (apply fail (quote invalid-argument) (string-append "manifest " what) args))

;; Reads one component of the manifest into a normalized entry.
(define (parse-component c)
  (unless (hash? c) (bad-manifest "component must be an object"))
  (define known '(ecu slot address image size sha256))
  (for ([k (in-hash-keys c)] #:unless (memq k known))
    (bad-manifest "component has unknown member ~a" k))
  (define (required k predicate)
    (define v (hash-ref c k #f))
    (unless (and v (predicate v)) (bad-manifest "component ~a is missing or malformed" k))
    v)
  (define ecu (required 'ecu identifier?))
  (define image (required 'image text?))
  (define size (required 'size (lambda (v) (and (exact-integer? v) (exact-positive-integer? v)))))
  (define sha (string-downcase (required (quote sha256) sha256-hex?)))
  (define (optional k predicate)
    (define v (hash-ref c k #f))
    (when v (unless (predicate v) (bad-manifest "component ~a is malformed" k)))
    v)
  (define base (hasheq 'ecu ecu 'image image 'size size 'sha256 sha))
  (define h (let ([h base])
             (let ([slot (optional 'slot text?)])
               (if slot (hash-set h 'slot slot) h))))
  (let ([address (optional 'address text?)])
    (if address (hash-set h 'address address) h)))

;; Parses the manifest text. Returns a hash with software-id, version,
;; compatible-hardware, components and signature (hex text or #f).
(define (parse-manifest raw)
  (define m (with-handlers ([exn:fail? (lambda (e) (bad-manifest "is not JSON"))])
              (string->jsexpr raw)))
  (unless (hash? m) (bad-manifest "is not an object"))
  (define known '(contract-version software-id version compatible-hardware components signature))
  (for ([k (in-hash-keys m)] #:unless (memq k known))
    (bad-manifest "has unknown member ~a" k))
  (unless (equal? (hash-ref m 'contract-version #f) contract-version)
    (bad-manifest "contract-version must be ~a" contract-version))
  (unless (and (hash-ref m 'software-id #f) (identifier? (hash-ref m 'software-id)))
    (bad-manifest "software-id is missing or malformed"))
  (unless (and (hash-ref m 'version #f) (text? (hash-ref m 'version)))
    (bad-manifest "version is missing or malformed"))
  (define hardware (hash-ref m 'compatible-hardware #f))
  (unless (and (list? hardware) (not (null? hardware)) (andmap text? hardware))
    (bad-manifest "compatible-hardware must be a non-empty array of strings"))
  (define components (hash-ref m 'components #f))
  (unless (and (list? components) (not (null? components)) (andmap hash? components))
    (bad-manifest "components must be a non-empty array"))
  (define signature (hash-ref m 'signature #f))
  (when signature
    (unless (and (string? signature) (regexp-match? #px"^[0-9a-fA-F]{128}$" signature))
      (bad-manifest "signature must be 128 hex digits")))
  (hasheq 'software-id (hash-ref m 'software-id)
          'version (hash-ref m 'version)
          'compatible-hardware hardware
          'components (map parse-component components)
          'signature signature))

;; The manifest text that was signed: the raw text without the
;; `signature` member, the same rule as for the commands of the channel.
(define (signed-text raw)
  (define tail #px",\\s*\"signature\"\\s*:\\s*\"[^\"]*\"")
  (define head #px"\"signature\"\\s*:\\s*\"[^\"]*\"\\s*,\\s*")
  (cond
    [(regexp-match? tail raw) (regexp-replace tail raw "")]
    [(regexp-match? head raw) (regexp-replace head raw "")]
    [else (fail 'rejected "manifest has no signature member")]))

;; Verifies the size and the SHA-256 of one image against the manifest.
(define (verify-image! source c)
  (define file (build-path source (hash-ref c 'image)))
  (unless (file-exists? file) (fail 'not-found "image ~a" (hash-ref c 'image)))
  (define size (file-size file))
  (unless (= size (hash-ref c 'size))
    (fail 'rejected "size of ~a" (hash-ref c 'image)))
  (unless (equal? (bytes->hex (sha256 (file->bytes file))) (hash-ref c 'sha256))
    (fail 'rejected "sha256 of ~a" (hash-ref c 'image))))

;; ------------------------------------------------------------- access
;; Whether a package is registered.
(define (package-exists? conn software-id version)
  (not (null? (query-rows conn "SELECT 1 FROM package WHERE software_id = $1 AND version = $2"
                          software-id version))))

;; The public key recorded for a software id, #f when none.
(define (signing-key conn software-id)
  (define rows (query-rows conn "SELECT public_key FROM signing_key WHERE software_id = $1" software-id))
  (if (null? rows) #f (vector-ref (car rows) 0)))

;; The components of a package as a JSON list, in manifest order.
(define (components-of conn software-id version)
  (for/list ([row (in-list (query-rows conn
                          "SELECT ecu, slot, address, image, size, sha256 FROM package_component
                           WHERE software_id = $1 AND version = $2 ORDER BY position"
                          software-id version))])
    (match-define (vector ecu slot address image size sha) row)
    (define (with h k v) (if (and v (not (sql-null? v))) (hash-set h k v) h))
    (with (with (hasheq 'ecu ecu 'image image 'size size 'sha256 sha) 'address address) 'slot slot)))

;; One package as JSON without its components.
(define (package-summary row)
  (match-define (vector software-id version hardware registered) row)
  (hasheq 'software-id software-id
          'version version
          'compatible-hardware (string->jsexpr hardware)
          'registered registered))

;; ------------------------------------------------------------- operations
;; Lists the registered packages.
(define op-package-list
  (operation
   'package-list 'read '()
   "List the registered software packages."
   (hasheq 'packages "array of package")
   (lambda (input)
     (define conn (store-connection (require-store)))
     (hasheq 'packages
             (map package-summary
                  (query-rows conn
                    "SELECT software_id, version, compatible_hardware, registered
                     FROM package ORDER BY software_id, version"))))))

;; Shows one package with its components.
(define op-package-show
  (operation
   'package-show 'read
   (list (field 'software-id #t identifier? "string" "Id of the software")
         (field 'version #t text? "string" "Version of the package"))
   "Show one package with the components its manifest lists."
   (hasheq 'software-id "string" 'version "string" 'compatible-hardware "array of string"
           'registered "string" 'components "array of component")
   (lambda (input)
     (define conn (store-connection (require-store)))
     (define rows (query-rows conn
                     "SELECT software_id, version, compatible_hardware, registered
                      FROM package WHERE software_id = $1 AND version = $2"
                     (hash-ref input 'software-id) (hash-ref input 'version)))
     (when (null? rows)
       (fail 'not-found "package ~a ~a" (hash-ref input 'software-id) (hash-ref input 'version)))
     (hash-set (package-summary (car rows))
               'components (components-of conn (hash-ref input 'software-id) (hash-ref input 'version))))))

;; Verifies a package produced by machining and registers it.
(define op-package-register
  (operation
   'package-register 'operator
   (list (field 'directory #t directory? "string" "Package directory produced by machining: manifest.json and the images")
         (field 'public-key #f public-key-hex? "string" "Ed25519 public key as 64 hex digits; defaults to the key recorded for the software id"))
   "Verify the signature and the images of a package and store it for distribution."
   (hasheq 'software-id "string" 'version "string")
   (lambda (input)
     (define conn (store-connection (require-store)))
     (define source (hash-ref input 'directory))
     (define manifest-path (build-path source "manifest.json"))
     (unless (file-exists? manifest-path)
       (fail 'not-found "manifest.json in ~a" source))
     (define raw (bytes->string/utf-8 (file->bytes manifest-path)))
     (define manifest (parse-manifest raw))
     (define software-id (hash-ref manifest 'software-id))
     (define version (hash-ref manifest 'version))
     (define key (or (hash-ref input 'public-key #f) (signing-key conn software-id)))
     (unless key
       (fail 'not-ready "public key of ~a" software-id))
     (define signature (hash-ref manifest 'signature))
     (unless signature
       (fail 'rejected "manifest of ~a ~a is not signed" software-id version))
     (unless (ed25519-verify (hex->bytes key)
                             (string->bytes/utf-8 (signed-text raw))
                             (hex->bytes signature))
       (fail 'rejected "signature of ~a ~a" software-id version))
     (for ([c (in-list (hash-ref manifest 'components))])
       (verify-image! source c))
     (define recorded (signing-key conn software-id))
     (when (and recorded (not (equal? (string-downcase recorded) (string-downcase key))))
       (fail 'conflict "signing key of ~a" software-id))
     (when (package-exists? conn software-id version)
       (fail 'conflict "package ~a ~a" software-id version))
     (define dest (build-path (require-packages-dir) software-id version))
     (when (directory-exists? dest)
       (fail 'conflict "directory ~a" dest))
     (make-directory* (path-only dest))
     (copy-directory/files source dest)
     (with-handlers ([exn? (lambda (e) (delete-directory/files dest #:must-exist? #f) (raise e))])
       (with-transaction
        (lambda (conn)
          (unless recorded
            (query-exec conn "INSERT INTO signing_key (software_id, public_key) VALUES ($1, $2)"
                         software-id (string-downcase key)))
          (query-exec conn
            "INSERT INTO package (software_id, version, compatible_hardware, registered)
             VALUES ($1, $2, $3, $4)"
            software-id version (jsexpr->string (hash-ref manifest 'compatible-hardware)) (now-iso))
          (for ([c (in-list (hash-ref manifest 'components))]
                [i (in-naturals)])
            (query-exec conn
              "INSERT INTO package_component (software_id, version, position, ecu, slot, address, image, size, sha256)
               VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9)"
              software-id version i (hash-ref c 'ecu) (or (hash-ref c 'slot #f) sql-null) (or (hash-ref c 'address #f) sql-null)
              (hash-ref c 'image) (hash-ref c 'size) (hash-ref c 'sha256))))))
     (hasheq 'software-id software-id 'version version))))

;; The operations of the software packages, in the order of the documentation.
(define software-operations
  (list op-package-list
        op-package-show
        op-package-register))

;; ---------------------------------------------------------- channel side
;; The directory of a registered package, for the download URLs.
(define (package-directory software-id version)
  (define conn (store-connection (require-store)))
  (unless (package-exists? conn software-id version)
    (fail 'not-found "package ~a ~a" software-id version))
  (build-path (require-packages-dir) software-id version))

;; The components of a registered package, for the `download` command.
(define (package-components software-id version)
  (define conn (store-connection (require-store)))
  (unless (package-exists? conn software-id version)
    (fail 'not-found "package ~a ~a" software-id version))
  (components-of conn software-id version))
