; dispatch/time.rkt
;
; Time stamps. Every record and every message carries a UTC time in ISO
; 8601 with milliseconds (`2026-12-25T08:00:00.123Z`), the same format on
; both sides of the channel.

#lang racket/base

(require racket/contract
         racket/format
         racket/math)

(provide now-iso
         iso-timestamp?
         instant->iso)

;; Pads a number to `width` digits.
(define (pad n width)
  (~a n #:width width #:align 'right #:pad-string "0"))

;; Formats a Unix time in whole milliseconds as ISO 8601.
(define (instant->iso milliseconds)
  (define whole (exact-floor milliseconds))
  (define d (seconds->date (quotient whole 1000) #f))
  (format "~a-~a-~aT~a:~a:~a.~aZ"
          (date-year d)
          (pad (date-month d) 2)
          (pad (date-day d) 2)
          (pad (date-hour d) 2)
          (pad (date-minute d) 2)
          (pad (date-second d) 2)
          (pad (remainder whole 1000) 3)))

;; The current time as ISO 8601.
(define (now-iso)
  (instant->iso (current-inexact-milliseconds)))

;; Whether `v` is an ISO 8601 UTC time stamp as used by the backend.
(define (iso-timestamp? v)
  (and (string? v)
       (regexp-match? #px"^\\d{4}-\\d{2}-\\d{2}T\\d{2}:\\d{2}:\\d{2}(\\.\\d{1,3})?Z$" v)))
