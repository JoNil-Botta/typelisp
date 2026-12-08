;; git_ssh_transport_tests.tl - The #7074 fetch session over one scripted SSH
;; exec channel (#7080): real upload-pack v2 and v0 captures through the
;; authenticated `stdlib.ssh_exec` engine and a sealed scripted peer, in small
;; SSH data and transport read splits, with env refusal on the same channel,
;; every channel and Git failure, bounded stderr and cancellation at every step.
(import stdlib.byte_buf as buf)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.ssh_wire_core as wire)
(import stdlib.net)
(import stdlib.net.ip)
(import stdlib.ssh_client as ssh)
(import stdlib.ssh_key_login as keys)
(import stdlib.ssh_private_key as private_key)
(cfg linux (import stdlib.net_linux as sockets))
(cfg windows (import stdlib.net_windows as sockets))
(import stdlib.ssh_session as sess)
(import stdlib.ssh_userauth_client as ua)
(import stdlib.tests.ssh_transport_api as tx)
(import stdlib.tests.ssh_userauth_client_api as ux)
(import stdlib.tests.ssh_exec_api as xa)
(import git_protocol_core as proto)
(import git_ssh_remote_core as remote)
(import git_ssh_transport_core as gs)
(import git_http_transport_tests as gh)

;; --- scenario ----------------------------------------------------------------
;; The peer answers CHANNEL_OPEN, env and exec, then writes `st-out-0` and
;; `st-err`; `st-out-1` and `st-out-2` follow once the client wrote `st-at-1`
;; and `st-at-2` stdin bytes. Data packets carry at most `st-split` bytes and
;; respect the client's window. After the last part and the client's EOF the
;; peer ends as `st-end` says: 0 exit-status `st-code`, 1 exit-signal, 2 no
;; exit record, 3 transport disconnect, 4 silence, 5 no exec reply, 6 a late
;; second exec reply, 7 an undecodable packet; each closing end is followed
;; by EOF and CLOSE.
(define st-open-refuse : bool
  false)
(define st-env-refuse : bool
  false)
(define st-exec-refuse : i64
  0)
(define st-out-0 : String
  "")
(define st-out-1 : String
  "")
(define st-out-2 : String
  "")
(define st-at-1 : i64
  0)
(define st-at-2 : i64
  0)
(define st-err : String
  "")
(define st-split : i64
  512)
(define st-read : i64
  4096)
(define st-end : i64
  0)
(define st-code : i64
  0)
(define st-window : i64
  4096)
(define st-budget : i64
  1073741824)
(define st-interrupt-at : i64
  0)
(define st-interrupt : i64
  0)

;; Peer state of the current channel.
(define st-channel : i64
  0)
(define st-credit : i64
  0)
(define st-stdin : String
  "")
(define st-parts : i64
  0)
(define st-pending-out : String
  "")
(define st-pending-err : String
  "")
(define st-running : bool
  false)
(define st-client-eof : bool
  false)
(define st-client-close : bool
  false)
(define st-peer-close : bool
  false)
(define st-ended : bool
  false)

;; Record of the run.
(define st-envs : i64
  0)
(define st-execs : i64
  0)
(define st-closes : i64
  0)
(define st-steps : i64
  0)
(define st-controls : i64
  0)
(define st-now : i64
  1)
(define st-pack : String
  "")
(define st-progress : i64
  0)
(define st-shallow : i64
  0)
(define st-refs : i64
  0)
(define st-chosen : String
  "")
(define st-stderr-out : String
  "")
(define st-sent-1 : String
  "")
(define st-eof-1 : bool
  false)
(define st-command : String
  "git-upload-pack 'repo'")

;: The v0/v1 advertisement upload-pack writes over SSH: the smart-HTTP
;: capture without its `# service` header and flush.
(define (st-legacy-refs) : String
  (string.substring
    (& gh.gh-v0-refs)
    34
    (- (string.string-length (& gh.gh-v0-refs)) 34)))

