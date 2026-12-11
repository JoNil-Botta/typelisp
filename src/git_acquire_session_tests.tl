;; Coordinator tests across transports: the same upload-pack transcripts are
;; served as one pkt-line stream and as smart-HTTP/1.1 responses on scripted
;; connections. Every pin kind in both object formats must stage the same
;; verified commit, commit object and checkout inventory with the same events
;; and counters, and every failure must stop in its own phase with a closed
;; reason before any later phase starts.
(import git_acquire_core as acquire)
(import git_acquire_http_core as http)
(import git_acquire_ssh_core as ssh_session)
(import git_acquire_tests as suite)
(import git_checkout_inventory_core as inv)
(import git_checkout_materialize_core as materialize)
(import git_checkout_materialize_tests as fixture)
(import git_checkout_plan_core as plan)
(import git_http_transport_core as gh)
(import git_object_core as git)
(import git_protocol_tests as wire_fixture)
(import git_ssh_transport_core as gs)
(import stdlib.byte_buf)
(import stdlib.fs)
(import stdlib.fs_rooted as rooted)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.net.http_body_decode as body)
(import stdlib.net.http_exchange as exchange)
(import stdlib.net.resolver_config)
(import stdlib.net.url)
(import stdlib.str_cat)
(import stdlib.string)

;; --- scripted smart HTTP -----------------------------------------------------
;; Connection k answers request k with `responses[k - 1]` once the request
;; arrived and then closes, so each request needs a fresh connection.
(define responses : (Array String 3)
  (make-array String 3))

;; Request bytes, recorded without allocating from inside the exchange.
(define sent : (Array u8 16384)
  (make-array u8 16384))
(define sent-size : i64
  0)
(define request-start : (Array i64 3)
  (make-array i64 3))
(define request-size : (Array i64 3)
  (make-array i64 3))
(define served : i64
  0)
(define connects : i64
  0)
(define closes : i64
  0)
(define waits : i64
  0)
(define status-line : String
  "200 OK")
(define extra-header : String
  "")
(define refuse : bool
  false)

(define (response [kind : (& str)] [payload : (& str)]) : String
  (str_cat.str-cat
    "HTTP/1.1 "
    (string.copy (& status-line))
    "\r\nContent-Type: application/x-git-upload-pack-"
    (string.copy kind)
    "\r\n"
    (string.copy (& extra-header))
    "Connection: close\r\nContent-Length: "
    (string.int->string (string.string-length payload))
    "\r\n\r\n"
    (string.copy payload)))

;; Answer with the transcripts `suite.v2` scripted last.
(define (respond!) : unit
  (set!
    (array-ref responses 0)
    (response "advertisement" (& (array-ref suite.transcript 0))))
  (set!
    (array-ref responses 1)
    (response "result" (& (array-ref suite.transcript 1))))
  (set!
    (array-ref responses 2)
    (response "result" (& (array-ref suite.transcript 2)))))

;; Serve the transcripts `suite.v2` scripted last with 200 responses.
(define (serve!) : unit
  (set! status-line "200 OK")
  (set! extra-header "")
  (respond!)
  (set! sent-size 0)
  (for [i (iterator.range 0 3)]
    (set! (array-ref request-start i) 0)
    (set! (array-ref request-size i) 0))
  (set! served 0)
  (set! connects 0)
  (set! closes 0)
  (set! waits 0)
  (set! refuse false))

;; Copy at most 61 unserved bytes of `input`.
(define (fill! [input : (& str)] [output : (&mut bytes)]) : i64
  (let
    [count : i64 (- (string.string-length input) served)]
    (when (> count 61) (set! count 61))
    (when
      (> count (byte_buf.bytes-mut-length output))
      (set! count (byte_buf.bytes-mut-length output)))
    (for [index (iterator.range 0 count)]
      (byte_buf.bytes-set!
        output
        index
        (cast (string.string-ref input (+ served index)) : u8)))
    count))

