;; Native fake-tool coverage for the bounded probe runner. The program is its
;; own fake tool: a probe sets TYPELISP_PROBE_FIXTURE in the exact child
;; environment and `main` then behaves as the selected mode.
(import toolchain_profile_probe as probe)
(import stdlib.byte_buf)
(import stdlib.env)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(cfg (not windows) (import stdlib.process))
(import stdlib.string)
(import stdlib.str_cat)
(import stdlib.test)
(import stdlib.time)
(import stdlib.vector)
(import (vector.vector String) as svec)

(cfg
  windows
  (unsafe
    (extern (current-process) : i64 (:symbol "GetCurrentProcess"))))

(cfg
  windows
  (unsafe
    (extern (get-handle-count [process : i64] [count : (MutPtr i32)]) : i32 (:symbol "GetProcessHandleCount"))))

(define fixture-name : String
  "TYPELISP_PROBE_FIXTURE")
(define inherited-name : String
  "TYPELISP_PROBE_INHERITED")

(define (handle-count) : i64
  (cfg
    windows
    (unsafe
      (let
        [count : i32 0]
        (test.assert-true
          (!= (get-handle-count (current-process) (ptr-addr-of count)) 0)
          "count handles")
        (cast count : i64)))
    (string.string-length (& (fs.read-dir "/proc/self/fd")))))

;; ---- fake tool modes -------------------------------------------------------
(define (filled [byte : i64] [count : i64]) : String
  (let
    [buf : byte_buf.ByteBuf (byte_buf.with-capacity count)]
    (for [_i (iterator.range 0 count)]
      (set! buf (byte_buf.push buf (cast byte : u8))))
    (byte_buf.to-string buf)))

(define (out [text : (& str)]) : unit
  (io.stdout-write (byte_buf.str-as-bytes text)))

(define (report-env [name : (& str)]) : unit
  (out
    (&
      (str_cat.str-cat
        "env "
        name
        "="
        (if (env.var-exists? name)
          (env.var-value name)
          "absent")
        "\n"))))

(define (mode-echo) : i64
  (out (& (str_cat.str-cat "argv0=" (io.arg 0) "\n")))
  (for [i (iterator.range 1 (io.arg-count))]
    (out (& (str_cat.str-cat "arg=" (io.arg i) "\n"))))
  (report-env "PATH")
  (report-env "HOME")
  (report-env (& inherited-name))
  (report-env "LC_ALL")
  (report-env (& fixture-name))
  (out "stdin=")
  (while (not (io.stdin-eof?))
    (let
      [chunk : byte_buf.ByteBuf (io.read-stdin-bytes 4096)]
      (io.stdout-write (byte_buf.as-bytes (& chunk)))))
  (out "\n")
  0)

(define (mode-flood [stderr? : bool]) : i64
  (let
    [chunk : String (filled 121 65536)]
    (while true
      (if stderr?
        (io.stderr-write (byte_buf.str-as-bytes (& chunk)))
        (io.stdout-write (byte_buf.str-as-bytes (& chunk))))))
  0)

(define (mode-exact [count : i64]) : i64
  (out (& (filled 120 count)))
  0)

(define (byte-text [values : (& (Slice i64))]) : String
  (let
    [buf : byte_buf.ByteBuf (byte_buf.new)]
    (for [i (iterator.range 0 (length values))]
      (set! buf (byte_buf.push buf (cast (array-ref values i) : u8))))
    (byte_buf.to-string buf)))

;; NUL, non-UTF-8 and response-file-looking bytes.
(define (binary-payload) : String
  (let
    [values : (Array i64 12) (array 0 255 254 10 64 97 114 103 115 46 114 0)]
    (byte-text (& values))))

(define (mode-binary) : i64
  (out (& (binary-payload)))
  (io.stderr-write (byte_buf.str-as-bytes "@response.rsp"))
  0)

(define (mode-sleep) : i64
  (let
    [_slept : time.ResultTimeUnit (time.sleep-ms 60000)]
    0))