(define (st-reset! [split : i64] [read : i64]) : unit
  (set! st-open-refuse false)
  (set! st-env-refuse false)
  (set! st-exec-refuse 0)
  (set! st-out-0 "")
  (set! st-out-1 "")
  (set! st-out-2 "")
  (set! st-at-1 0)
  (set! st-at-2 0)
  (set! st-err "")
  (set! st-split split)
  (set! st-read read)
  (set! st-end 0)
  (set! st-code 0)
  (set! st-window 4096)
  (set! st-budget 1073741824)
  (set! st-interrupt-at 0)
  (set! st-interrupt 0)
  (set! st-channel 0)
  (set! st-envs 0)
  (set! st-execs 0)
  (set! st-closes 0)
  (set! st-steps 0)
  (set! st-controls 0)
  (set! st-now 1)
  (set! st-pack "")
  (set! st-progress 0)
  (set! st-shallow 0)
  (set! st-refs 0)
  (set! st-chosen "")
  (set! st-stderr-out "")
  (set! st-sent-1 "")
  (set! st-eof-1 false))

;: A v2 fetch: advertisement, then the fetch result after the request.
(define (st-v2-script [split : i64] [read : i64]) : unit
  (st-reset! split read)
  (set! st-out-0 (string.copy (& gh.gh-v2-refs)))
  (set! st-at-1 (string.string-length (& gh.gh-v2-request)))
  (set! st-out-1 (string.copy (& gh.gh-v2-fetch))))

;: A v0 fetch: advertisement, then the fetch result after `done`.
(define (st-v0-script [split : i64] [read : i64]) : unit
  (st-reset! split read)
  (set! st-out-0 (st-legacy-refs))
  (set! st-at-1 (string.string-length (& gh.gh-v0-request)))
  (set! st-out-1 (string.copy (& gh.gh-v0-fetch))))

;: A v2 ls-refs session: advertisement, ls-refs result, fetch result.
(define (st-ls-script [split : i64] [read : i64]) : unit
  (st-reset! split read)
  (set! st-out-0 (string.copy (& gh.gh-v2-refs)))
  (set! st-at-1 (string.string-length (& gh.gh-ls-request)))
  (set! st-out-1 (string.copy (& gh.gh-ls-refs)))
  (set!
    st-at-2
    (+
      (string.string-length (& gh.gh-ls-request))
      (string.string-length (& gh.gh-v2-request))))
  (set! st-out-2 (string.copy (& gh.gh-v2-fetch))))

;: A fetch whose channel refuses the env request.
(define (st-env-refused-script [v2 : bool]) : unit
  (if v2
    (st-v2-script 7 13)
    (st-v0-script 7 13))
  (set! st-env-refuse true))

;; --- scripted peer -----------------------------------------------------------
(define (st-bytes [text : (& text str)]) : buf.ByteBuf
  (buf.from-bytes (buf.str-as-bytes text)))

(define (st-same? [got : (& buf.ByteBuf)] [want : buf.ByteBuf]) : bool
  (let
    [left : String (buf.bytes-to-string (buf.as-bytes got))]
    [right : String (buf.bytes-to-string (buf.as-bytes (& want)))]
    (string.eq (& left) (& right))))

(define (st-send! [p : (&mut tx.Peer)] [message : buf.ByteBuf]) : unit
  (tx.peer-send-bytes! p (buf.as-bytes (& message))))

(define (st-exec-request) : buf.ByteBuf
  (xa.text
    (wire.push-byte (xa.text (xa.head 98 7) "exec") 1)
    (string.copy (& st-command))))

(define (st-close! [p : (&mut tx.Peer)]) : unit
  (unless st-peer-close (set! st-peer-close true) (st-send! p (xa.head 97 0))))

(define (st-queue-part! [part : i64]) : unit
  (set! st-parts part)
  (set!
    st-pending-out
    (str_cat.str-cat
      (string.copy (& st-pending-out))
      (cond
        [(= part 1) (string.copy (& st-out-0))]
        [(= part 2) (string.copy (& st-out-1))]
        [else (string.copy (& st-out-2))]))))

(define (st-open! [p : (&mut tx.Peer)]) : unit
  (set! st-channel (+ st-channel 1))
  (set! st-credit st-window)
  (set! st-stdin "")
  (set! st-parts 0)
  (set! st-pending-out "")
  (set! st-pending-err "")
  (set! st-running false)
  (set! st-client-eof false)
  (set! st-client-close false)
  (set! st-peer-close false)
  (set! st-ended false)
  (if st-open-refuse
    (begin
      (set! st-peer-close true)
      (st-send!
        p
        (xa.text (xa.text (wire.push-uint32 (xa.head 92 0) 2) "refused") "")))
    (st-send! p (xa.confirm 65536 512))))