(define (http-read [context : i64] [output : (&mut bytes)]) : exchange.HttpExchangeIo
  (fixture.require (= context connects) "read on a stale connection")
  ;; Answer once the whole request arrived: the discovery head, or the
  ;; session's exact pkt-line body after the POST head.
  (unless
    (ends-with?
      (& (request-text (- context 1)))
      (&
        (if (= context 1)
          "\r\n\r\n"
          (string.copy (& (array-ref suite.outbound (- context 2)))))))
    (return (exchange.HttpExchangeWouldBlock)))
  (let
    [count : i64 (fill! (& (array-ref responses (- context 1))) output)]
    (+= served count)
    (if (= count 0)
      (exchange.HttpExchangeTerminal (body.HttpBodyOrderlyEof))
      (exchange.HttpExchangeProgress count))))

(define (http-write [context : i64] [input : (& bytes)]) : exchange.HttpExchangeIo
  (fixture.require (= context connects) "write on a stale connection")
  (let
    [count (byte_buf.bytes-length input)]
    (fixture.require (<= (+ sent-size count) 16384) "request bytes fit")
    (when
      (= (array-ref request-size (- context 1)) 0)
      (set! (array-ref request-start (- context 1)) sent-size))
    (for [i (iterator.range 0 count)]
      (set! (array-ref sent (+ sent-size i)) (byte_buf.bytes-get input i 0)))
    (+= sent-size count)
    (set!
      (array-ref request-size (- context 1))
      (+ (array-ref request-size (- context 1)) count))
    (exchange.HttpExchangeProgress count)))

;; Request `index` as text.
(define (request-text [index : i64]) : String
  (let
    [start (array-ref request-start index)]
    [size (array-ref request-size index)]
    [buffer (byte_buf.from-array (__tl_make-array u8 size))]
    (let
      [view (byte_buf.as-mut-bytes (&mut buffer))]
      (for [i (iterator.range 0 size)]
        (byte_buf.bytes-set! view i (array-ref sent (+ start i)))))
    (byte_buf.bytes-to-string (byte_buf.as-bytes (& buffer)))))

(define (http-close [_context : i64]) : unit
  (+= closes 1))

(define (http-connect
  [_repository : (& url.HttpUrl)]
  [_dns : (& resolver_config.ResolverConfigResult)]) : http.Connection
  (if (or refuse (>= connects 3))
    (http.Unavailable (acquire.ConnectFault.Refused))
    (begin
      (+= connects 1)
      (set! served 0)
      (http.Open
        (exchange.exchange-open
          (exchange.exchange-adapter
            connects
            http-read
            http-write
            http-close
            (body.HttpBodyPlainTransport)))))))

(define (http-wait [_interest : exchange.HttpExchangeInterest]) : exchange.HttpExchangeControl
  (+= waits 1)
  (if (< waits 100000)
    (exchange.HttpExchangeContinue)
    (exchange.HttpExchangeCancel)))

(define (keep-going) : bool
  true)

(define (link) : http.Link
  (http.Link
    (match (url.parse-http-url
      "http://example.test/repo.git"
      (url.default-url-limits))
      [(HttpUrlOk value) value]
      [(HttpUrlErr _) (io.panic "fixture URL")])
    (gh.git-http-default-limits)
    ;; The scripted connections never resolve a name.
    (resolver_config.ResolverConfigErr
      (resolver_config.error-at (ConfigAdapters) 0 0 (ConfigUnavailable)))
    http-connect
    http-wait
    keep-going))

;; --- runs --------------------------------------------------------------------
(defenum Transport
  (Pkt)
  (Http))

(define (request [pin : (& git.GitRevSelector)]) : acquire.Request
  (acquire.Request (suite.copy-pin pin) (acquire.Any) (acquire.default-limits)))