;; Flip one byte of the file at `path` in place: same inode, same length.
(define (flip-in-place [path : (& str)]) : bool
  (let
    [bytes : byte_buf.ByteBuf (io.read-file (string.copy path))]
    [middle : i64 (/ (byte_buf.len (& bytes)) 2)]
    [flipped : u8
      (cast (bit-xor (cast (byte_buf.ref (& bytes) middle) : i64) 255) : u8)]
    (set! bytes (byte_buf.set! bytes middle flipped))
    (match (io.try-write-file path (byte_buf.as-bytes (& bytes)))
      [(OkIoUnit) true]
      [(ErrIoUnit _) false])))

;; Rewrite this running image's selected path in place. The probe runs a
;; sealed snapshot, so on Linux the write succeeds without `ETXTBSY`; on
;; Windows the pinned handle denies it.
(define (mode-mutate) : i64
  (if (flip-in-place (& (io.arg 1)))
    0
    3))

;; Replace this running image's selected path with a prepared sibling.
(define (mode-replace) : i64
  (if (= (fs.rename-status (& (io.arg 1)) (& (io.arg 2))) 0)
    0
    3))

(define (fixture-main [mode : (& str)]) : i64
  (cond
    [(string.eq mode "echo") (mode-echo)]
    [(string.eq mode "flood-stdout") (mode-flood false)]
    [(string.eq mode "flood-stderr") (mode-flood true)]
    [(string.eq mode "exact") (mode-exact (string.>int (& (io.arg 1))))]
    [(string.eq mode "binary") (mode-binary)]
    [(string.eq mode "sleep") (mode-sleep)]
    [(string.eq mode "exit") 7]
    [(string.eq mode "replace") (mode-replace)]
    [(string.eq mode "mutate") (mode-mutate)]
    [else 99]))

;; ---- parent checks ---------------------------------------------------------
(define (strings [items : (& (Slice String))]) : svec.Vec
  (let
    [v : svec.Vec (svec.new)]
    (for [i (iterator.range 0 (length items))]
      (svec.push-ref! (&mut v) (string.copy (& (array-ref items i)))))
    v))

(define (self-path) : String
  (let
    [arg : String (io.arg 0)]
    [absolute : String
      (if (fs.path-absolute? (& arg))
        arg
        (fs.path-join (& (fs.current-dir)) (& arg)))]
    (cfg
      windows
      (if (io.file-exists? (string.copy (& absolute)))
        absolute
        (str_cat.str-cat absolute ".exe"))
      absolute)))

(define (scratch-dir) : String
  (str_cat.str-cat (self-path) ".probe-scratch"))

(define (fixture-names) : svec.Vec
  (let
    [names : (Array String 1) (array "TYPELISP_PROBE_FIXTURE")]
    (strings (& names))))

;; Open a session; the caller releases it with `probe.cleanup-probe-session`.
(define (open [executable : (& str)] [limits : probe.ProbeLimits]) : probe.ProbeSession
  (match (probe.open-session
    (probe.setup-discovery-authority)
    executable
    (& (scratch-dir))
    limits
    (fixture-names))
    [(OkProbeSession session) session]
    [(ErrProbeSession failure)
      (io.panic (& (probe.failure-message (& failure))))]))

(define (mode-request [mode : (& str)] [argv : svec.Vec] [stdin : String]) : probe.ProbeRequest
  (let
    [names : (Array String 2) (array "LC_ALL" "TYPELISP_PROBE_FIXTURE")]
    [values : (Array String 2) (array "C" (string.copy mode))]
    (probe.request argv (strings (& names)) (strings (& values)) stdin)))

(define (no-args) : svec.Vec
  (svec.new))

(define (one-arg [value : (& str)]) : svec.Vec
  (let
    [v : svec.Vec (svec.new)]
    (svec.push-ref! (&mut v) (string.copy value))
    v))

(define (result-kind [result : (& probe.ProbeResult)]) : String
  (match result
    [(ProbeOk _) "ok"]
    [(ProbeErr failure) (probe.failure-kind failure)]))