(define (st-request! [p : (&mut tx.Peer)] [message : (& buf.ByteBuf)]) : unit
  (cond
    [(st-same? message (xa.env-request))
      (set! st-envs (+ st-envs 1))
      (st-send!
        p
        (xa.head
          (if st-env-refuse
            100
            99)
          0))]
    [(st-same? message (st-exec-request))
      (set! st-execs (+ st-execs 1))
      (cond
        [(= st-end 5) unit]
        [(= st-exec-refuse st-channel) (st-send! p (xa.head 100 0))]
        [else
          (st-send! p (xa.head 99 0))
          (when (= st-end 6) (st-send! p (xa.head 99 0)))
          (set! st-running true)
          (set! st-pending-err (string.copy (& st-err)))
          (st-queue-part! 1)])]
    [else (io.panic "unexpected channel request")]))

(define (st-stdin! [message : (& buf.ByteBuf)]) : unit
  (let
    [count : i64 (wire.read-be (buf.as-bytes message) 5 4)]
    [data : String
      (buf.bytes-to-string
        (buf.bytes-slice-view (buf.as-bytes message) 9 count))]
    (set! st-stdin (str_cat.str-cat (string.copy (& st-stdin)) data))
    (let
      [have : i64 (string.string-length (& st-stdin))]
      (when
        (and (= st-parts 1) (> st-at-1 0) (>= have st-at-1))
        (st-queue-part! 2))
      (when
        (and (= st-parts 2) (> st-at-2 0) (>= have st-at-2))
        (st-queue-part! 3)))))

(define (st-client! [p : (&mut tx.Peer)] [message : buf.ByteBuf]) : unit
  (let
    [kind : i64 (tx.first-byte (& message))]
    (cond
      [(= kind 90) (st-open! p)]
      [(= kind 93)
        (set!
          st-credit
          (+ st-credit (wire.read-be (buf.as-bytes (& message)) 5 4)))]
      [(= kind 94) (st-stdin! (& message))]
      [(= kind 96) (set! st-client-eof true)]
      [(= kind 97)
        (set! st-client-close true)
        (st-close! p)]
      [(= kind 98) (st-request! p (& message))]
      [else (io.panic "unexpected client packet")])))

(define (st-min [a : i64] [b : i64]) : i64
  (if (< a b)
    a
    b))

;: Take up to the window and split from `text` into one data packet.
(define (st-chunk [text : (& text str)]) : i64
  (st-min (string.string-length text) (st-min st-split st-credit)))

(define (st-flush! [p : (&mut tx.Peer)]) : unit
  (while (and
    (not st-peer-close)
    (> st-credit 0)
    (or
      (> (string.string-length (& st-pending-err)) 0)
      (> (string.string-length (& st-pending-out)) 0)))
    (let
      [n : i64 (st-chunk (& st-pending-err))]
      (when
        (> n 0)
        (st-send! p (xa.stderr (string.substring (& st-pending-err) 0 n)))
        (set! st-credit (- st-credit n))
        (set!
          st-pending-err
          (string.substring
            (& st-pending-err)
            n
            (- (string.string-length (& st-pending-err)) n)))))
    (let
      [n : i64 (st-chunk (& st-pending-out))]
      (when
        (> n 0)
        (st-send!
          p
          (xa.data-bytes
            (& (st-bytes (& (string.substring (& st-pending-out) 0 n))))))
        (set! st-credit (- st-credit n))
        (set!
          st-pending-out
          (string.substring
            (& st-pending-out)
            n
            (- (string.string-length (& st-pending-out)) n)))))))

(define (st-last-part) : i64
  (cond [(> st-at-2 0) 3] [(> st-at-1 0) 2] [else 1]))

(define (st-finish! [p : (&mut tx.Peer)]) : unit
  (when
    (and
      st-running
      (not st-ended)
      (not st-peer-close)
      (= st-parts (st-last-part))
      (= (string.string-length (& st-pending-out)) 0)
      (= (string.string-length (& st-pending-err)) 0)
      st-client-eof)
    (set! st-ended true)
    (cond
      [(= st-end 0) (st-send! p (xa.exit-status st-code))]
      [(= st-end 1) (st-send! p (xa.exit-signal))]
      [else unit])
    (cond
      [(= st-end 3) (tx.peer-send! p "01000000020000000362796500000000")]
      [(= st-end 4) unit]
      [(= st-end 7)
        (st-send! p (xa.text (wire.push-uint32 (xa.head 95 0) 2) "x"))]
      [else
        (st-send! p (xa.head 96 0))
        (st-close! p)])))

