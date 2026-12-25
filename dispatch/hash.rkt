; dispatch/hash.rkt
;
; SHA-256 and SHA-512 (FIPS 180-4) through libcrypto, the library the
; Racket `openssl` collection already loads for TLS. The backend hashes
; every image of a package with SHA-256 and signs or verifies with
; SHA-512 as the hash of Ed25519.

#lang racket/base

(require ffi/unsafe
         openssl/libcrypto)

(provide sha256
         sha512)

;; SHA256(const unsigned char *data, size_t len, unsigned char *out)
(define SHA256
  (get-ffi-obj 'SHA256 libcrypto
               (_fun _bytes _long _bytes -> _pointer)
               (lambda ()
                 (error 'hash "libcrypto has no SHA256"))))

;; SHA512(const unsigned char *data, size_t len, unsigned char *out)
(define SHA512
  (get-ffi-obj 'SHA512 libcrypto
               (_fun _bytes _long _bytes -> _pointer)
               (lambda ()
                 (error 'hash "libcrypto has no SHA512"))))

;; Returns the SHA-256 of `data` as 32 bytes.
(define (sha256 data)
  (unless (bytes? data) (raise-argument-error 'sha256 "bytes?" data))
  (define out (make-bytes 32))
  (SHA256 data (bytes-length data) out)
  out)

;; Returns the SHA-512 of `data` as 64 bytes.
(define (sha512 data)
  (unless (bytes? data) (raise-argument-error 'sha512 "bytes?" data))
  (define out (make-bytes 64))
  (SHA512 data (bytes-length data) out)
  out)