(define (expect-kind
  [result : (& probe.ProbeResult)]
  [kind : (& str)]
  [label : (& str)]) : unit
  (test.assert-true
    (string.eq (& (result-kind result)) kind)
    (str_cat.str-cat label ": got " (result-kind result))))

(define (check-echo [session : (&mut probe.ProbeSession)] [exe : (& str)]) : unit
  (let
    [argv : (Array String 3) (array "plain" "two words" "@file.rsp")]
    [result : probe.ProbeResult
      (probe.run
        session
        (& (mode-request "echo" (strings (& argv)) "stdin bytes")))]
    [expected : String
      (str_cat.str-cat
        "argv0="
        exe
        "\narg=plain\narg=two words\narg=@file.rsp\n"
        "env PATH=absent\nenv HOME=absent\nenv TYPELISP_PROBE_INHERITED=absent\n"
        "env LC_ALL=C\nenv TYPELISP_PROBE_FIXTURE=echo\nstdin=stdin bytes\n")]
    (match result
      [(ProbeOk transcript)
        (test.assert-true
          (string.eq (& (byte_buf.to-string transcript.stdout)) (& expected))
          "exact argv[0], argv, environment and stdin")
        (test.assert-true (= transcript.stderr-observed 0) "empty stderr")]
      [(ProbeErr failure)
        (io.panic
          (& (str_cat.str-cat "echo: " (probe.failure-message (& failure)))))])))

(define (check-timeout [exe : (& str)]) : unit
  (let
    [limits : probe.ProbeLimits (probe.default-limits)]
    (set! limits.timeout-ms 300)
    (with
      ([session (open exe limits) probe.cleanup-probe-session])
      (let
        [before : i64 (time.ms-or (time.monotonic-ms) -1)]
        [result : probe.ProbeResult
          (probe.run (&mut session) (& (mode-request "sleep" (no-args) "")))]
        (expect-kind (& result) "timeout" "deadline")
        (test.assert-true
          (< (- (time.ms-or (time.monotonic-ms) -1) before) 20000)
          "the deadline terminated the tree")))))

(define (check-flood [exe : (& str)] [mode : (& str)]) : unit
  (let
    [limits : probe.ProbeLimits (probe.default-limits)]
    (set! limits.stdout-bytes 4096)
    (set! limits.stderr-bytes 4096)
    (with
      ([session (open exe limits) probe.cleanup-probe-session])
      (match (probe.run (&mut session) (& (mode-request mode (no-args) "")))
        [(ProbeErr (ProbeOutputLimit transcript))
          (test.assert-true
            (<= (byte_buf.len (& transcript.stdout)) 4096)
            "stdout prefix within cap")
          (test.assert-true
            (<= (byte_buf.len (& transcript.stderr)) 4096)
            "stderr prefix within cap")
          (test.assert-true
            (or
              (> transcript.stdout-observed 4096)
              (> transcript.stderr-observed 4096))
            "observed length exceeds the cap")]
        [_
          (test.assert-true
            false
            (str_cat.str-cat mode ": unexpected probe result"))]))))

(define (check-exact-cap [exe : (& str)]) : unit
  (let
    [limits : probe.ProbeLimits (probe.default-limits)]
    (set! limits.stdout-bytes 1000)
    (with
      ([session (open exe limits) probe.cleanup-probe-session])
      (match (probe.run
        (&mut session)
        (& (mode-request "exact" (one-arg "1000") "")))
        [(ProbeOk transcript)
          (test.assert-true
            (and
              (= (byte_buf.len (& transcript.stdout)) 1000)
              (= transcript.stdout-observed 1000))
            "exactly the cap is retained")]
        [_
          (test.assert-true
            false
            (str_cat.str-cat "cap" ": unexpected probe result"))])
      (match (probe.run
        (&mut session)
        (& (mode-request "exact" (one-arg "1001") "")))
        [(ProbeErr (ProbeOutputLimit transcript))
          (test.assert-true
            (and
              (= (byte_buf.len (& transcript.stdout)) 1000)
              (= transcript.stdout-observed 1001))
            "cap + 1 keeps the cap prefix and the exact count")]
        [_
          (test.assert-true
            false
            (str_cat.str-cat "cap + 1" ": unexpected probe result"))]))))