;: Answer every client packet, write what the window allows, end when due.
(define (st-serve! [p : (&mut tx.Peer)]) : unit
  (while (< tx.sink-pos tx.sink-len)
    (st-client! p (tx.client-sealed p)))
  (st-flush! p)
  (st-finish! p)
  (tx.release!))

;; --- driver ------------------------------------------------------------------
(define (st-connection [p : (&mut tx.Peer)]) : ua.Connection
  (let
    [c (xa.signed-in p)]
    (tx.peer-send! p (ux.success-hex))
    (tx.release!)
    (xa.connected c)))

(define (st-limits) : gs.GitSshLimits
  (gs.GitSshLimits
    (sess.Limits
      st-window
      (st-min 1000 st-window)
      16384
      16384
      16384
      0
      0
      0
      4096
      1024
      (/ st-window 2)
      st-budget
      100000
      1024
      100
      10
      1000000)
    256
    64))

(define (st-control) : gs.GitSshControl
  (set! st-controls (+ st-controls 1))
  (cond
    [(!= st-controls st-interrupt-at) (gs.GitSshContinue)]
    [(= st-interrupt 2) (gs.GitSshTimeout)]
    [else (gs.GitSshCancel)]))

(define (st-error-name [error : (& error gs.GitSshError)]) : String
  (match error
    [(GitSshInvalidLimits) "InvalidLimits"]
    [(GitSshInvalidRequest) "InvalidRequest"]
    [(GitSshStartRefused) "StartRefused"]
    [(GitSshOpenRefused code)
      (str_cat.str-cat "OpenRefused:" (gh.gh-decimal code))]
    [(GitSshExecRefused) "ExecRefused"]
    [(GitSshChannelProtocol) "ChannelProtocol"]
    [(GitSshDisconnected) "Disconnected"]
    [(GitSshTimedOut) "TimedOut"]
    [(GitSshCancelled) "Cancelled"]
    [(GitSshResourceLimit) "ResourceLimit"]
    [(GitSshMalformedAdvertisement error)
      (str_cat.str-cat "MalformedAdvertisement:" (gh.gh-protocol-name error))]
    [(GitSshProtocol error)
      (str_cat.str-cat "Protocol:" (gh.gh-protocol-name error))]
    [(GitSshRemoteFailed text) (str_cat.str-cat "Remote:" (string.copy text))]
    [(GitSshExitStatus code)
      (str_cat.str-cat "ExitStatus:" (gh.gh-decimal code))]
    [(GitSshExitSignal name) (str_cat.str-cat "ExitSignal:" (string.copy name))]
    [(GitSshMissingExitStatus) "MissingExitStatus"]))

;: Choose the id of `refs/heads/main` from listed refs.
(define (st-record-refs [refs : (& refs (__tl_dyn-array proto.GitLsRef))]) : unit
  (for [index (iterator.range 0 (array-length refs))]
    (set! st-refs (+ st-refs 1))
    (match (& (array-ref refs index))
      [(Ref ref)
        (when
          (string.eq (& ref.name) "refs/heads/main")
          (set! st-chosen (string.copy (& ref.id.hex))))]
      [(Unborn _ _) unit])))

;: Close a finished connection's peer and record its channel's stdin.
(define (st-retire [p : tx.Peer]) : unit
  (set! st-sent-1 (string.copy (& st-stdin)))
  (set! st-eof-1 st-client-eof)
  (set! st-closes (+ st-closes tx.closes))
  (tx.close-peer p))

