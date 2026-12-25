; dispatch/console.rkt
;
; Web console: server-rendered HTML pages over the operation table. Every
; page is a thin adapter like the REST API: it reads the inputs from the
; path and the form, runs one operation with the role of the visitor's
; token and renders the result. No use case logic lives here and nothing
; is built on the client: the pages are plain HTML with forms, so the
; console needs no front-end build chain.
;
; Sign-in: the visitor pastes an API token created with the CLI or the
; tokens page; the token is kept in an HttpOnly cookie scoped to /console
; and never written into a page. Every form carries a CSRF field derived
; from the token (SHA-256, 32 hex characters): another site cannot read
; the cookie nor the page, so it cannot forge the field.
;
; Pages:
;   /console                      overview: counts and links
;   /console/login                sign-in form; POST signs in
;   /console/logout               POST signs out
;   /console/vehicles             vehicle list; /console/vehicles/new (form, POST)
;   /console/vehicles/<id>        vehicle, software, commands, events
;   /console/groups               group list; /console/groups/new (form, POST)
;   /console/packages             package list; /console/packages/register (form, POST)
;   /console/packages/<id>/<ver>  package and its components
;   /console/campaigns            campaign list; /console/campaigns/new (form, POST)
;   /console/campaigns/<id>       campaign, batches, assignments; the actions
;   /console/campaigns/<id>/vehicles/<vehicle-id> the per-vehicle timeline of the campaign
;   /console/diagnostics          session list; /console/diagnostics/new (form, POST)
;   /console/sessions/<id>        session, requests, a request form, close
;   /console/tokens               token list; create and revoke (admin)

#lang racket/base

(require json
         net/url
         racket/format
         racket/list
         racket/match
         racket/string
         web-server/http
         web-server/http/bindings
         web-server/http/request-structs
         xml
         "hash.rkt"
         (rename-in "table.rkt" [call run-operation])
         "token.rkt"
         "version.rkt")

(provide console-route)

;; The query string of the current page; pages read the notice from it.
(define current-query (make-parameter (hash)))