(define (check-binary-and-status [session : (&mut probe.ProbeSession)]) : unit
  (match (probe.run session (& (mode-request "binary" (no-args) "")))
    [(ProbeOk transcript)
      (test.assert-true
        (string.eq
          (& (byte_buf.to-string transcript.stdout))
          (& (binary-payload)))
        "binary stdout bytes are preserved")
      (test.assert-true
        (string.eq (& (byte_buf.to-string transcript.stderr)) "@response.rsp")
        "response-looking stderr is data")]
    [_
      (test.assert-true
        false
        (str_cat.str-cat "binary" ": unexpected probe result"))])
  (match (probe.run session (& (mode-request "exit" (no-args) "")))
    [(ProbeErr (ProbeExitStatus transcript))
      (test.assert-true (= transcript.status 7) "nonzero status is typed")]
    [_
      (test.assert-true
        false
        (str_cat.str-cat "exit" ": unexpected probe result"))]))

(define (check-budget [exe : (& str)]) : unit
  (let
    [limits : probe.ProbeLimits (probe.default-limits)]
    (set! limits.probe-count 1)
    (with
      ([session (open exe limits) probe.cleanup-probe-session])
      (let
        [first : probe.ProbeResult
          (probe.run (&mut session) (& (mode-request "exit" (no-args) "")))]
        (expect-kind (& first) "exit-status" "first probe"))
      (let
        [second : probe.ProbeResult
          (probe.run (&mut session) (& (mode-request "exit" (no-args) "")))]
        (expect-kind (& second) "budget-exhausted" "probe count")))))

(define (child-path [name : (& str)]) : String
  (fs.path-join (& (scratch-dir)) name))

(define (copy-self [destination : (& str)]) : unit
  (let
    [image : byte_buf.ByteBuf (io.read-file (self-path))]
    (io.write-file destination (byte_buf.as-bytes (& image))))
  (cfg
    windows
    unit
    (match (process.output
      (process.command
        "/bin/chmod"
        (process.args-append
          (process.args-single "755")
          (process.args-single (string.copy destination)))))
      [(OkProcessOutput output)
        (test.assert-true (= output.status 0) "chmod fixture copy")]
      [(ErrProcessOutput _) (io.panic "chmod fixture copy")])))

(define (provenance-ok? [session : (& probe.ProbeSession)]) : bool
  (match (probe.finish session)
    [(OkProbeProvenance _) true]
    [(ErrProbeProvenance _) false]))

;; Run one probe from a fresh copy of this image at `name`, then remove it.
(define (check-copied-image [name : (& str)]) : unit
  (let
    [copy : String (child-path name)]
    (copy-self (& copy))
    (with
      ([session
          (open (& copy) (probe.default-limits))
          probe.cleanup-probe-session])
      (expect-kind
        (& (probe.run (&mut session) (& (mode-request "exit" (no-args) ""))))
        "exit-status"
        "copied image runs"))
    (fs.remove-file-status (& copy))
    unit))

(define (check-mutation-before-spawn) : unit
  (let
    [copy : String (child-path "mutated.exe")]
    (copy-self (& copy))
    (with
      ([session
          (open (& copy) (probe.default-limits))
          probe.cleanup-probe-session])
      (let
        [first : probe.ProbeResult
          (probe.run (&mut session) (& (mode-request "exit" (no-args) "")))]
        (expect-kind (& first) "exit-status" "copy runs"))
      (let
        [bytes : byte_buf.ByteBuf (io.read-file (string.copy (& copy)))]
        [written : bool false]
        (set! bytes (byte_buf.push bytes (cast 0 : u8)))
        (set!
          written
          (match (io.try-write-file (& copy) (byte_buf.as-bytes (& bytes)))
            [(OkIoUnit) true]
            [(ErrIoUnit _) false]))
        ;; The session's pinned handle denies writes on Windows.
        (test.assert-true
          (= written (cfg windows false true))
          "in-place growth is admitted only where the image is a copy"))
      (cfg
        windows
        (begin
          (expect-kind
            (&
              (probe.run (&mut session) (& (mode-request "exit" (no-args) ""))))
            "exit-status"
            "the pinned file is unchanged")
          (test.assert-true (provenance-ok? (& session)) "unchanged provenance"))
        (begin
          (let
            [changed : probe.ProbeResult
              (probe.run (&mut session) (& (mode-request "exit" (no-args) "")))]
            (expect-kind (& changed) "identity-changed" "in-place mutation"))
          (let
            [poisoned : probe.ProbeResult
              (probe.run (&mut session) (& (mode-request "exit" (no-args) "")))]
            (expect-kind
              (& poisoned)
              "session-poisoned"
              "no probe after a change"))
          (test.assert-true (not (provenance-ok? (& session))) "no provenance"))))
    (fs.remove-file-status (& copy))
    unit))