;: Drive a fetch to its end. The result names the facts or the error.
(define (st-drive [step : gs.GitSshStep] [p : tx.Peer]) : String
  (set! st-steps (+ st-steps 1))
  (gh.gh-require (< st-steps 20000) "the fetch makes progress")
  (match step
    [(GitSshAdvance t) (st-drive (gs.git-ssh-step t (st-control) st-now) p)]
    [(GitSshWait _ _ t)
      (st-serve! (&mut p))
      (set! st-now (+ st-now 1))
      (st-drive (gs.git-ssh-step t (st-control) st-now) p)]
    [(GitSshNeedKexInit t)
      (gs.git-ssh-abandon t)
      (st-retire p)
      "NeedKexInit"]
    [(GitSshNeedKexReply t)
      (gs.git-ssh-abandon t)
      (st-retire p)
      "NeedKexReply"]
    [(GitSshPack bytes t)
      (set! st-pack (str_cat.str-cat (string.copy (& st-pack)) bytes))
      (st-drive (gs.git-ssh-step t (st-control) st-now) p)]
    [(GitSshProgress _ t)
      (set! st-progress (+ st-progress 1))
      (st-drive (gs.git-ssh-step t (st-control) st-now) p)]
    [(GitSshShallow id t)
      (gh.gh-require (string.eq (& id.hex) (& gh.gh-want)) "shallow boundary")
      (set! st-shallow (+ st-shallow 1))
      (st-drive (gs.git-ssh-step t (st-control) st-now) p)]
    [(GitSshRefs refs t)
      (st-record-refs (& refs))
      (st-drive (gs.git-ssh-step t (st-control) st-now) p)]
    [(GitSshNeedWants t)
      (let
        [wants : (__tl_dyn-array String) (__tl_make-array String 0)]
        (__tl_array-push! wants (string.copy (& st-chosen)))
        (st-drive (gs.git-ssh-want t wants) p))]
    [(GitSshComplete facts)
      (st-retire p)
      (gh.gh-facts-name (& facts))]
    [(GitSshFailed error text)
      (st-retire p)
      (set! st-stderr-out text)
      (st-error-name (& error))]))

(define (st-request) : remote.GitSshUploadPackRequest
  (match (remote.git-ssh-upload-pack-request "git@example.test:repo")
    [(Ok request)
      (gh.gh-require
        (string.eq (& request.command) (& st-command))
        "the #7228 command for the fixture remote")
      request]
    [(Err _) (io.panic "fixture remote")]))

(define (st-run [session : proto.GitSession]) : String
  (tx.reset! st-read 4096)
  (let
    [p (tx.new-peer)]
    [conn (st-connection (&mut p))]
    (st-drive (gs.git-ssh-start conn (st-request) session (st-limits) st-now) p)))

(define (st-fetch) : String
  (st-run
    (proto.git-session-new
      (gh.gh-wants 1)
      (proto.GitFetchOptions true true false)
      (proto.git-protocol-default-limits))))

(define (st-fetch-ls) : String
  (let
    [prefixes : (__tl_dyn-array String) (__tl_make-array String 0)]
    (__tl_array-push! prefixes "HEAD")
    (__tl_array-push! prefixes "refs/heads/")
    (st-run
      (proto.git-session-new-ls-refs
        (proto.GitLsRefsOptions prefixes true 65536)
        (proto.GitFetchOptions true true false)
        (proto.git-protocol-default-limits)))))

(define (st-is [actual : String] [expected : String] [message : String]) : unit
  (gh.gh-require
    (string.eq (& actual) (& expected))
    (str_cat.str-cat message ": got " actual ", want " expected)))

;: Check the exchange of a successful fetch: requests, EOF, pack, shallow
;: boundary, progress, one exec on one channel and one transport close.
(define (st-check-fetch [v2 : bool] [label : String]) : unit
  (st-is
    (string.copy (& st-sent-1))
    (if v2
      (string.copy (& gh.gh-v2-request))
      (string.copy (& gh.gh-v0-request)))
    (str_cat.str-cat label " request bytes"))
  (gh.gh-require st-eof-1 (str_cat.str-cat label " EOF after the request"))
  (gh.gh-require
    (string.eq (& st-pack) (& gh.gh-pack))
    (str_cat.str-cat label " pack bytes"))
  (gh.gh-require (= st-shallow 1) (str_cat.str-cat label " shallow boundary"))
  (gh.gh-require (> st-progress 0) (str_cat.str-cat label " progress"))
  (gh.gh-require (= st-execs 1) (str_cat.str-cat label " one exec"))
  (gh.gh-require (= st-channel 1) (str_cat.str-cat label " one channel"))
  (gh.gh-require
    (= st-closes 1)
    (str_cat.str-cat label " one connection, closed once")))

