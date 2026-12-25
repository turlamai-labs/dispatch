#lang info

(define collection "dispatch")
(define pkg-desc "Backend for the vehicle software: fleet registry, OTA campaigns, remote diagnostics sessions and package distribution.")
(define pkg-authors '(ren.ji))
(define version "0.1.0")
(define license 'Apache-2.0)
(define raco-commands
  '(("dispatch" dispatch/main "run the vehicle software backend" #f)))
(define deps '("base" "db-lib" "web-server-lib"))
(define build-stamps-clean? '("dispatch"))