;; A same-length in-place rewrite after pinning changes only the digest. On
;; Linux the probe still runs the sealed pinned bytes and `finish` withholds
;; provenance; on Windows the session's pinned handle denies the rewrite.
(define (check-flip-before-spawn) : unit
  (let
    [copy : String (child-path "flipped.exe")]
    (copy-self (& copy))
    (with
      ([session
          (open (& copy) (probe.default-limits))
          probe.cleanup-probe-session])
      (test.assert-true
        (= (flip-in-place (& copy)) (cfg windows false true))
        "in-place rewrite is admitted only where the image is a copy")
      (expect-kind
        (& (probe.run (&mut session) (& (mode-request "exit" (no-args) ""))))
        "exit-status"
        "the probe runs the pinned bytes")
      (test.assert-true
        (= (provenance-ok? (& session)) (cfg windows true false))
        "provenance only for unchanged bytes"))
    (fs.remove-file-status (& copy))
    unit))

;; The running probe rewrites its own selected path in place. Linux runs the
;; sealed snapshot, so the original is writable, the probe completes and
;; `finish` withholds provenance; Windows denies the write through the pinned
;; handle.
(define (check-flip-in-flight) : unit
  (let
    [copy : String (child-path "inflight-flip.exe")]
    (copy-self (& copy))
    (with
      ([session
          (open (& copy) (probe.default-limits))
          probe.cleanup-probe-session])
      (let
        [result : probe.ProbeResult
          (probe.run
            (&mut session)
            (& (mode-request "mutate" (one-arg (& copy)) "")))]
        (cfg
          windows
          (begin
            (match (& result)
              [(ProbeErr (ProbeExitStatus transcript))
                (test.assert-true
                  (= transcript.status 3)
                  "the pinned handle denies writes")]
              [_
                (expect-kind
                  (& result)
                  "exit-status"
                  "in-flight rewrite denied")])
            (test.assert-true
              (provenance-ok? (& session))
              "unchanged provenance"))
          (begin
            (expect-kind (& result) "ok" "in-flight rewrite of the path")
            (test.assert-true
              (not (provenance-ok? (& session)))
              "no provenance")))))
    (fs.remove-file-status (& copy))
    unit))

;; Replace the selected path with identical bytes before a probe. Linux admits
;; it; Windows may refuse it through the pinned handle's denied delete
;; sharing. A replaced path is detected before spawn and no provenance is
;; returned; otherwise the pinned path runs.
(define (check-replacement-before-spawn) : unit
  (let
    [copy : String (child-path "replaced.exe")]
    [twin : String (child-path "twin.exe")]
    (copy-self (& copy))
    (with
      ([session
          (open (& copy) (probe.default-limits))
          probe.cleanup-probe-session])
      (copy-self (& twin))
      ;; Zero commits the replacement, and so does a negative status (the
      ;; rename committed and closing the source failed); a positive status
      ;; is the host error that refused it.
      (let
        [replaced : bool
          (<=
            (fs.atomic-replace-status-owned
              (string.copy (& twin))
              (string.copy (& copy)))
            0)]
        (test.assert-true
          (or replaced (cfg windows true false))
          "Linux admits a path replacement")
        (let
          [result : probe.ProbeResult
            (probe.run (&mut session) (& (mode-request "exit" (no-args) "")))]
          (if replaced
            (begin
              (expect-kind (& result) "identity-changed" "path replacement")
              (test.assert-true
                (not (provenance-ok? (& session)))
                "no provenance"))
            (begin
              (expect-kind (& result) "exit-status" "the pinned path runs")
              (test.assert-true
                (provenance-ok? (& session))
                "unchanged provenance"))))))
    (fs.remove-file-status (& copy))
    (fs.remove-file-status (& twin))
    unit))

