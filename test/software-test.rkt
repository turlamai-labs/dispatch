; test/software-test.rkt
;
; Tests of the software packages: the Ed25519 module against the RFC 8032
; vectors, the registration of a signed package (verification of the
; signature and of the images, the trust anchor, the stored copy), the
; rejections, the lookups the channel uses and the CLI commands.

#lang racket/base

(require db
         json
         racket/file
         racket/format
         racket/list
         racket/path
         racket/port
         racket/string
         racket/system
         (except-in rackunit fail)
         "../dispatch/core.rkt"
         "../dispatch/ed25519.rkt"
         "../dispatch/hash.rkt"
         "../dispatch/software.rkt"
         "../dispatch/store.rkt")

(define tmp (make-temporary-file "dispatch-software-~a"))
(delete-file tmp)
(make-directory tmp)
(define db-path (build-path tmp "software.db"))
(define packages (build-path tmp "packages"))

(define store (open-store db-path))
(current-store store)
(current-packages-dir (path->string packages))

;; Fails with the error code `code`; the message of a failure starts
;; with the code followed by a colon.
(define (check-fails code thunk)
  (define e (with-handlers ([exn:fail? values]) (thunk) #f))
  (check-not-false e)
  (check-true (string-prefix? (exn-message e) (format "~a:" code))
              (format "expected ~a, got ~a" code (exn-message e))))

(define (hex s)
  (apply bytes (for/list ([i (in-range 0 (string-length s) 2)])
                 (string->number (substring s i (+ i 2)) 16))))

;; Builds one package directory: the images and a manifest signed with
;; `seed` (or not signed when seed is #f). `tweak` edits the manifest
;; hash before it is written.
(define (build-package name version seed #:tweak [tweak values] #:corrupt [corrupt values])
  (define dir (build-path tmp name version))
  (make-directory* dir)
  (define soc (make-bytes 1024 65))
  (define mcu (make-bytes 512 66))
  (call-with-output-file (build-path dir "soc.bin") (lambda (p) (write-bytes soc p)))
  (call-with-output-file (build-path dir "mcu.s19") (lambda (p) (write-bytes mcu p)))
  (define manifest
    (tweak
     (hasheq 'contract-version 1
             'software-id name
             'version version
             'compatible-hardware (list "board-a" "board-b")
             'components
             (list (hasheq 'ecu "soc" 'slot "a" 'image "soc.bin" 'size 1024
                           'sha256 (bytes->hex (sha256 soc)))
                   (hasheq 'ecu "mcu" 'address "0x00080000" 'image "mcu.s19" 'size 512
                           'sha256 (bytes->hex (sha256 mcu)))))))
  (define text (jsexpr->string manifest))
  (define signed
    (and seed
         (format "{~a,\"signature\":\"~a\"}"
                 (substring text 1 (sub1 (string-length text)))
                 (bytes->hex (ed25519-sign seed (string->bytes/utf-8 text))))))
  (call-with-output-file (build-path dir "manifest.json")
    (lambda (p) (display (corrupt (if seed signed text)) p)))
  dir)

(eprintf "stage: ed25519")
;; RFC 8032 test vectors 1 and 2.
(check-true (equal? (ed25519-public-key (hex "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60"))
                   (hex "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a")))
(check-true (equal? (ed25519-sign (hex "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60") #"")
                   (hex "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b")))
(check-true (ed25519-verify (hex "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c") (bytes 114)
                            (hex "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00")))
(check-false (ed25519-verify (hex "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c") #"73"
                            (hex "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00")))
(check-equal? (sha256 #"abc")
              (hex "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"))

(eprintf "stage: register")
(define seed (make-bytes 32 7))
(define public-key (bytes->hex (ed25519-public-key seed)))
(define radar-1 (build-package "radar-app" "1.0.0" seed))

;; A software id seen for the first time needs the public key.
(check-fails 'not-ready (lambda () (call 'package-register (hash 'directory (path->string radar-1)) #:role 'admin)))

(define result (call 'package-register
                     (hash 'directory (path->string radar-1) 'public-key public-key)
                     #:role 'admin))
(check-equal? result (hasheq 'software-id "radar-app" 'version "1.0.0"))
(check-true (directory-exists? (build-path packages "radar-app" "1.0.0")))
(check-true (file-exists? (build-path packages "radar-app" "1.0.0" "manifest.json")))

;; The same package again is a conflict.
(check-fails 'conflict (lambda () (call 'package-register
                                       (hash 'directory (path->string radar-1) 'public-key public-key)
                                       #:role 'admin)))

;; The second version is verified with the recorded key; no key is needed.
(define radar-2 (build-package "radar-app" "1.1.0" seed))
(call 'package-register (hash 'directory (path->string radar-2)) #:role 'admin)

;; Another key for the same software id is a conflict.
(define other-seed (make-bytes 32 9))
(define other-key (bytes->hex (ed25519-public-key other-seed)))
(define radar-3 (build-package "radar-app" "1.2.0" other-seed))
(check-fails 'conflict (lambda () (call 'package-register
                                       (hash 'directory (path->string radar-3) 'public-key other-key)
                                       #:role 'admin)))
;; ... and without the key its signature does not verify.
(check-fails 'rejected (lambda () (call 'package-register (hash 'directory (path->string radar-3)) #:role 'admin)))

(eprintf "stage: list and show")
(define listed (hash-ref (call 'package-list (hash)) 'packages))
(check-equal? (map (lambda (p) (hash-ref p 'version)) listed) '("1.0.0" "1.1.0"))
(check-equal? (hash-ref (car listed) 'compatible-hardware) '("board-a" "board-b"))
(define shown (call 'package-show (hash 'software-id "radar-app" 'version "1.0.0")))
(check-equal? (map (lambda (c) (hash-ref c 'ecu)) (hash-ref shown 'components)) '("soc" "mcu"))
(check-equal? (hash-ref (second (hash-ref shown 'components)) 'address) "0x00080000")
(check-false (hash-has-key? (first (hash-ref shown 'components)) 'address))
(check-fails 'not-found (lambda () (call 'package-show (hash 'software-id "radar-app" 'version "9.9.9"))))
;; The lookups of the channel module.
(check-equal? (path->string (package-directory "radar-app" "1.1.0"))
              (path->string (build-path packages "radar-app" "1.1.0")))
(check-equal? (length (package-components "radar-app" "1.1.0")) 2)

(eprintf "stage: rejections")
;; A tampered manifest: the signature does not verify.
(define tampered
  (build-package "tampered" "1.0.0" seed
                 #:corrupt (lambda (t) (string-replace t "1.0.0" "1.0.1"))))
(check-fails 'rejected (lambda () (call 'package-register
                                       (hash 'directory (path->string tampered) 'public-key public-key)
                                       #:role 'admin)))
;; An image that does not match its hash or size.
(define bad-hash (build-package "bad-hash" "1.0.0" seed
                                #:tweak (lambda (m)
                                          (hash-set m 'components
                                                    (list (hash-set (first (hash-ref m 'components)) 'size 4096))))))
(check-fails 'rejected (lambda () (call 'package-register
                                       (hash 'directory (path->string bad-hash) 'public-key public-key)
                                       #:role 'admin)))
(define missing-image (build-package "missing" "1.0.0" seed
                                     #:tweak (lambda (m)
                                               (hash-set m 'components
                                                         (list (hash-set (first (hash-ref m 'components)) 'image "none.bin"))))))
(check-fails 'not-found (lambda () (call 'package-register
                                         (hash 'directory (path->string missing-image) 'public-key public-key)
                                         #:role 'admin)))
;; An unsigned manifest and one that breaks the contract.
(define unsigned (build-package "unsigned" "1.0.0" #f))
(check-fails 'rejected (lambda () (call 'package-register
                                       (hash 'directory (path->string unsigned) 'public-key public-key)
                                       #:role 'admin)))
(define wrong-contract (build-package "old" "1.0.0" seed
                                      #:tweak (lambda (m) (hash-set m 'contract-version 0))))
(check-fails 'invalid-argument (lambda () (call 'package-register
                                                (hash 'directory (path->string wrong-contract) 'public-key public-key)
                                                #:role 'admin)))
(define unknown-member (build-package "extra" "1.0.0" seed
                                      #:tweak (lambda (m) (hash-set m 'note "hello"))))
(check-fails 'invalid-argument (lambda () (call 'package-register
                                                (hash 'directory (path->string unknown-member) 'public-key public-key)
                                                #:role 'admin)))
;; No manifest, no package directory; a rejected package leaves nothing behind.
(check-fails 'not-found (lambda () (call 'package-register
                                       (hash 'directory (path->string tmp) 'public-key public-key)
                                       #:role 'admin)))
(for ([name (in-list '("tampered" "bad-hash" "unsigned" "extra"))])
  (check-false (directory-exists? (build-path packages name))))
;; The input is validated: a malformed key and the read role.
(check-fails 'invalid-argument (lambda () (call 'package-register
                                                (hash 'directory (path->string radar-2) 'public-key "zz")
                                                #:role 'admin)))
(check-fails 'permission-denied (lambda () (call 'package-register (hash 'directory (path->string radar-2)))))
;; Without a packages directory the registration is not ready.
(parameterize ([current-packages-dir #f])
  (check-fails (quote not-ready) (lambda () (package-directory "radar-app" "1.0.0"))))

(store-close store)
(current-store #f)
(current-packages-dir #f)

(eprintf "stage: cli")
(define (root)
  (let loop ([dir (current-directory)])
    (if (file-exists? (build-path dir "dispatch.rkt"))
        dir
        (loop (build-path dir "..")))))
(define (cli . args)
  (define out (make-temporary-file "dispatch-cli-~a" #f tmp))
  (define racket (find-executable-path "racket"))
  (define stdout (open-output-file out #:exists 'truncate))
  (define-values (p _in _out _err)
    (apply subprocess stdout #f stdout racket
           (path->string (build-path (root) "dispatch.rkt")) (map ~a args)))
  (subprocess-wait p)
  (close-output-port stdout)
  (define ok (zero? (subprocess-status p)))
  (define text (file->string out))
  (delete-file out)
  (values ok text))
(define cli-1 (build-package "cli-app" "2.0.0" seed))
(define-values (ok text) (cli "package" "register" "--db" (path->string db-path)
                              "--packages-dir" (path->string packages)
                              "--public-key" public-key (path->string cli-1)))
(check-true ok text)
(define-values (ok2 text2) (cli "package" "show" "--db" (path->string db-path) "cli-app" "2.0.0"))
(check-true ok2 text2)
(check-true (string-contains? text2 "\"components\""))
(define-values (ok3 text3) (cli "package" "register" "--db" (path->string db-path)
                                "--packages-dir" (path->string packages) (path->string cli-1)))
(check-false ok3)
(check-true (string-contains? text3 "conflict"))

(delete-directory/files tmp)
