; dispatch/ed25519.rkt
;
; Ed25519 (RFC 8032) verification, and signing for tests and tooling.
;
; `machining` signs a software package manifest with its Ed25519 private
; key; the backend verifies the signature with the matching public key.
; The arithmetic is plain bignum arithmetic modulo the curve prime, which
; is short to read and portable. Signing here is not constant time: it
; is meant for tests and for building packages on a developer machine,
; production keys stay in `machining`.

#lang racket/base

(require (rename-in racket/format [~r fmt])
         "hash.rkt")

(provide ed25519-verify
         ed25519-sign
         ed25519-public-key
         hex->bytes
         bytes->hex)

;; The field prime (2^255 - 19) and the group order.
(define q (sub1 (expt 2 255)))
(define q-19 (- q 18))
(define l (+ (expt 2 252) 27742317777372353535851937790883648493))

;; Reduction modulo the prime.
(define (mod x) (modulo x q-19))

;; Modular exponentiation by square and multiply.
(define (expmod b e m)
  (let loop ([b (modulo b m)] [e e] [r 1])
    (if (zero? e)
        r
        (loop (modulo (* b b) m) (quotient e 2) (if (odd? e) (modulo (* r b) m) r)))))

;; The inverse modulo the prime by the extended Euclidean algorithm.
(define (inv x)
  (let loop ([a (modulo x q-19)] [b q-19] [s0 1] [s1 0])
    (if (zero? b)
        (modulo s0 q-19)
        (loop b (modulo a b) s1 (- s0 (* (quotient a b) s1))))))

;; The curve constant d = -121665/121666.
(define d (mod (* (- 121665) (inv 121666))))

;; The base point: y = 4/5, x recovered with the even root.
(define by (mod (* 4 (inv 5))))
(define bx
  (let* ([x² (mod (* (- (* by by) 1) (inv (+ 1 (* d by by)))))]
         [x (expmod x² (/ (+ q-19 3) 8) q-19)])
    (let ([x (if (equal? (mod (* x x)) x²)
                x
                (mod (* x (expmod 2 (/ (- q-19 1) 4) q-19))))])
      (if (odd? x) (mod (- x)) x))))

;; A point in extended coordinates.
(struct point (x y z t) #:transparent)

(define neutral (point 0 1 1 0))
(define base (point bx by 1 (mod (* bx by))))

;; Addition in extended coordinates (a = -1).
(define (point-add a b)
  (define A (mod (* (- (point-y a) (point-x a)) (- (point-y b) (point-x b)))))
  (define B (mod (* (+ (point-y a) (point-x a)) (+ (point-y b) (point-x b)))))
  (define C (mod (* 2 (point-t a) d (point-t b))))
  (define D (mod (* 2 (point-z a) (point-z b))))
  (define E (- B A))
  (define F (- D C))
  (define G (+ D C))
  (define H (+ B A))
  (point (mod (* E F)) (mod (* G H)) (mod (* F G)) (mod (* E H))))

;; Scalar multiplication by double-and-add.
(define (point-mul k a)
  (let loop ([k k] [r neutral] [acc a])
    (if (zero? k)
        r
        (loop (quotient k 2)
              (if (odd? k) (point-add r acc) r)
              (point-add acc acc)))))

;; Encodes a point as 32 bytes: little-endian y, top bit the sign of x.
(define (point-encode a)
  (define zinv (inv (point-z a)))
  (define x (mod (* (point-x a) zinv)))
  (define y (mod (* (point-y a) zinv)))
  (int->bytes (+ y (* (modulo x 2) (expt 2 255))) 32))

;; Writes an integer as `n` little-endian bytes.
(define (int->bytes v n)
  (list->bytes (build-list n (lambda (i) (modulo (quotient v (expt 256 i)) 256)))))

;; Reads a little-endian integer from bytes.
(define (bytes->int b)
  (for/sum ([x (in-bytes b)] [i (in-naturals)]) (* x (expt 256 i))))

;; Recovers x from y, #f when y is not on the curve.
(define (recover-x y sign)
  (define y² (mod (* y y)))
  (define u (mod (- y² 1)))
  (define v (mod (+ 1 (* d y²))))
  (define x0 (expmod (mod (* u (inv v))) (/ (+ q-19 3) 8) q-19))
  (define x
    (cond
      [(equal? (mod (* v x0 x0)) u) x0]
      [(equal? (mod (* v x0 x0)) (mod (- u)))
       (mod (* x0 (expmod 2 (/ (- q-19 1) 4) q-19)))]
      [else #f]))
  (and x
       (let ([x (if (equal? (modulo x 2) sign) x (mod (- x)))])
         (point x y 1 (mod (* x y))))))

;; Decodes a point, #f when the bytes are not a point of the curve.
(define (point-decode b)
  (and (bytes? b)
       (= (bytes-length b) 32)
       (let ([n (bytes->int b)])
         (and (< (modulo n (expt 2 255)) q-19)
              (recover-x (modulo n (expt 2 255)) (quotient n (expt 2 255)))))))

;; Reduces a hash to a scalar.
(define (hash->scalar h) (modulo (bytes->int h) l))

;; The challenge of a signature.
(define (challenge r a m)
  (hash->scalar (sha512 (bytes-append r a m))))

;; Whether `signature` (64 bytes) is a valid Ed25519 signature of `message`
;; by the public key `public-key` (32 bytes).
(define (ed25519-verify public-key message signature)
  (define a (point-decode public-key))
  (and a
       (bytes? signature)
       (= (bytes-length signature) 64)
       (let* ([r-bytes (subbytes signature 0 32)]
              [r (point-decode r-bytes)]
              [s (bytes->int (subbytes signature 32 64))])
         (and r
              (< s l)
              (equal? (point-encode (point-mul s base))
                      (point-encode (point-add r (point-mul (challenge r-bytes public-key message) a))))))))

;; The secret scalar and the prefix derived from a 32-byte seed.
(define (seed-parts seed)
  (define h (sha512 seed))
  (define a (bytes->int (subbytes h 0 32)))
  (define clamped (bitwise-ior (bitwise-and a (- (expt 2 254) 8)) (expt 2 254)))
  (values (modulo clamped l) (subbytes h 32 64)))

;; The public key of a 32-byte seed.
(define (ed25519-public-key seed)
  (define-values (s _) (seed-parts seed))
  (point-encode (point-mul s base)))

;; Signs `message` with the 32-byte seed (deterministic, RFC 8032 5.1.6).
(define (ed25519-sign seed message)
  (define-values (s prefix) (seed-parts seed))
  (define public-key (point-encode (point-mul s base)))
  (define r (hash->scalar (sha512 (bytes-append prefix message))))
  (define r-bytes (point-encode (point-mul r base)))
  (define k (challenge r-bytes public-key message))
  (bytes-append r-bytes (int->bytes (modulo (+ r (* k s)) l) 32)))

;; Reads an even number of hex digits, lower or upper case.
(define (hex->bytes s)
  (unless (and (string? s) (even? (string-length s)) (regexp-match? #px"^(?:[0-9a-fA-F]{2})*$" s))
    (raise-argument-error 'hex->bytes "even number of hex digits" s))
  (list->bytes (for/list ([i (in-range 0 (string-length s) 2)])
                (string->number (substring s i (+ i 2)) 16))))

;; Writes bytes as lower-case hex digits.
(define (bytes->hex b)
  (apply string-append (for/list ([x (in-bytes b)]) (fmt x #:base 16 #:min-width 2 #:pad-string "0"))))