;; Rename the directory holding the selected path while a session is open.
;; Linux admits it; Windows may refuse it through the pinned handle. A
;; renamed ancestor is detected before spawn; otherwise the pinned path runs.
(define (check-ancestor-rename) : unit
  (let
    [dir : String (child-path "ancestor")]
    [moved : String (child-path "ancestor-moved")]
    [copy : String (fs.path-join (& dir) "tool.exe")]
    (fs.mkdir-status (& dir))
    (copy-self (& copy))
    (with
      ([session
          (open (& copy) (probe.default-limits))
          probe.cleanup-probe-session])
      (let
        [renamed : bool (= (fs.rename-status (& dir) (& moved)) 0)]
        (test.assert-true
          (or renamed (cfg windows true false))
          "Linux admits an ancestor rename")
        (let
          [result : probe.ProbeResult
            (probe.run (&mut session) (& (mode-request "exit" (no-args) "")))]
          (if renamed
            (begin
              (expect-kind (& result) "identity-changed" "ancestor rename")
              (test.assert-true
                (not (provenance-ok? (& session)))
                "no provenance"))
            (begin
              (expect-kind (& result) "exit-status" "the pinned path runs")
              (test.assert-true
                (provenance-ok? (& session))
                "unchanged provenance"))))))
    (fs.remove-file-status (& copy))
    (fs.remove-dir-status (& dir))
    (fs.remove-file-status (& (fs.path-join (& moved) "tool.exe")))
    (fs.remove-dir-status (& moved))
    unit))

;; The running probe replaces its own selected path. Linux admits it; Windows
;; may refuse to replace a running image. A replacement is detected after the
;; tree settles and withholds provenance; otherwise the probe's own refusal
;; is a typed exit status and provenance stands.
(define (check-replacement-in-flight) : unit
  (let
    [copy : String (child-path "inflight.exe")]
    [twin : String (child-path "inflight-twin.exe")]
    (copy-self (& copy))
    (copy-self (& twin))
    (with
      ([session
          (open (& copy) (probe.default-limits))
          probe.cleanup-probe-session])
      (let
        [argv : (Array String 2)
          (array (string.copy (& twin)) (string.copy (& copy)))]
        [result : probe.ProbeResult
          (probe.run
            (&mut session)
            (& (mode-request "replace" (strings (& argv)) "")))]
        (if (string.eq (& (result-kind (& result))) "identity-changed")
          (test.assert-true (not (provenance-ok? (& session))) "no provenance")
          (begin
            (cfg
              windows
              (expect-kind
                (& result)
                "exit-status"
                "in-flight replacement refused")
              (expect-kind
                (& result)
                "identity-changed"
                "in-flight replacement"))
            (test.assert-true
              (provenance-ok? (& session))
              "unchanged provenance")))))
    (fs.remove-file-status (& copy))
    (fs.remove-file-status (& twin))
    unit))

(define (session-kind [executable : (& str)] [limits : probe.ProbeLimits]) : String
  (match (probe.open-session
    (probe.setup-discovery-authority)
    executable
    (& (scratch-dir))
    limits
    (fixture-names))
    [(OkProbeSession session)
      (probe.cleanup-probe-session session)
      "ok"]
    [(ErrProbeSession failure) (probe.failure-kind (& failure))]))