;; The token of the signed-in visitor, for the CSRF field of the sign-out
;; form in the header of every page; #f on the sign-in page.
(define current-page-token (make-parameter #f))

;; The operations the console runs; serve binds them (same parameter as
;; the REST adapter, defined in table.rkt).


;; ------------------------------------------------------------ form decoding
;; The fields of an application/x-www-form-urlencoded body as a hash from
;; symbol to string. The server parses the body into bindings; repeated
;; fields keep the last value. Anything that is not a plain field is
;; ignored: the console has no file uploads.
(define (form-of req)
  (for/hash ([b (in-list (with-handlers ([exn:fail? (lambda (e) '())])
                          (request-bindings/raw req)))])
    (match b
      [(binding:form id value)
       (values (string->symbol (bytes->string/utf-8 id)) (bytes->string/utf-8 value))]
      [_ (values 'ignored "")])))

;; The value of a form field, "" when absent.
(define (form-field form name [default ""])
  (or (hash-ref form (string->symbol name) #f) default))

;; The value of an optional field, #f when left empty. An optional input
;; is left out of the operation's input altogether: the validator treats
;; #f as a value of the wrong type, not as absent.
(define (optional-field form name)
  (define value (string-trim (form-field form name)))
  (and (not (string=? value "")) value))

(define (with-optional input name value)
  (if value (hash-set input name value) input))

;; The lines of a text area that are not blank.
(define (form-lines text)
  (map string-trim (filter (lambda (s) (not (string=? (string-trim s) ""))) (string-split text "\n"))))

;; The query string of a request as a hash from symbol to string.
(define (query-of req)
  (for/hash ([pair (in-list (url-query (request-uri req)))])
    (match pair
      [(cons k v) (values (string->symbol k) (or v ""))])))

;; -------------------------------------------------------------- the session

;; The cookie that keeps the token: HttpOnly so scripts cannot read it,
;; Strict so another site's request does not carry it, scoped to the console.
(define cookie-name "dpt_console")

;; The token of the request's cookie, #f when the cookie is absent or the
;; token is unknown or revoked.
(define (session-token req)
  (define h (headers-assq* #"Cookie" (request-headers/raw req)))
  (define token
    (and h (match (regexp-match (regexp (format "~a=([^;]*)" cookie-name))
                                (bytes->string/latin-1 (header-value h)))
            [(list _ value) value]
            [_ #f])))
  (and token (token-role token) token))

;; The role of the visitor, 'read by default for the sign-in page.
(define (session-role req)
  (define token (session-token req))
  (or (and token (token-role token)) 'read))

;; The CSRF field of a visitor: a digest of the token, so the page shows
;; nothing that would let anyone sign in.
(define (csrf-of token)
  (define hex "0123456789abcdef")
  (define (h b) (string (string-ref hex (quotient b 16)) (string-ref hex (remainder b 16))))
  (string-join (for/list ([b (in-bytes (sha256 (string->bytes/utf-8 token)))]) (h b)) ""))

;; The cookie header that sets, or (with an empty token) clears, the session.
(define (session-cookie token)
  (make-header #"Set-Cookie"
               (string->bytes/latin-1
                (if (string=? token "")
                    (format "~a=; Max-Age=0; HttpOnly; SameSite=Strict; Path=/console" cookie-name)
                    (format "~a=~a; HttpOnly; SameSite=Strict; Path=/console" cookie-name token)))))

;; Whether the POST of the request carries the visitor's CSRF field.
(define (csrf-ok? req form)
  (define token (session-token req))
  (and token (string=? (form-field form "csrf") (csrf-of token))))

;; -------------------------------------------------------------- rendering

;; The text of one key of a record, nothing when the key is absent.
(define (at h k)
  (show (hash-ref h k #f)))

;; A text for the page: any JSON value in a readable form.
(define (show v)
  (cond
    [(not v) ""]
    [(string? v) v]
    [(number? v) (~a v)]
    [(boolean? v) (if v "yes" "no")]
    [(null? v) ""]
    [(list? v) (string-join (map show v) ", ")]
    [(hash? v) (jsexpr->string v)]
    [else (~a v)]))

;; The elements of a JSON array, nothing for a missing key.
(define (items h k)
  (define v (and (hash? h) (hash-ref h k #f)))
  (if (list? v) v '()))

;; A page with the navigation of the console.
(define (page title role [body '()] [nav 'console])
  (define here (symbol->string nav))
  `(html
    (head (meta ([charset "utf-8"]))
          (meta ([name "viewport"] [content "width=device-width"]))
          (title ,(string-append title " · Dispatch"))
          (style "body{font-family:system-ui,sans-serif;margin:0;color:#1a1a1a}"
                 "header{background:#1f2a44;color:#fff;padding:10px 20px}"
                 "header a{color:#fff;margin-right:14px;text-decoration:none}"
                 "header .here{border-bottom:2px solid #9cf}"
                 "header .role{float:right;color:#9cf}"
                 "main{padding:20px;max-width:1100px}"
                 "table{border-collapse:collapse;width:100%;margin:10px 0}"
                 "td,th{border:1px solid #d5d9e0;padding:5px 8px;text-align:left;vertical-align:top}"
                 "th{background:#eef1f5}"
                 "code,pre{font-family:ui-monospace,monospace;font-size:90%;background:#f4f6f8}"
                 "pre{padding:8px;overflow:auto}"
                 "form.inline{display:inline}"
                 "button,.btn{background:#2d6cdf;color:#fff;border:0;padding:6px 12px;border-radius:4px;cursor:pointer;text-decoration:none;font-size:95%}"
                 "button.danger{background:#c0392b}"
                 "label{display:block;margin:8px 0 2px}"
                 "input,select,textarea{padding:5px;border:1px solid #b8bec8;border-radius:3px;width:100%;box-sizing:border-box}"
                 ".error{background:#fdecea;color:#b3261e;padding:10px;border-radius:4px;margin:10px 0}"
                 ".ok{background:#e8f5e9;color:#1d6b2a;padding:10px;border-radius:4px;margin:10px 0}"
                 ".cards{display:flex;gap:14px;flex-wrap:wrap;margin:10px 0}"
                 ".card{background:#f4f6f8;padding:12px 18px;border-radius:6px;min-width:150px}"
                 ".card b{display:block;font-size:150%}"))
    (body
     (header
      ,@(for/list ([item (in-list '(("console" "Overview") ("vehicles" "Vehicles") ("groups" "Groups")
                                    ("packages" "Packages") ("campaigns" "Campaigns")
                                    ("diagnostics" "Diagnostics") ("tokens" "Tokens")))]
                   #:unless (and (eq? (car (cdr item)) "Tokens") (not (eq? role 'admin))))
          (let ([target (string-append "/console" (if (string=? (car item) "console") "" (string-append "/" (car item))))])
            `(a ,(append (list `[href ,target]) (if (string=? (car item) here) (list '[class "here"]) '()))
                ,(cadr item))))
      (span ([class "role"])
            ,(string-append "role: " (symbol->string role))
            ,@(if (current-page-token)
                  `((form ([class "inline"] [method "post"] [action "/console/logout"])
                           ,@(csrf-field (current-page-token))
                           (button ([class "danger"] [type "submit"]) "Sign out")))
                  '())))
     (main (h1 ,title) ,@body)
     (footer (p "Dispatch " ,dispatch-version " · contract " ,(~a contract-version))))))

(define (html-response xexpr [code 200])
  (response/output
   #:code code
   #:headers (list (header #"Content-Type" #"text/html; charset=utf-8"))
   (lambda (out)
     (display "<!DOCTYPE html>" out)
     (display (xexpr->string xexpr) out))))

(define (redirect location [cookie #f])
  (response/output
   #:code 303
   #:headers (cons (header #"Location" (string->bytes/latin-1 location))
                   (if cookie (list cookie) '()))
   void))

;; The message of the query string of a page after a redirect.
(define (notice query)
  (define ok (hash-ref query 'ok #f))
  (define err (hash-ref query 'error #f))
  (cond
    [ok `((div ([class "ok"]) ,ok))]
    [err `((div ([class "error"]) ,err))]
    [else '()]))

;; The hidden CSRF field of every form.
(define (csrf-field token) `((input ([type "hidden"] [name "csrf"] [value ,(csrf-of token)]))))

(define (table columns rows)
  `(table (thead (tr ,@(map (lambda (c) `(th ,c)) columns)))
          (tbody ,@(map (lambda (r) `(tr ,@(map (lambda (v) `(td ,v)) r))) rows))))

(define (field label name [value ""] [type "text"])
  `((label ([for ,name]) ,label)
    (input ([name ,name] [id ,name] [type ,type] [value ,value] [required "required"]))))

(define (select-field label name options [selected ""])
  `((label ([for ,name]) ,label)
    (select ([name ,name] [id ,name])
            ,@(for/list ([o (in-list options)])
                `(option ,(if (string=? (car o) selected) '([selected "selected"]) '()) ,(cadr o))))))

(define (textarea-field label name [value ""])
  `((label ([for ,name]) ,label) (textarea ([name ,name] [id ,name] [rows "4"]) ,value)))

;; A form posting to `action`; `body` holds the fields and the submit.
(define (post-form action token body [button "Save"])
  `(form ([method "post"] [action ,action]) ,@(csrf-field token) ,@body
          (p (button ([type "submit"]) ,button))))

;; ------------------------------------------------------------- the pages

;; The sign-in page, with the error of the last attempt.
(define (login-page [error #f])
  (page "Sign in" 'read
        (append (if error `((div ([class "error"]) ,error)) '())
                `((p "Paste an API token created with the CLI or the tokens page. The token is kept in an "
                     "HttpOnly cookie of this browser for the console only.")
                  ,(post-form "/console/login" "" (field "Token" "token") "Sign in")))
        'login))

;; POST /console/login: the token must be known.
(define (do-login req form)
  (define token (string-trim (form-field form "token")))
  (if (token-role token)
      (redirect "/console" (session-cookie token))
      (html-response (login-page "Unknown or revoked token.") 401)))

;; The overview: what the visitor's role may read.
(define (overview token role)
  (define ops (current-rest-operations))
  (define (count name key)
    (with-handlers ([dispatch-error? (lambda (e) "—")]) (length (items (run-operation ops name (hasheq) #:role role) key))))
  (page "Overview" role
        (append (notice (current-query))
                `((div ([class "cards"])
                        (div ([class "card"]) (b ,(~a (count 'vehicle-list 'vehicles))) "Vehicles")
                        (div ([class "card"]) (b ,(~a (count 'group-list 'groups))) "Groups")
                        (div ([class "card"]) (b ,(~a (count 'package-list 'packages))) "Packages")
                        (div ([class "card"]) (b ,(~a (count 'campaign-list 'campaigns))) "Campaigns")
                        (div ([class "card"]) (b ,(~a (count 'diag-session-list 'sessions))) "Diagnostic sessions")
                        (div ([class "card"]) (b ,(~a (count 'session-list 'sessions))) "Vehicles online"))
                  (p "Everything the console does goes through the operation table; the REST API and the CLI "
                     "run the same operations.")))))

;; The vehicle list.
(define (vehicles-page token role)
  (define vehicles (items (run-operation (current-rest-operations) 'vehicle-list (hasheq) #:role role) 'vehicles))
  (page "Vehicles" role
        (append (notice (current-query))
                (if (eq? role 'read) '() `((p (a ([class "btn"] [href "/console/vehicles/new"]) "Register a vehicle"))))
                (list (table '("Vehicle" "VIN" "Hardware" "Groups" "Last seen")
                             (for/list ([v (in-list vehicles)])
                               (list `(a ([href ,(string-append "/console/vehicles/" (at v 'vehicle-id))])
                                          ,(at v 'vehicle-id))
                                     (at v 'vin)
                                     (at v 'hardware)
                                     (at v 'groups)
                                     (at v 'last-seen))))))))

;; The registration form, with the error of the last attempt.
(define (vehicle-form token role [error #f] [form (hash)])
  (page "Register a vehicle" role
        (append (if error `((div ([class "error"]) ,error)) '())
                (list (post-form "/console/vehicles/new" token
                                 (append (field "Vehicle id" "vehicle-id" (form-field form "vehicle-id"))
                                         (field "VIN" "vin" (form-field form "vin"))
                                         (field "Hardware" "hardware" (form-field form "hardware"))
                                         (field "Certificate subject" "certificate-subject"
                                                (form-field form "certificate-subject")))
                                 "Register")))
        'vehicles))

;; One vehicle: software, commands and the latest events.
(define (vehicle-page token role id)
  (define ops (current-rest-operations))
  (define vehicle (run-operation ops 'vehicle-show (hasheq 'vehicle-id id) #:role role))
  (define commands (items (run-operation ops 'command-list (hasheq 'vehicle-id id) #:role role) 'commands))
  (define events (items (run-operation ops 'event-list (hasheq 'vehicle-id id 'limit 20) #:role role) 'events))
  (page (string-append "Vehicle " id) role
        (append (notice (current-query))
                `((h2 "Vehicle")
                  ,(table '("Field" "Value")
                          (list (list "Vehicle id" (at vehicle 'vehicle-id))
                                (list "VIN" (at vehicle 'vin))
                                (list "Hardware" (at vehicle 'hardware))
                                (list "Certificate subject" (at vehicle 'certificate-subject))
                                (list "Groups" (at vehicle 'groups))
                                (list "Created" (at vehicle 'created))
                                (list "Last seen" (at vehicle 'last-seen))))
                  (h2 "Software reported")
                  ,(table '("ECU" "Software" "Version" "Reported")
                          (for/list ([s (in-list (items vehicle 'software))])
                            (list (at s 'ecu) (at s 'id)
                                  (at s 'version) (at s 'reported))))
                  (h2 "Commands")
                  ,(table '("Command" "Type" "State" "Created" "Sent")
                          (for/list ([c (in-list commands)])
                            (list (at c 'command-id) (at c 'type)
                                  (at c 'state) (at c 'created) (at c 'sent))))
                  (h2 "Latest events")
                  ,(table '("Received" "Type" "Payload")
                          (for/list ([e (in-list events)])
                            (list (at e 'received) (at e 'type)
                                  `(pre ,(jsexpr->string (hash-ref e 'payload))))))))))

;; The group list.
(define (groups-page token role)
  (define groups (items (run-operation (current-rest-operations) 'group-list (hasheq) #:role role) 'groups))
  (page "Groups" role
        (append (notice (current-query))
                (if (eq? role 'read) '() `((p (a ([class "btn"] [href "/console/groups/new"]) "Create a group"))))
                (list (table '("Name" "Model" "Hardware" "Region" "Vehicles")
                             (for/list ([g (in-list groups)])
                               (list (at g 'name) (at g 'model)
                                     (at g 'hardware) (at g 'region)
                                     (at g 'vehicles))))))))

;; The group form.
(define (group-form token role [error #f] [form (hash)])
  (page "Create a group" role
        (append (if error `((div ([class "error"]) ,error)) '())
                (list (post-form "/console/groups/new" token
                                 (append (field "Name" "name" (form-field form "name"))
                                         (field "Model" "model" (form-field form "model"))
                                         (field "Hardware" "hardware" (form-field form "hardware"))
                                         (field "Region" "region" (form-field form "region"))
                                         (textarea-field "Vehicles (one vehicle id per line)" "vehicles"
                                                         (form-field form "vehicles")))
                                 "Create")))
        'groups))

;; The package list.
(define (packages-page token role)
  (define packages (items (run-operation (current-rest-operations) 'package-list (hasheq) #:role role) 'packages))
  (page "Packages" role
        (append (notice (current-query))
                (if (eq? role 'read) '() `((p (a ([class "btn"] [href "/console/packages/register"]) "Register a package"))))
                (list (table '("Software" "Version" "Compatible hardware" "Registered")
                             (for/list ([p (in-list packages)])
                               (list `(a ([href ,(string-append "/console/packages/" (at p 'software-id)
                                                                "/" (at p (quote version)))])
                                          ,(at p 'software-id))
                                     (at p 'version)
                                     (at p 'compatible-hardware)
                                     (at p 'registered))))))))

;; The package registration form.
(define (package-form token role [error #f] [form (hash)])
  (page "Register a package" role
        (append (if error `((div ([class "error"]) ,error)) '())
                (append (list (list '(p "The directory is a path on the server that holds the manifest and images of a "
                                       "package produced by machining.")))
                        (list (post-form "/console/packages/register" token
                                         (append (field "Directory" "directory" (form-field form "directory"))
                                                 (field "Public key (optional, 64 hex characters)" "public-key"
                                                        (form-field form "public-key")))
                                         "Register"))))
        'packages))

;; One package and its components.
(define (package-page token role id version)
  (define package (run-operation (current-rest-operations) 'package-show
                                 (hasheq 'software-id id 'version version) #:role role))
  (page (string-append "Package " id " " version) role
        (append (notice (current-query))
                (list (table '("Field" "Value")
                             (list (list "Software" (at package 'software-id))
                                   (list "Version" (at package 'version))
                                   (list "Compatible hardware" (at package 'compatible-hardware))
                                   (list "Registered" (at package 'registered))))
                      '(h2 "Components")
                      (table '("ECU" "Slot" "Address" "Image" "Size" "SHA-256")
                             (for/list ([c (in-list (items package 'components))])
                               (list (at c 'ecu) (at c 'slot)
                                     (at c 'address) (at c 'image)
                                     (at c 'size) `(code ,(show (hash-ref c 'sha256))))))))))

;; The campaign list.
(define (campaigns-page token role)
  (define campaigns (items (run-operation (current-rest-operations) 'campaign-list (hasheq) #:role role) 'campaigns))
  (page "Campaigns" role
        (append (notice (current-query))
                (if (eq? role 'read) '() `((p (a ([class "btn"] [href "/console/campaigns/new"]) "New campaign"))))
                (list (table '("Campaign" "Name" "Software" "State" "Created" "Started" "Finished")
                             (for/list ([c (in-list campaigns)])
                               (list `(a ([href ,(string-append "/console/campaigns/" (at c 'campaign-id))])
                                          ,(at c 'campaign-id))
                                     (at c 'name) (at c 'software-id)
                                     (at c 'state) (at c 'created)
                                     (at c 'started) (at c 'finished))))))))

;; The campaign form. The batches are lines of "name ratio"; no line means
;; one batch for everybody.
(define (campaign-form token role [error #f] [form (hash)])
  (page "New campaign" role
        (append (if error `((div ([class "error"]) ,error)) '())
                (list (post-form "/console/campaigns/new" token
                                 (append (field "Name" "name" (form-field form "name"))
                                         (field "Software id" "software-id" (form-field form "software-id"))
                                         (field "Version" "version" (form-field form "version"))
                                         (textarea-field "Batches (one \"name ratio\" per line, ratios rising to 100; empty: one batch)"
                                                         "batches" (form-field form "batches")))
                                 "Create")))
        'campaigns))

;; The state of a campaign decides which actions are offered.
(define (campaign-actions campaign-id state token)
  (define (action label name [danger #f])
    `(form ([class "inline"] [method "post"] [action ,(string-append "/console/campaigns/" campaign-id "/" name)])
           ,@(csrf-field token)
           (button ([class ,(if danger "danger" "")] [type "submit"]) ,label)))
  (match state
    ["created" (list (action "Start" "start"))]
    ["releasing" (list (action "Release the next batch" "advance")
                       (action "Pause" "pause") (action "Cancel" "cancel" #t)
                       (action "Roll back" "rollback" #t))]
    ["paused" (list (action "Resume" "resume") (action "Cancel" "cancel" #t))]
    [_ '()]))

;; One campaign: its batches, the counts and every assignment with a link
;; to the per-vehicle timeline.
(define (campaign-page token role id)
  (define campaign (run-operation (current-rest-operations) 'campaign-show (hasheq 'campaign-id id) #:role role))
  (define c (hash-ref campaign 'campaign))
  (define state (at c 'state))
  (page (string-append "Campaign " id) role
        (append (notice (current-query))
                `((h2 "Campaign")
                  ,(table '("Field" "Value")
                          (list (list "Name" (at c 'name))
                                (list "Software" (string-append (at c 'software-id) " "
                                                                 (at c 'version)))
                                (list "State" state) (list "Detail" (at c 'detail))
                                (list "Created" (at c 'created))
                                (list "Started" (at c 'started))
                                (list "Finished" (at c 'finished))))
                  (h2 "Batches")
                  ,(table '("#" "Batch" "Ratio" "State" "Released")
                          (for/list ([b (in-list (items campaign 'batches))])
                            (list (at b 'position) (at b 'name)
                                  (string-append (at b 'ratio) "%")
                                  (at b 'state) (at b 'released))))
                  (h2 "Vehicles by state")
                  ,(table '("State" "Vehicles")
                          (for/list ([(k v) (in-hash (hash-ref campaign 'counts))])
                            (list (symbol->string k) (show v))))
                  (h2 "Assignments")
                  ,(table '("Vehicle" "Batch" "State" "Previous" "Progress" "Result" "Updated" "")
                          (for/list ([a (in-list (items campaign 'assignments))])
                            (define received (hash-ref a 'received-bytes #f))
                            (define total (hash-ref a 'total-bytes #f))
                            (list `(a ([href ,(string-append "/console/campaigns/" id "/vehicles/"
                                                             (at a 'vehicle-id))])
                                       ,(at a 'vehicle-id))
                                  (at a 'batch-id) (at a 'state)
                                  (at a 'previous)
                                  (if (and received total (> total 0))
                                      (string-append (~a (quotient (* 100 received) total)) "%") "")
                                  (at a 'result) (at a 'updated)
                                  (at a 'detail))))
                  (h2 "Actions")
                  ,@(if (eq? role 'read) '() (campaign-actions id state token))))))

;; The per-vehicle timeline of a campaign: the assignment, the commands of
;; the vehicle and its events, newest last.
(define (timeline-page token role id vehicle)
  (define ops (current-rest-operations))
  (define campaign (run-operation ops 'campaign-show (hasheq 'campaign-id id) #:role role))
  (define assignments (filter (lambda (a) (string=? (at a 'vehicle-id) vehicle))
                              (items campaign 'assignments)))
  (define commands (items (run-operation ops 'command-list (hasheq 'vehicle-id vehicle) #:role role) 'commands))
  (define events (items (run-operation ops 'event-list (hasheq 'vehicle-id vehicle 'limit 200) #:role role) 'events))
  (page (string-append "Campaign " id " · vehicle " vehicle) role
        (append (notice (current-query))
                `((p (a ([href ,(string-append "/console/campaigns/" id)]) "Back to the campaign"))
                  (h2 "Assignment")
                  ,(table '("Batch" "State" "Previous" "Received" "Total" "Result" "Detail" "Created" "Updated")
                          (for/list ([a (in-list assignments)])
                            (list (at a 'batch-id) (at a 'state)
                                  (at a 'previous) (at a 'received-bytes)
                                  (at a 'total-bytes) (at a 'result)
                                  (at a 'detail) (at a 'created)
                                  (at a 'updated))))
                  (h2 "Commands")
                  ,(table '("Created" "Command" "Type" "State" "Payload")
                          (for/list ([c (in-list commands)])
                            (list (at c 'created) (at c 'command-id)
                                  (at c 'type) (at c 'state)
                                  `(pre ,(jsexpr->string (hash-ref c 'payload))))))
                  (h2 "Events")
                  ,(table '("Received" "Type" "Payload")
                          (for/list ([e (in-list (reverse events))])
                            (list (at e 'received) (at e 'type)
                                  `(pre ,(jsexpr->string (hash-ref e 'payload))))))))))

;; The diagnostic session list.
(define (diagnostics-page token role)
  (define sessions (items (run-operation (current-rest-operations) 'diag-session-list (hasheq) #:role role) 'sessions))
  (page "Diagnostics" role
        (append (notice (current-query))
                (if (eq? role 'read) '() `((p (a ([class "btn"] [href "/console/diagnostics/new"]) "Open a session"))))
                (list (table '("Session" "Vehicle" "Mode" "State" "Engineer" "Created" "Opened" "Closed" "Detail")
                             (for/list ([s (in-list sessions)])
                               (list `(a ([href ,(string-append "/console/sessions/" (at s 'session-id))])
                                          ,(at s 'session-id))
                                     (at s 'vehicle-id) (at s 'mode)
                                     (at s 'state) (at s 'engineer)
                                     (at s 'created) (at s 'opened)
                                     (at s 'closed) (at s 'detail))))))))

;; The session form. The resources are lines of path prefixes.
(define (session-form token role [error #f] [form (hash)])
  (page "Open a diagnostic session" role
        (append (if error `((div ([class "error"]) ,error)) '())
                (list (post-form "/console/diagnostics/new" token
                                 (append (field "Vehicle id" "vehicle-id" (form-field form "vehicle-id"))
                                         (field "Engineer" "engineer" (form-field form "engineer"))
                                         (select-field "Mode" "mode" '(("read-only" "read-only") ("read-write" "read-write"))
                                                       (form-field form "mode" "read-only"))
                                         (textarea-field "Resources (one path prefix per line, e.g. /vehicle/apps/radar)"
                                                         "resources" (form-field form "resources")))
                                 "Open")))
        'diagnostics))

;; One session: the session, its requests, a form to send a request and
;; the close action. A read-write session is sent by an admin only.
(define (session-page token role id [error #f] [form (hash)])
  (define ops (current-rest-operations))
  (define shown (run-operation ops 'diag-session-show (hasheq 'session-id id) #:role role))
  (define s (hash-ref shown 'session))
  (define state (at s 'state))
  (define open? (or (string=? state "open") (string=? state "opening")))
  (page (string-append "Session " id) role
        (append (notice (current-query))
                (if error `((div ([class "error"]) ,error)) '())
                `((h2 "Session")
                  ,(table '("Field" "Value")
                          (list (list "Vehicle" (at s 'vehicle-id))
                                (list "Mode" (at s 'mode))
                                (list "State" state) (list "Engineer" (at s 'engineer))
                                (list "Resources" (at s 'resources))
                                (list "Created" (at s 'created))
                                (list "Opened" (at s 'opened))
                                (list "Closed" (at s 'closed))
                                (list "Detail" (at s 'detail))))
                  (h2 "Requests")
                  ,(table '("Created" "Request" "Method" "Path" "State" "Status" "Response")
                          (for/list ([r (in-list (items shown 'requests))])
                            (list (at r 'created) (at r 'request-id)
                                  (at r 'method) `(code ,(at r 'path))
                                  (at r 'state) (at r 'status)
                                  `(pre ,(at r 'response))))))
                (if (and open? (not (eq? role 'read)))
                    `((h2 "Send a request")
                      ,(post-form (string-append "/console/sessions/" id "/requests") token
                                  (append (select-field "Method" "method"
                                                        '(("GET" "GET") ("POST" "POST") ("PUT" "PUT")
                                                          ("PATCH" "PATCH") ("DELETE" "DELETE"))
                                                        (form-field form "method" "GET"))
                                          (field "Path" "path" (form-field form "path"))
                                          (textarea-field "Body (optional)" "body" (form-field form "body")))
                                  "Send"))
                    '())
                (if (and open? (not (eq? role 'read)))
                    `((h2 "Actions")
                      (form ([method "post"] [action ,(string-append "/console/sessions/" id "/close")])
                            ,@(csrf-field token)
                            (button ([class "danger"] [type "submit"]) "Close the session")))
                    '()))))

;; The token list; a created token is shown once on this page.
(define (tokens-page token role [created #f] [error #f])
  (define tokens (items (run-operation (current-rest-operations) 'token-list (hasheq) #:role role) 'tokens))
  (page "Tokens" role
        (append (if created
                    `((div ([class "ok"]) "Token created; it is shown only now: " (code ,(hash-ref created 'token))))
                    '())
                (if error `((div ([class "error"]) ,error)) '())
                `((p "Tokens are the only way to sign in, here and for the REST API. The name is unique; "
                     "a second token with the same name replaces a revoked one.")
                  ,(post-form "/console/tokens" token
                              (append (field "Name" "name")
                                      (select-field "Role" "role" '(("read" "read") ("operator" "operator") ("admin" "admin"))))
                              "Create")
                  (h2 "Tokens")
                  ,(table '("Name" "Role" "Created" "Last used" "Revoked" "")
                          (for/list ([t (in-list tokens)])
                            (list (at t 'name) (at t 'role)
                                  (at t 'created) (at t 'last-used)
                                  (at t 'revoked)
                                  (if (hash-ref t 'revoked #f)
                                      ""
                                      `(form ([class "inline"] [method "post"] [action "/console/tokens/revoke"])
                                             ,@(csrf-field token)
                                             (input ([type "hidden"] [name "name"] [value ,(at t 'name)]))
                                             (button ([class "danger"] [type "submit"]) "Revoke"))))))))))

;; ----------------------------------------------------------------- routing

;; The error of an operation as a page: 404 for anything unknown, 403 when
;; the role is too weak, 400 for a bad input, otherwise the code itself.
(define (error-page e role back)
  (define code (dispatch-error-code e))
  (define status (status-of code))
  (html-response
                 (page "Request failed" role
                       `((div ([class "error"]) ,(symbol->string code) ": " ,(dispatch-error-message e))
                         (p (a ([href ,back]) "Back")))
                       'console) status))

;; Runs the action of a form with the role of the visitor; a failed
;; operation re-renders the form with the message and the entered values.
(define (try-action action form render-error)
  (with-handlers ([dispatch-error? (lambda (e) (render-error (string-append (symbol->string (dispatch-error-code e))
                                                                            ": " (dispatch-error-message e))
                                                      form))])
                  [exn:fail? (lambda (e) (render-error (exn-message e) form))])
    (action))

;; Routes one console request; #f when the path is not a console path.
;; Every page except the sign-in needs a token; without one the browser is
;; sent to the sign-in page. A POST without the CSRF field is refused.
(define (console-route req)
  (define raw-method (request-method req))
  (define method (if (bytes? raw-method) (string->symbol (bytes->string/latin-1 raw-method)) raw-method))
  (define path (map path/param-path (url-path (request-uri req))))
  (define form (if (eq? method (quote POST)) (form-of req) (hash)))
  (current-query (query-of req))
  (define token (session-token req))
  (current-page-token token)
  (define role (or (and token (token-role token)) 'read))
  (define (with-role render)
    (with-handlers ([dispatch-error? (lambda (e) (error-page e role "/console"))]
                    [exn:fail? (lambda (e)
                                 (log-error "dispatch console: ~a" (exn-message e))
                                 (error-page (dispatch-error (format "internal: ~a" (exn-message e))
                                                             (current-continuation-marks) 'internal "internal")
                                              role "/console"))])
      (html-response (render))))
  (match (list method path)
    [(list (quote GET) (list "console" "login"))
     (if token (redirect "/console") (html-response (login-page)))]
    [(list (quote POST) (list "console" "login")) (do-login req form)]
    [(list (quote POST) (list "console" "logout"))
     (redirect "/console/login" (session-cookie ""))]
    [_ #:when (or (null? path) (not (string=? (car path) "console"))) #f]
    [_ (if (not token)
           (redirect "/console/login")
           (let ([post (lambda (action render-error)
                         (if (csrf-ok? req form)
                             (try-action (lambda () (action)) form render-error)
                             (html-response (page "Request failed" role
                                                  '((div ([class "error"]) "The form is not valid; reload the page and try again.")
                                                    (p (a ([href "/console"]) "Back")))) 403)))])
             (match (list method path)
         [(list (quote GET) (list "console")) (with-role (lambda () (overview token role)))]
         [(list (quote GET) (list "console" "vehicles")) (with-role (lambda () (vehicles-page token role)))]
         [(list (quote GET) (list "console" "vehicles" "new"))
          (html-response (vehicle-form token role))]
         [(list (quote POST) (list "console" "vehicles" "new"))
          (post (lambda ()
                   (run-operation (current-rest-operations) 'vehicle-create
                                  (with-optional
                                   (hasheq 'vehicle-id (form-field form "vehicle-id")
                                           'vin (form-field form "vin")
                                           'hardware (form-field form "hardware"))
                                   'certificate-subject (optional-field form "certificate-subject"))
                                  #:role role)
                   (redirect (string-append "/console/vehicles?ok=Registered+"
                                             (form-field form "vehicle-id"))))
                (lambda (error f) (html-response (vehicle-form token role error f) 400)))]
         [(list (quote GET) (list "console" "vehicles" id)) (with-role (lambda () (vehicle-page token role id)))]
         [(list (quote GET) (list "console" "groups")) (with-role (lambda () (groups-page token role)))]
         [(list (quote GET) (list "console" "groups" "new")) (html-response (group-form token role))]
         [(list (quote POST) (list "console" "groups" "new"))
          (post (lambda ()
                   (run-operation (current-rest-operations) 'group-create
                                  (hasheq 'name (form-field form "name")
                                          'model (form-field form "model")
                                          'hardware (form-field form "hardware")
                                          'region (form-field form "region")
                                          'vehicles (form-lines (form-field form "vehicles")))
                                  #:role role)
                   (redirect (string-append "/console/groups?ok=Created+group+" (form-field form "name"))))
                (lambda (error f) (html-response (group-form token role error f) 400)))]
         [(list (quote GET) (list "console" "packages")) (with-role (lambda () (packages-page token role)))]
         [(list (quote GET) (list "console" "packages" "register"))
          (html-response (package-form token role))]
         [(list (quote POST) (list "console" "packages" "register"))
          (post (lambda ()
                   (define input (hasheq 'directory (form-field form "directory")))
                   (define key (optional-field form "public-key"))
                   (run-operation (current-rest-operations) 'package-register
                                  (with-optional input 'public-key key) #:role role)
                   (redirect "/console/packages?ok=Package+registered"))
                (lambda (error f) (html-response (package-form token role error f) 400)))]
         [(list (quote GET) (list "console" "packages" id version))
          (with-role (lambda () (package-page token role id version)))]
         [(list (quote GET) (list "console" "campaigns")) (with-role (lambda () (campaigns-page token role)))]
         [(list (quote GET) (list "console" "campaigns" "new"))
          (html-response (campaign-form token role))]
         [(list (quote POST) (list "console" "campaigns" "new"))
          (post (lambda ()
                   (define batches
                     (map (lambda (line)
                            (match (regexp-split #rx"\\s+" line)
                              [(list name ratio) (hasheq 'name name 'ratio (string->number ratio))]
                              [_ (error 'campaign "a batch line is a name and a ratio: ~a" line)]))
                          (form-lines (form-field form "batches"))))
                   (define input (hasheq 'name (form-field form "name")
                                          'software-id (form-field form "software-id")
                                          'version (form-field form "version")))
                   (run-operation (current-rest-operations) 'campaign-create
                                  (if (null? batches) input (hash-set input 'batches batches)) #:role role)
                   (redirect (string-append "/console/campaigns?ok=Campaign+created")))
                (lambda (error f) (html-response (campaign-form token role error f) 400)))]
         [(list (quote GET) (list "console" "campaigns" id)) (with-role (lambda () (campaign-page token role id)))]
         [(list (quote POST) (list "console" "campaigns" id action))
          (post (lambda ()
                   (run-operation (current-rest-operations)
                                  (string->symbol (string-append "campaign-" action))
                                  (hasheq 'campaign-id id) #:role role)
                   (redirect (string-append "/console/campaigns/" id "?ok=" action)))
                (lambda (error f)
                  (html-response (page "Request failed" role
                                          `((div ([class "error"]) ,error)
                                            (p (a ([href ,(string-append "/console/campaigns/" id)]) "Back")))) 400)))]
         [(list (quote GET) (list "console" "campaigns" id "vehicles" vehicle))
          (with-role (lambda () (timeline-page token role id vehicle)))]
         [(list (quote GET) (list "console" "diagnostics")) (with-role (lambda () (diagnostics-page token role)))]
         [(list (quote GET) (list "console" "diagnostics" "new")) (html-response (session-form token role))]
         [(list (quote POST) (list "console" "diagnostics" "new"))
          (post (lambda ()
                   (run-operation (current-rest-operations) 'diag-session-create
                                  (hasheq 'vehicle-id (form-field form "vehicle-id")
                                          'engineer (form-field form "engineer")
                                          'mode (form-field form "mode")
                                          'resources (form-lines (form-field form "resources")))
                                  #:role role)
                   (redirect "/console/diagnostics?ok=Session+opened"))
                (lambda (error f) (html-response (session-form token role error f) 400)))]
         [(list (quote GET) (list "console" "sessions" id))
          (with-role (lambda () (session-page token role id)))]
         [(list (quote POST) (list "console" "sessions" id "requests"))
          (post (lambda ()
                   (define input (hasheq 'session-id id
                                         'method (form-field form "method")
                                         'path (form-field form "path")))
                   (define body (string-trim (form-field form "body")))
                   (run-operation (current-rest-operations) 'diag-request-create
                                  (if (string=? body "") input (hash-set input 'body body)) #:role role)
                   (redirect (string-append "/console/sessions/" id)))
                (lambda (error f) (html-response (session-page token role id error f) 400)))]
         [(list (quote POST) (list "console" "sessions" id "close"))
          (post (lambda ()
                   (run-operation (current-rest-operations) 'diag-session-close (hasheq 'session-id id) #:role role)
                   (redirect (string-append "/console/sessions/" id "?ok=Session+closed")))
                (lambda (error f) (html-response (session-page token role id error f) 400)))]
         [(list _ (list "console" "tokens"))
          (if (eq? role 'admin)
              (with-role (lambda () (tokens-page token role)))
              (html-response (page "Tokens" role
                                      '((div ([class "error"]) "permission-denied: token-list needs admin"))) 403))]
         [(list (quote POST) (list "console" "tokens"))
          (post (lambda ()
                   (define created (run-operation (current-rest-operations) 'token-create
                                                  (hasheq 'name (form-field form "name")
                                                          'role (form-field form "role"))
                                                  #:role role))
                   (html-response (tokens-page token role created)))
                (lambda (error f) (html-response (tokens-page token role #f error) 400)))]
         [(list (quote POST) (list "console" "tokens" "revoke"))
          (post (lambda ()
                   (run-operation (current-rest-operations) 'token-revoke (hasheq 'name (form-field form "name"))
                                  #:role role)
                   (redirect "/console/tokens?ok=Token+revoked"))
                (lambda (error f) (html-response (tokens-page token role #f error) 400)))]
         [_ (html-response (page "Not found" role
                                    '((div ([class "error"]) "No such page") (p (a ([href "/console"]) "Back")))) 404)])))]))