;; --- tests -------------------------------------------------------------------
(test
  git-ssh-v2-fetch-in-every-split
  (for [split (iterator.range 1 8)]
    (st-v2-script split (+ 1 (* 13 (- split 1))))
    (st-is (st-fetch) "v2 deepen ofs-delta" "v2 outcome")
    (st-check-fetch true "v2")
    (gh.gh-require (= st-envs 1) "one env request"))
  (st-v2-script 512 4096)
  (st-is (st-fetch) "v2 deepen ofs-delta" "v2 outcome, whole packets")
  (st-check-fetch true "v2 whole"))

(test
  git-ssh-v0-advertisement-selects-legacy-despite-accepted-env
  (for [split (iterator.range 1 8)]
    (st-v0-script split (+ 1 (* 11 (- split 1))))
    (st-is (st-fetch) "v0 deepen ofs-delta" "v0 outcome")
    (st-check-fetch false "v0")
    (gh.gh-require (= st-envs 1) "env accepted, legacy advertised")))

(test
  git-ssh-ls-refs-then-fetch-on-one-channel
  (for [split (iterator.range 1 4)]
    (st-ls-script split split)
    (st-is (st-fetch-ls) "v2 deepen ofs-delta" "ls-refs outcome")
    (gh.gh-require (= st-refs 2) "two listed refs")
    (st-is
      (string.copy (& st-sent-1))
      (str_cat.str-cat
        (string.copy (& gh.gh-ls-request))
        (string.copy (& gh.gh-v2-request)))
      "ls-refs and fetch on one stdin")
    (gh.gh-require (= st-execs 1) "one exec")))

(test
  git-ssh-env-refusal-continues-on-the-same-channel
  (st-env-refused-script false)
  (st-is (st-fetch) "v0 deepen ofs-delta" "env refused, legacy advertised")
  (st-check-fetch false "env refused")
  (gh.gh-require (= st-envs 1) "one env request")
  (st-env-refused-script true)
  (st-is (st-fetch) "v2 deepen ofs-delta" "env refused, v2 advertised")
  (st-check-fetch true "env refused v2"))

(test
  git-ssh-env-refusal-then-exec-refusal-is-terminal
  (st-v0-script 512 4096)
  (set! st-env-refuse true)
  (set! st-exec-refuse 1)
  (st-is (st-fetch) "ExecRefused" "exec refused after env refusal")
  (gh.gh-require (= st-execs 1) "exec on the same channel")
  (gh.gh-require (= st-channel 1) "one channel")
  (gh.gh-require (= st-closes 1) "one connection, closed once"))

(test
  git-ssh-channel-failures-are-distinct
  (st-v2-script 512 4096)
  (set! st-open-refuse true)
  (st-is (st-fetch) "OpenRefused:2" "open refused")
  (st-v2-script 512 4096)
  (set! st-exec-refuse 1)
  (st-is (st-fetch) "ExecRefused" "exec refused")
  (gh.gh-require (= st-channel 1) "one channel after an exec refusal")
  (st-v2-script 512 4096)
  (set! st-end 3)
  (st-is (st-fetch) "Disconnected" "transport disconnect")
  (st-v2-script 512 4096)
  (set! st-end 5)
  (st-is (st-fetch) "TimedOut" "no exec reply")
  (st-v2-script 512 4096)
  (set! st-end 6)
  (st-is (st-fetch) "ChannelProtocol" "late exec reply")
  (st-v2-script 512 4096)
  (set! st-end 7)
  (st-is (st-fetch) "ChannelProtocol" "undecodable packet")
  (st-v2-script 512 4096)
  (set! st-budget 64)
  (st-is (st-fetch) "ResourceLimit" "byte budget")
  (gh.gh-require (= st-channel 1) "one channel after a failure"))

(test
  git-ssh-exit-records-decide-success
  (st-v2-script 512 4096)
  (set! st-code 128)
  (st-is (st-fetch) "ExitStatus:128" "nonzero exit after a complete pack")
  (st-v2-script 512 4096)
  (set! st-end 1)
  (st-is (st-fetch) "ExitSignal:KILL" "exit signal")
  (st-v2-script 512 4096)
  (set! st-end 2)
  (st-is (st-fetch) "MissingExitStatus" "no exit record"))

(define st-git-failures : i64
  6)

