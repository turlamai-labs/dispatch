#lang info

(define collection "dispatch")
(define pkg-desc "Backend for the vehicle software: fleet registry, OTA campaigns, remote diagnostics sessions and package distribution.")
(define pkg-authors '(ren.ji))
(define version "0.1.0")
(define license #f)
(define raco-commands
  '(("dispatch" dispatch/main "run the vehicle software backend" #f)))
(define deps '("base" "db-lib" "web-server-lib" "json"))
(define build-stamps-clean? '("dispatch"))