(define (fetched
  [transport : (& Transport)]
  [pin : (& git.GitRevSelector)]
  [report : (&mut acquire.Report)]) : acquire.ResultVerified
  (suite.clear-events)
  (match transport
    [(Pkt) (acquire.acquire (request pin) (& suite.script) report suite.record)]
    [(Http) (http.fetch (link) (request pin) report suite.record)]))

;; Run one acquisition into a fresh stage under `path`.
(define (stage-run
  [transport : (& Transport)]
  [pin : (& git.GitRevSelector)]
  [limits : plan.Limits]
  [cancel : (-> bool)]
  [path : (& str)]) : acquire.ResultAcquired
  (with
    ([root (rooted.open-root path rooted.never-cancelled) rooted.drop-directory])
    (with
      ([stage
          (rooted.create-directory (& root) "stage" rooted.never-cancelled)
          rooted.drop-directory])
      (fixture.require
        (rooted.ok? (rooted.directory-status (& stage)).operation)
        "create stage")
      (let
        [report (acquire.new-report)]
        [source (fetched transport pin (&mut report))]
        [result
          (acquire.fetch-checkout!
            source
            report
            limits
            (materialize.Options false)
            (& stage)
            cancel
            suite.record)]
        (fixture.require
          (rooted.ok? (rooted.close-directory! (&mut stage)))
          "close stage")
        (fixture.require
          (rooted.ok? (rooted.close-directory! (&mut root)))
          "close stage parent")
        result))))

(define (never) : bool
  false)

(define (always) : bool
  true)

(define (encoded [acquired : (& acquire.Acquired)]) : String
  (match (inv.git-inventory-encode (& acquired.inventory))
    [(Ok bytes) bytes]
    [(Err _) (io.panic "staged inventory does not encode")]))

(define (phase-code [phase : (& acquire.Phase)]) : i64
  (match phase
    [(Resolving) 0]
    [(Negotiating) 1]
    [(Fetching) 2]
    [(Verifying) 3]
    [(Planning) 4]
    [(Materializing) 5]
    [(Indexing) 6]
    [(Done) 7]))

;; Stage `pin` and return its commit, commit object and inventory, joined.
(define (staged
  [transport : (& Transport)]
  [pin : (& git.GitRevSelector)]
  [want : (& str)]) : String
  (let
    [path (fixture.temp "." "git-acquire-session")]
    [stage (fixture.child (& path) "stage")]
    [acquired
      (match (stage-run transport pin (plan.v1-limits) never (& path))
        [(Ok acquired) acquired]
        [(Err _) (io.panic "staged acquisition failed")])]
    (suite.require-events 12345 5 "acquisition and checkout events")
    (fixture.require (= (phase-code (& acquired.report.phase)) 7) "done phase")
    (fixture.require
      (string.eq (& acquired.commit.hex) want)
      "staged the selected commit")
    (fixture.require
      (and
        ;; Only a listing, the first of two rounds, reports refs.
        (= (> acquired.report.refs 0) (= suite.rounds 2))
        (> acquired.report.pack-bytes 0)
        (> acquired.report.objects 0)
        (> acquired.report.entries 0)
        (> acquired.report.inventory-bytes 0))
      "acquisition counters")
    (fixture.check-file
      (& (fixture.child (& stage) "typelisp.pkg"))
      "(package \"fixture\")\n"
      false)
    (fixture.check-absent (& (fixture.child (& stage) "unselected")))
    (suite.remove-tree (& stage))
    (fixture.require-io (fs.try-remove-dir (& path)))
    (str_cat.str-cat
      (string.copy (& acquired.commit.hex))
      " "
      (string.int->string acquired.report.pack-bytes)
      " "
      (string.int->string acquired.report.objects)
      " "
      (string.copy (& acquired.raw))
      " "
      (encoded (& acquired)))))

(define (ends-with? [text : (& str)] [suffix : (& str)]) : bool
  (let
    [size (string.string-length text)]
    [tail (string.string-length suffix)]
    (and
      (>= size tail)
      (string.eq (& (string.substring text (- size tail) tail)) suffix))))

