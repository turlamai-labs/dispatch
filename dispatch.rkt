#!/usr/bin/env racket
#lang racket/base

; Runnable entry point of the backend.

(require "dispatch/main.rkt")

(exit (apply main (vector->list (current-command-line-arguments))))