;: A v2 script whose upload-pack output fails at Git level as `case` says;
;: the expected outcome.
(define (st-git-failure-script [case : i64]) : String
  (st-v2-script 512 4096)
  (cond
    [(= case 0)
      (set! st-out-0 (str_cat.str-cat (gh.gh-pkt "garbage\n") "0000"))
      "MalformedAdvertisement:MalformedAdvertisement"]
    [(= case 1)
      (set! st-out-0 (string.copy (& gh.gh-v0-refs)))
      "MalformedAdvertisement:MalformedAdvertisement"]
    [(= case 2)
      (set! st-out-0 (gh.gh-pkt "ERR access denied\n"))
      "Remote:access denied"]
    [(= case 3)
      (set! st-out-1 "zzzz")
      "Protocol:InvalidLengthHex"]
    [(= case 4)
      (set!
        st-out-1
        (string.substring
          (& gh.gh-v2-fetch)
          0
          (- (string.string-length (& gh.gh-v2-fetch)) 9)))
      "Protocol:TruncatedPacket"]
    [else
      (set!
        st-out-0
        (str_cat.str-cat (string.copy (& gh.gh-v2-refs)) (gh.gh-pkt "early\n")))
      "Protocol:TrailingBytes"]))

(test
  git-ssh-git-failures-are-distinct
  (for [case (iterator.range 0 st-git-failures)]
    (let
      [expected : String (st-git-failure-script case)]
      (st-is
        (st-fetch)
        expected
        (str_cat.str-cat "Git failure " (gh.gh-decimal case))))))

(test
  git-ssh-stderr-is-drained-bounded-and-sanitized
  (st-v2-script 512 4096)
  (set! st-window 1024)
  (let
    [flood : String (str_cat.str-cat (gh.gh-byte 27) "[31mfatal: no\n")]
    (for [_ (iterator.range 0 10)]
      (set!
        flood
        (str_cat.str-cat (string.copy (& flood)) (string.copy (& flood)))))
    (set! st-err flood))
  (st-is (st-fetch) "v2 deepen ofs-delta" "stderr flood under a small window")
  (st-v2-script 512 4096)
  (set! st-window 1024)
  (set! st-code 2)
  (let
    [flood : String (str_cat.str-cat (gh.gh-byte 27) "[31mfatal: no\n")]
    (for [_ (iterator.range 0 8)]
      (set!
        flood
        (str_cat.str-cat (string.copy (& flood)) (string.copy (& flood)))))
    (set! st-err flood))
  (st-is (st-fetch) "ExitStatus:2" "failure with stderr")
  (gh.gh-require
    (<= (string.string-length (& st-stderr-out)) 64)
    "stderr bounded")
  (gh.gh-require
    (proto.git-protocol-starts-with? (& st-stderr-out) "?[31mfatal: no ?[31m")
    (str_cat.str-cat "stderr sanitized: " (string.copy (& st-stderr-out)))))

(test
  git-ssh-cancellation-at-every-step
  (st-v2-script 64 64)
  (st-is (st-fetch) "v2 deepen ofs-delta" "uninterrupted run")
  (let
    [total : i64 st-controls]
    (for [at (iterator.range 1 (+ total 1))]
      (for [kind (iterator.range 1 3)]
        (st-v2-script 64 64)
        (set! st-interrupt-at at)
        (set! st-interrupt kind)
        (st-is
          (st-fetch)
          (if (= kind 1)
            "Cancelled"
            "TimedOut")
          (str_cat.str-cat "interrupted at " (gh.gh-decimal at)))
        (gh.gh-require (= st-closes 1) "closed once")
        (gh.gh-require (<= st-channel 1) "at most one channel after a stop")))))

(test
  git-ssh-request-and-limits-are-checked
  (st-v2-script 512 4096)
  (tx.reset! st-read 4096)
  (let
    [p (tx.new-peer)]
    [conn (st-connection (&mut p))]
    [request (st-request)]
    (set! request.command "git-upload-pack 'other'")
    (st-is
      (st-drive
        (gs.git-ssh-start
          conn
          request
          (proto.git-session-new
            (gh.gh-wants 1)
            (proto.GitFetchOptions true true false)
            (proto.git-protocol-default-limits))
          (st-limits)
          st-now)
        p)
      "InvalidRequest"
      "a command that is not the remote's")
    (gh.gh-require (= st-execs 0) "nothing executed")))

;; --- remote dispatch ------------------------------------------------------------
;: The clear Ed25519 key fixture of the dispatch test.
(include-str st-clear-key "stdlib/tests/fixtures/openssh-private-key/clear.txt")