;; --- scenarios ---------------------------------------------------------------
;; 0: depth-one branch, 1: nested annotated tag, 2: advertised exact commit.
(define (pin-for [wide : bool] [kind : i64]) : git.GitRevSelector
  (cond
    [(= kind 0) (git.Branch "refs/heads/main")]
    [(= kind 1) (git.GitRevSelector.Tag "refs/tags/outer")]
    [else (git.ExactId (suite.commit-id wide))]))

(define (script! [wide : bool] [kind : i64] [body : (& str)]) : unit
  (let
    [id (suite.commit-id wide)]
    (cond
      [(= kind 0)
        (suite.v2
          wide
          (& id)
          "refs/heads/main"
          (suite.ref-line (string.copy (& id)) "refs/heads/main")
          (& id)
          body)]
      [(= kind 1)
        (let
          [tag (suite.tag-id wide)]
          (suite.v2
            wide
            ""
            "refs/tags/outer"
            (wire_fixture.gp-line
              (str_cat.str-cat
                (string.copy (& tag))
                " refs/tags/outer peeled:"
                (string.copy (& id))))
            (& tag)
            body))]
      [else
        (suite.v2
          wide
          ""
          ""
          (suite.ref-line (string.copy (& id)) "HEAD")
          (& id)
          body)])
    (serve!)))

;; Both transports stage the same verified result from the same transcripts.
(define (agree [wide : bool] [kind : i64]) : unit
  (let
    [pin (pin-for wide kind)]
    [want (suite.commit-id wide)]
    [body (suite.full-pack wide)]
    (script! wide kind (& body))
    (let
      [over-pkt (staged (& (Pkt)) (& pin) (& want))]
      (script! wide kind (& body))
      (let
        [over-http (staged (& (Http)) (& pin) (& want))]
        (fixture.require
          (string.eq (& over-pkt) (& over-http))
          "pkt and HTTP sessions staged different results")
        (fixture.require
          (and (= connects (+ suite.rounds 1)) (= closes (+ suite.rounds 1)))
          "one closed connection per HTTP exchange")
        ;; Each POST carried exactly the session's request.
        (for [round (iterator.range 0 suite.rounds)]
          (fixture.require
            (ends-with?
              (& (request-text (+ round 1)))
              (& (array-ref suite.outbound round)))
            "HTTP requests"))))))

;; Stage over HTTP and require a failure that left the stage empty.
(define (fails
  [pin : (& git.GitRevSelector)]
  [limits : plan.Limits]
  [cancel : (-> bool)]) : acquire.Failure
  (let
    [path (fixture.temp "." "git-acquire-session-fail")]
    [stage (fixture.child (& path) "stage")]
    (match (stage-run (& (Http)) pin limits cancel (& path))
      [(Ok _)
        (io.panic
          (str_cat.str-cat
            "failing acquisition staged a checkout: "
            (string.copy (& status-line))
            (if refuse
              " refused"
              "")))]
      [(Err failure)
        (fixture.check-absent (& (fixture.child (& stage) "typelisp.pkg")))
        (fixture.require-io (fs.try-remove-dir (& stage)))
        (fixture.require-io (fs.try-remove-dir (& path)))
        failure])))

(define (stopped-in
  [failure : (& acquire.Failure)]
  [phase : i64]
  [message : String]) : unit
  (fixture.require (= (phase-code (& failure.report.phase)) phase) message))

