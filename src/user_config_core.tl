(import cli_event_core as events)

;; Operational preferences captured once by the CLI before dispatch.
(import stdlib.byte_buf)
(import stdlib.env)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.json)
(import stdlib.net.url)
(import stdlib.iterator)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.string)

(defstruct UserConfig
  (jobs i64)
  (colour String)
  (verbosity String)
  (cache-dir String)
  ;; The canonical origin key that GitHub package fetches connect to instead
  ;; of `https://github.com`, or empty. Package identities keep the canonical
  ;; GitHub remote, and every fetched commit is still verified against its pin.
  (github-origin String))

(defenum ResultUserConfig
  (Ok UserConfig)
  (Err String))

(define user-config-active : UserConfig
  (UserConfig 0 "" "" "" ""))

(define (user-config-absolute-path? [path : (& str)]) : bool
  (cfg
    windows
    (fs.path-absolute? path)
    (and (> (string.string-length path) 0) (= (string.string-ref path 0) '/'))))

(define (user-config-path) : String
  (let
    [parent : String
      (cfg
        windows
        (env.var-value "APPDATA")
        (let
          [xdg : String (env.var-value "XDG_CONFIG_HOME")]
          [home : String (env.var-value "HOME")]
          (cond
            [(user-config-absolute-path? (& xdg)) xdg]
            [(user-config-absolute-path? (& home))
              (fs.path-join (& home) ".config")]
            [else ""])))]
    (if (user-config-absolute-path? (& parent))
      (fs.path-join (& parent) "typelisp/config.json")
      "")))

;; `https://host[:port]`, or `http://` to the loopback IP literals 127.0.0.1
;; and [::1] only, without a path, query or fragment. Empty when invalid.
(define (user-config-github-origin-key [text : (& str)]) : String
  (match (url.parse-http-url text (url.default-url-limits))
    [(HttpUrlOk parsed)
      (let
        [host : String (url.url-host-to-string (& parsed.host))]
        [secure : bool
          (match (& parsed.scheme)
            [(HttpSchemeHttps) true]
            [(HttpSchemeHttp) false])]
        (if (and
          (string.eq (& parsed.path) "/")
          (match (& parsed.query)
            [(UrlPartAbsent) true]
            [(UrlPartPresent _) false])
          (match (& parsed.fragment)
            [(UrlPartAbsent) true]
            [(UrlPartPresent _) false])
          (or
            secure
            (string.eq (& host) "127.0.0.1")
            (string.eq (& host) "[::1]")))
          (url.http-origin-key (& (url.http-url-origin (& parsed))))
          ""))]
    [(HttpUrlErr _) ""]))

(define (user-config-error [path : (& str)] [message : (& str)]) : ResultUserConfig
  (Err (str_cat.str-cat-scoped path ": " message)))