(define (check-admission) : unit
  (let
    [script : String (child-path "tool.sh")]
    (io.write-file (& script) (byte_buf.str-as-bytes "#!/bin/sh\nexit 0\n"))
    (test.assert-true
      (string.eq
        (& (session-kind (& script) (probe.default-limits)))
        "unsupported-executable")
      "scripts are not native images")
    (fs.remove-file-status (& script)))
  (let
    [limits : probe.ProbeLimits (probe.default-limits)]
    (set! limits.image-bytes 16)
    (test.assert-true
      (string.eq
        (& (session-kind (& (self-path)) limits))
        "unsupported-executable")
      "oversized images are rejected"))
  (test.assert-true
    (string.eq
      (& (session-kind (& (scratch-dir)) (probe.default-limits)))
      "unsupported-executable")
    "a directory is not an executable")
  (test.assert-true
    (string.eq
      (& (session-kind (& (child-path "missing.exe")) (probe.default-limits)))
      "unsupported-executable")
    "a missing executable is rejected"))

;; Append the live handle count after one check to the diagnostic trail.
(define (mark [trail : String] [label : (& str)]) : String
  (str_cat.str-cat trail " " label "=" (string.int->string (handle-count))))

(define (run-checks) : i64
  (let
    [exe : String (self-path)]
    [scratch : String (scratch-dir)]
    (fs.mkdir-status (& scratch))
    (test.assert-true
      (env.set! (& inherited-name) "leaked")
      "set an inherited variable")
    ;; Load the native launch, wait, timeout and termination paths once so
    ;; their process-lifetime handles exist before the baseline is taken.
    (check-timeout (& exe))
    (check-budget (& exe))
    ;; Win32 keeps a handle after the first launch of a new image (81 -> 82).
    (check-copied-image "warm.exe")
    (let
      [handles : i64 (handle-count)]
      [trail : String
        (str_cat.str-cat "baseline=" (string.int->string handles))]
      (with
        ([session
            (open (& exe) (probe.default-limits))
            probe.cleanup-probe-session])
        (check-echo (&mut session) (& exe))
        (set! trail (mark trail "echo"))
        (check-binary-and-status (&mut session))
        (set! trail (mark trail "binary-status"))
        (match (probe.finish (& session))
          [(OkProbeProvenance provenance)
            (test.assert-true (= provenance.probes 3) "provenance probe count")
            (test.assert-true
              (string.eq (& provenance.path) (& exe))
              "provenance path")
            (test.assert-true
              (= (string.string-length (& provenance.digest)) 64)
              "sha256")]
          [(ErrProbeProvenance failure)
            (io.panic (& (probe.failure-message (& failure))))]))
      (set! trail (mark trail "session"))
      (check-timeout (& exe))
      (set! trail (mark trail "timeout"))
      (check-flood (& exe) "flood-stdout")
      (set! trail (mark trail "flood-stdout"))
      (check-flood (& exe) "flood-stderr")
      (set! trail (mark trail "flood-stderr"))
      (check-exact-cap (& exe))
      (set! trail (mark trail "exact-cap"))
      (check-budget (& exe))
      (set! trail (mark trail "budget"))
      (check-mutation-before-spawn)
      (set! trail (mark trail "mutation"))
      (check-flip-before-spawn)
      (set! trail (mark trail "flip"))
      (check-flip-in-flight)
      (set! trail (mark trail "flip-in-flight"))
      (check-copied-image "guard-a.exe")
      (set! trail (mark trail "guard-a"))
      (check-copied-image "guard-b.exe")
      (set! trail (mark trail "guard-b"))
      (check-replacement-before-spawn)
      (set! trail (mark trail "replacement"))
      (check-ancestor-rename)
      (set! trail (mark trail "ancestor"))
      (check-replacement-in-flight)
      (set! trail (mark trail "in-flight"))
      (check-admission)
      (set! trail (mark trail "admission"))
      (test.assert-true
        (= (handle-count) handles)
        (str_cat.str-cat "every probe handle is released: " trail)))
    (fs.remove-dir-status (& scratch))
    42))

(define (main) : i64
  (if (env.var-exists? (& fixture-name))
    (fixture-main (& (env.var-value (& fixture-name))))
    (run-checks)))