(define (failures) : unit
  (let
    [branch (pin-for false 0)]
    [body (suite.full-pack false)]
    ;; Resolution failures open no fetch and emit no event.
    (suite.v2
      false
      ""
      "refs/heads/other"
      (suite.ref-line (suite.commit-id false) "refs/heads/main")
      ""
      (& body))
    (serve!)
    (let
      [failure
        (fails (& (git.Branch "refs/heads/other")) (plan.v1-limits) never)]
      (match failure.error
        [(Unadvertised) unit]
        [_ (io.panic "unadvertised branch error")])
      (stopped-in (& failure) 0 "unadvertised branch phase")
      (suite.require-events 0 0 "events of an unadvertised branch")
      (fixture.require (= connects 2) "unadvertised branch fetched"))
    (script! false 0 (& body))
    (set! refuse true)
    (match (fails (& branch) (plan.v1-limits) never).error
      [(Transport (Connect (Refused))) unit]
      [_ (io.panic "refused connection error")])
    (script! false 0 (& body))
    (set! status-line "404 Not Found")
    (respond!)
    (let
      [failure (fails (& branch) (plan.v1-limits) never)]
      (match failure.error
        [(Transport (HttpStatus)) unit]
        [_ (io.panic "HTTP status error")])
      (stopped-in (& failure) 0 "HTTP status phase"))
    (script! false 0 (& body))
    (set! status-line "302 Found")
    (set! extra-header "Location: http://example.test/elsewhere.git\r\n")
    (respond!)
    (match (fails (& branch) (plan.v1-limits) never).error
      [(Transport (Redirect)) unit]
      [_ (io.panic "HTTP redirect error")])
    ;; A corrupt pack stops before verification ends and before planning.
    (let
      [corrupt
        (str_cat.str-cat
          (string.substring (& body) 0 200)
          (if (= (string.string-ref (& body) 200) '0')
            "1"
            "0")
          (string.substring
            (& body)
            201
            (- (string.string-length (& body)) 201)))]
      (script! false 0 (& corrupt))
      (let
        [failure (fails (& branch) (plan.v1-limits) never)]
        (match failure.error
          [(Pack _) unit]
          [_ (io.panic "corrupt pack error")])
        (fixture.require
          (let
            [phase (phase-code (& failure.report.phase))]
            (or (= phase 2) (= phase 3)))
          "corrupt pack phase")
        (fixture.require (<= suite.event-count 3) "events after a corrupt pack")))
    ;; Checkout limits and cancellation stop after verification, with no
    ;; checkout event and an empty stage.
    (script! false 0 (& body))
    (let
      [limits (plan.v1-limits)]
      (set! limits.entries 0)
      (let
        [failure (fails (& branch) limits never)]
        (match failure.error
          [(Plan _) unit]
          [_ (io.panic "checkout plan limit error")])
        (stopped-in (& failure) 4 "checkout plan limit phase")
        (suite.require-events 1234 4 "events before a plan failure")))
    (script! false 0 (& body))
    (let
      [failure (fails (& branch) (plan.v1-limits) always)]
      (match failure.error
        [(Cancelled) unit]
        [_ (io.panic "cancelled checkout error")])
      (stopped-in (& failure) 4 "cancelled checkout phase")
      (suite.require-events 1234 4 "events before cancellation"))))

;; Remote text and credentials never reach a coordinator error.
(define (faults) : unit
  (match (http.fault (gh.GitHttpRemoteFailed "fatal: token=secret"))
    [(Remote) unit]
    [_ (io.panic "HTTP remote failure")])
  (match (http.fault (gh.GitHttpAuthentication (gh.GitHttpDiscovery) 401))
    [(Transport (Authentication)) unit]
    [_ (io.panic "HTTP authentication failure")])
  (match (ssh_session.fault (gs.GitSshRemoteFailed "fatal: secret"))
    [(Remote) unit]
    [_ (io.panic "SSH remote failure")])
  (match (ssh_session.fault (gs.GitSshExitSignal "KILL"))
    [(Transport (ExitStatus)) unit]
    [_ (io.panic "SSH exit failure")]))

(define (run) : i64
  (for [kind (iterator.range 0 3)]
    (agree false kind)
    (agree true kind))
  (failures)
  (faults)
  42)