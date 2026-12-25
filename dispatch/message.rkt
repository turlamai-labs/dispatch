; dispatch/message.rkt
;
; The message format of the channel (contract section 1) and the signed
; text of a message or a manifest.
;
; A message is one JSON object per line:
;
;   {"id":"..","timestamp":"..","type":"hello","payload":{...}}
;
; A command adds `sequence` and `signature`. The signed text is the
; message without the `signature` member, and the backend writes the
; member last, so that the vehicle removes `,"signature":".."` and
; verifies the rest byte for byte. The same rule signs a software package
; manifest.

#lang racket/base

(require json
         racket/contract
         racket/format
         racket/random
         racket/string
         "ed25519.rkt"
         "table.rkt"
         "time.rkt")

(provide message-id
         message-text
         command-text
         parse-message
         signed-text)

;; A fresh message id: 16 random bytes as 32 lower-case hex digits.
(define (message-id)
  (bytes->hex (crypto-random-bytes 16)))

;; Whether `v` is a message id.
(define (id? v)
  (and (string? v)
       (= (string-length v) 32)
       (regexp-match? #px"^[0-9a-f]{32}$" v)))

;; The text of a message without a signature: `payload` is a jsexpr,
;; `sequence` is an exact integer or #f.
(define (message-text type payload #:id [id (message-id)] #:sequence [sequence #f])
  (format "{\"id\":\"~a\",\"timestamp\":\"~a\",\"type\":\"~a\"~a,\"payload\":~a}"
          id (now-iso) type
          (if sequence (format ",\"sequence\":~a" sequence) "")
          (jsexpr->string payload)))

;; The text of a signed command: the message with `sequence` and the
;; signature of the backend over the text without the `signature` member.
(define (command-text type payload sequence seed)
  (define raw (message-text type payload #:sequence sequence))
  (define signature (bytes->hex (ed25519-sign seed (string->bytes/utf-8 raw))))
  (string-append (substring raw 0 (sub1 (string-length raw)))
                 ",\"signature\":\"" signature "\"}"))

;; Parses one line of the channel. Returns a hash with `id`, `timestamp`,
;; `type` and `payload` (a jsexpr), or #f when the line is not such a
;; message.
(define (parse-message line)
  (with-handlers ([exn:fail:read? (lambda (e) #f)]
                  [exn:fail:contract? (lambda (e) #f)])
    (define v (string->jsexpr line))
    (and (hash? v)
         (id? (hash-ref v 'id #f))
         (string? (hash-ref v 'timestamp #f))
         (string? (hash-ref v 'type #f))
         (hash-has-key? v 'payload)
         v)))

;; The text that was signed: `raw` without the top-level `signature`
;; member. The signature is always the last member of a command, so the
;; member is found at the end of the text (the comma in front of it is
;; dropped) or, when the message has no other member, at the start (the
;; comma behind it is dropped). A `signature` member inside the payload
;; is not touched.
(define (signed-text raw)
  (define tail #px",\\s*\"signature\"\\s*:\\s*\"[^\"]*\"\\s*\\}\\s*$")
  (define head #px"^\\{\\s*\"signature\"\\s*:\\s*\"[^\"]*\"\\s*,\\s*")
  (cond
    [(regexp-match? tail raw) (regexp-replace tail raw "}")]
    [(regexp-match? head raw) (regexp-replace head raw "{")]
    [else (fail 'rejected "no signature member")]))