;: The parsed request for `text`.
(define (st-parsed [text : (& str)]) : remote.GitSshUploadPackRequest
  (match (remote.git-ssh-upload-pack-request text)
    [(Ok request) request]
    [(Err _) (io.panic "remote fixture")]))

;: Bind a listener on an ephemeral loopback port.
(define (st-listen) : net.TcpListener
  (match (net.socket-addr-v4 (ip.ipv4 127 0 0 1) 0)
    [(Address loopback)
      (match (net.tcp-listener-bind
        (sockets.adapter)
        loopback
        (net.default-limits))
        [(ListenerOk listener) listener]
        [(ListenerError _) (io.panic "loopback bind")])]
    [(AddressError _) (io.panic "loopback address")]))

;: Connect to a loopback port and adopt the stream as an SSH socket.
(define (st-socket [port : i64] [conf : (& ssh.Config)]) : ssh.Socket
  (match (net.socket-addr-v4 (ip.ipv4 127 0 0 1) port)
    [(Address peer)
      (match (net.tcp-stream-connect
        (sockets.adapter)
        peer
        (net.NetLimits (net.Deadline conf.deadline) net.never-canceled 1024))
        [(StreamOk stream) (ssh.socket stream conf)]
        [(StreamError _) (io.panic "loopback connect")])]
    [(AddressError _) (io.panic "loopback peer address")]))

;: The probe of the dispatch test.
(define (st-never) : bool
  false)

(test
  git-ssh-remote-endpoint-is-the-lookup-identity
  (let
    [scp (st-parsed "example.com:repo.git")]
    [e (gs.git-ssh-endpoint (& scp.remote) "git")]
    (gh.gh-require (string.eq (& e.user) "git") "login fallback user")
    (gh.gh-require (string.eq (& e.host) "example.com") "scp host")
    (gh.gh-require (= e.port 22) "default port"))
  (let
    [uri (st-parsed "ssh://alice@[::1]:2222/srv/repo.git")]
    [e (gs.git-ssh-endpoint (& uri.remote) "git")]
    (gh.gh-require (string.eq (& e.user) "alice") "remote user")
    (gh.gh-require (string.eq (& e.host) "::1") "bracket-free IPv6 host")
    (gh.gh-require
      (match (& e.kind)
        [(KnownHostsHostIpv6) true]
        [_ false])
      "IPv6 lookup kind")
    (gh.gh-require (= e.port 2222) "explicit port")))

(test
  git-ssh-remote-start-logs-in-through-ssh-client
  (with
    ([listener (st-listen) net.cleanup-tcp-listener])
    (let
      [port
        (match (net.tcp-listener-local-address! (&mut listener))
          [(Address local) (net.socket-addr-port local)]
          [(AddressError _) (io.panic "loopback port")])]
      [text
        (str_cat.str-cat
          "ssh://alice@127.0.0.1:"
          (string.int->string port)
          "/repo.git")]
      [sources (array (buf.from-bytes (buf.str-as-bytes "")))]
      [conf (ssh.config (+ (ssh.now) 300) st-never)]
      [attempts (private_key.attempts 0)]
      (match (keys.unlock-key
        (buf.str-as-bytes (& st-clear-key))
        private_key.no-passphrase
        (&mut attempts)
        (& conf))
        [(Rejected _) (gh.gh-require false "clear key fixture")]
        [(UnlockedRsa other)
          (private_key.close-rsa-key other)
          (gh.gh-require false "clear key fixture is Ed25519")]
        [(Unlocked key)
          (with
            ([owned key private_key.close-key])
            (match (gs.git-ssh-remote-start
              (st-socket port (& conf))
              (st-parsed (& text))
              "git"
              (& sources)
              (&mut owned)
              (& conf)
              (proto.git-session-new
                (gh.gh-wants 1)
                (proto.GitFetchOptions true true false)
                (proto.git-protocol-default-limits))
              (st-limits))
              [(GitSshRemoteStarted pumped)
                (gs.git-ssh-close-pumped pumped)
                (gh.gh-require false "a silent peer started a fetch")]
              [(GitSshRemoteRefused why)
                (gh.gh-require
                  (match why
                    [(TimedOut) true]
                    [_ false])
                  "the silent peer's deadline from ssh_client")]))]))))