(define (user-config-decode
  [path : (& str)]
  [members : (& members json.JsonMemberSeq)]) : ResultUserConfig
  (let
    [out : UserConfig (UserConfig 0 "" "" "" "")]
    [version-seen : bool false]
    (for [index (iterator.range 0 (json.member-list-count-ref members))]
      (let
        [member : (& members json.JsonMember)
          (& (array-ref members.slots index))]
        (cond
          [(string.eq (& member.key) "version")
            (match (& member.value)
              [(JsonNumber value)
                (unless
                  (and (not version-seen) (string.eq value "1"))
                  (return
                    (user-config-error
                      path
                      "expected one version field with value 1")))
                (set! version-seen true)]
              [_
                (return
                  (user-config-error path "version must be the integer 1"))])]
          [(string.eq (& member.key) "jobs")
            (match (& member.value)
              [(JsonNumber value)
                (match (json.number->i64 value)
                  [(OkJsonNumberI64 jobs)
                    (unless
                      (and (= out.jobs 0) (> jobs 0))
                      (return
                        (user-config-error
                          path
                          "expected one positive integer jobs value")))
                    (set! out.jobs jobs)]
                  [_
                    (return
                      (user-config-error path "jobs must be a positive integer"))])]
              [_
                (return
                  (user-config-error path "jobs must be a positive integer"))])]
          [(string.eq (& member.key) "colour")
            (match (& member.value)
              [(JsonString value)
                (unless
                  (and
                    (string.eq (& out.colour) "")
                    (or (string.eq value "never") (string.eq value "always")))
                  (return
                    (user-config-error
                      path
                      "expected one colour value (never or always)")))
                (set! out.colour (string.copy value))]
              [_
                (return
                  (user-config-error path "colour must be never or always"))])]
          [(string.eq (& member.key) "verbosity")
            (match (& member.value)
              [(JsonString value)
                (unless
                  (and
                    (string.eq (& out.verbosity) "")
                    (or (string.eq value "normal") (string.eq value "quiet")))
                  (return
                    (user-config-error
                      path
                      "expected one verbosity value (normal or quiet)")))
                (set! out.verbosity (string.copy value))]
              [_
                (return
                  (user-config-error path "verbosity must be normal or quiet"))])]
          [(string.eq (& member.key) "cache-dir")
            (match (& member.value)
              [(JsonString value)
                (unless
                  (and
                    (string.eq (& out.cache-dir) "")
                    (> (string.string-length value) 0)
                    (< (string.index-of-byte value 0 0) 0))
                  (return
                    (user-config-error
                      path
                      "expected one non-empty cache-dir path")))
                (set!
                  out.cache-dir
                  (if (user-config-absolute-path? value)
                    (fs.path-normalize value)
                    (fs.path-normalize
                      (& (fs.path-join (& (fs.dirname path)) value)))))]
              [_ (return (user-config-error path "cache-dir must be a string"))])]
          [(string.eq (& member.key) "github-origin")
            (match (& member.value)
              [(JsonString value)
                (let
                  [key : String (user-config-github-origin-key value)]
                  (unless
                    (and
                      (string.eq (& out.github-origin) "")
                      (not (string.eq (& key) "")))
                    (return
                      (user-config-error
                        path
                        "expected one github-origin: an https origin, or http to 127.0.0.1 or [::1], without a path")))
                  (set! out.github-origin key))]
              [_
                (return
                  (user-config-error path "github-origin must be a string"))])]
          [else
            (return
              (user-config-error
                path
                (&
                  (str_cat.str-cat
                    "unsupported user setting "
                    (json.stringify
                      (json.JsonString (string.copy (& member.key))))
                    "; put code-affecting settings in typelisp.pkg"))))])))
    (if version-seen
      (Ok out)
      (user-config-error path "missing version (expected 1)"))))

(define (user-config-read [path : (& str)]) : ResultUserConfig
  (if (string.eq path "")
    (Ok (UserConfig 0 "" "" "" ""))
    (match (io.try-read-file path)
      [(OkIoBytes bytes)
        (match (json.parse (& (byte_buf.to-string bytes)))
          [(OkJson value)
            (match (& value)
              [(JsonObject members) (user-config-decode path members)]
              [_ (user-config-error path "expected a JSON object")])]
          [_ (user-config-error path "invalid JSON")])]
      [(ErrIoBytes error)
        (if (io.error-not-found? error)
          (Ok (UserConfig 0 "" "" "" ""))
          (user-config-error path "could not read user configuration"))])))

(define (user-config-install! [config : UserConfig]) : unit
  (set! user-config-active config))

(define (user-config-initialize!) : i64
  (match (user-config-read (& (user-config-path)))
    [(Ok config)
      (user-config-install! config)
      0]
    [(Err message)
      (events.report-error (& message))
      1]))

(define (user-config-values) : UserConfig
  (UserConfig
    user-config-active.jobs
    (string.copy (& user-config-active.colour))
    (string.copy (& user-config-active.verbosity))
    (string.copy (& user-config-active.cache-dir))
    (string.copy (& user-config-active.github-origin))))

(define (user-config-jobs) : i64
  user-config-active.jobs)

(define (user-config-colour?) : bool
  (string.eq (& user-config-active.colour) "always"))

(define (user-config-quiet?) : bool
  (string.eq (& user-config-active.verbosity) "quiet"))

(define (user-config-cache-dir) : String
  (string.copy (& user-config-active.cache-dir)))

(define (user-config-github-origin) : String
  (string.copy (& user-config-active.github-origin)))

(define (user-config-colour-label [label : String] [code : (& str)]) : String
  (if (user-config-colour?)
    (let
      [esc : String (byte_buf.to-string (byte_buf.push (byte_buf.new) 27))]
      (str_cat.str-cat (string.copy (& esc)) (string.copy code) label esc "[0m"))
    label))