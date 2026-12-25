; dispatch/version.rkt
;
; Version of the backend. Keep in step with VERSION and the top entry of
; CHANGELOG.md.

#lang racket/base

(provide dispatch-version contract-version)

(define dispatch-version "0.1.0")

;; Version of docs/contract.md that this backend speaks with the vehicle.
(define contract-version 1)
