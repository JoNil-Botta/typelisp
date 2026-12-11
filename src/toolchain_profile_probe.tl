;# Bounded clean-environment probe runner for explicit toolchain setup.
;#
;# One caller-selected native executable is acquired once: its absolute path,
;# regular-file identity, byte length and full SHA-256 digest form the pinned
;# identity. Every probe launches that identity with an exact argv vector, an
;# exact enumerated environment, finite stdin, an explicit admitted working
;# directory, a deadline and independent stdout/stderr caps, inside the
;# contained process tree of `stdlib.process.start-bounded-image`. The
;# selected path is `argv[0]`, so installation-relative driver lookup stays
;# stable.
;#
;# The session owns one `stdlib.process` sealed image and every probe
;# launches it: on Linux a sealed executable memfd copy, never the path; on
;# Windows `CreateProcess` of the path while a handle that denies write and
;# delete sharing pins the file. When the session opens, the image's exact
;# bytes are read back and must hash to the pinned length and digest, and the
;# path must still name the pinned file. Before and after every probe the
;# path must still name the pinned file with the pinned length (on Windows
;# also the pinned handle's volume serial and 128-bit file ID); when the
;# session finishes its full digest is checked again. On Windows a probe
;# whose path did not name the pinned file both before launch and after exit
;# is rejected; a replacement undone in between is not detected. A changed
;# identity poisons the session and no provenance is returned. The image is
;# released exactly once, when the session's owner scope ends. A host without
;# executable sealed images fails closed with `ProbeUnsupportedExecutable`.
;#
;# Nothing here interprets probe output. Captured bytes are returned exactly,
;# bounded, with their observed lengths. Diagnostics never quote child output,
;# local paths or environment values. Only a caller holding the setup
;# discovery authority can launch; the no-discovery authority makes every
;# launch fail.
(import stdlib.byte_buf)
(import stdlib.crypto_sha256 as sha256)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.process)
(import stdlib.string)
(import stdlib.str_cat)
(import stdlib.time)
(import stdlib.vector)
(import (vector.vector String) as svec)

;: Largest accepted per-probe deadline.
(define probe-max-timeout-ms : i64
  600000)

;: Largest accepted cumulative session wall time.
(define probe-max-total-ms : i64
  3600000)

;: Largest accepted executable image.
(define probe-max-image-bytes : i64
  1073741824)

;: Largest accepted probe count per session.
(define probe-max-count : i64
  4096)

;: Largest accepted argv/env row count.
(define probe-max-rows : i64
  4096)

;: Largest accepted argv/env/stdin byte budget.
(define probe-max-input-bytes : i64
  1048576)

;: Largest accepted cumulative captured output budget.
(define probe-max-total-output-bytes : i64
  1073741824)

;: Bytes read per executable digest step.
(define probe-digest-chunk-bytes : i64
  65536)

;: Independent limits for one probe session. Every field is finite and
;: validated by `limits`.
(defstruct ProbeLimits
  (timeout-ms i64)
  (stdout-bytes i64)
  (stderr-bytes i64)
  (stdin-bytes i64)
  (argv-count i64)
  (argv-bytes i64)
  (env-count i64)
  (env-bytes i64)
  (image-bytes i64)
  (probe-count i64)
  (total-ms i64)
  (total-output-bytes i64))

;: Discovery authority. The setup actions and `typelisp build`'s native
;: dynamic link (`native-link-discovery-authority`, which probes the C driver
;: that link replaces) hold it; every other build, run, test and link path
;: holds `no-discovery-authority`, which makes every probe launch fail. A
;: cancel mask of zero or more is the link's cancel scope: `cancelled?` of
;: it stops further launches and terminates a running probe tree.
(defstruct ProbeAuthority
  (granted bool (:opaque))
  (cancel-mask i64 (:opaque))
  (cancelled? (-> i64 bool) (:opaque)))

;: The acquired executable. `launch` is the only consumer, with `argv[0]`
;: equal to `path`.
(defstruct PinnedExecutable
  (path String)
  (size i64)
  (digest String)
  (device u64)
  (file u64))

;: One probe: argv after `argv[0]`, exact environment rows and finite stdin.
(defstruct ProbeRequest
  (argv svec.Vec)
  (env-names svec.Vec)
  (env-values svec.Vec)
  (stdin String))

;: Bounded exact bytes of one finished probe. `*-observed` is the exact
;: length the child wrote; the retained bytes never exceed the cap.
(defstruct ProbeTranscript
  (status i64)
  (stdout byte_buf.ByteBuf)
  (stdout-observed i64)
  (stderr byte_buf.ByteBuf)
  (stderr-observed i64)
  (elapsed-ms i64))

;: Typed probe failures. Messages are fixed texts and counts only.
(defenum ProbeFailure
  (ProbeInvalidPolicy String)
  (ProbeNotAuthorized)
  (ProbeUnsupportedExecutable String)
  (ProbeIdentityChanged String)
  (ProbeBudgetExhausted String)
  (ProbeSpawnFailed String)
  (ProbeTimedOut ProbeTranscript)
  (ProbeOutputLimit ProbeTranscript)
  (ProbeExitStatus ProbeTranscript)
  (ProbeReadbackFailed String)
  (ProbeTerminationFailed String)
  (ProbeSessionPoisoned)
  (ProbeCancelled))

;: A successful probe exited with status 0 within every limit.
(defenum ProbeResult
  (:must-use)
  (ProbeOk ProbeTranscript)
  (ProbeErr ProbeFailure))

;: A verified launch snapshot of the pinned executable, or why none exists.
(defenum ResultSnapshot
  (:must-use)
  (:cleanup cleanup-result-snapshot)
  (OkSnapshot process.ProcessSealedImage (:owned))
  (ErrSnapshot ProbeFailure))

;: Validated limits or the rejected field.
(defenum ResultProbeLimits
  (:must-use)
  (OkProbeLimits ProbeLimits)
  (ErrProbeLimits ProbeFailure))

;: A pinned identity or the acquisition failure.
(defenum ResultPinnedExecutable
  (:must-use)
  (OkPinnedExecutable PinnedExecutable)
  (ErrPinnedExecutable ProbeFailure))

;: Session state shared by a bounded probe matrix. It owns the verified
;: sealed image every probe launches; release it with `cleanup-probe-session`.
(defstruct ProbeSession
  (:cleanup cleanup-probe-session)
  (authority ProbeAuthority)
  (pinned PinnedExecutable)
  (image process.ProcessSealedImage (:owned))
  (cwd String)
  (limits ProbeLimits)
  (extra-env-names svec.Vec)
  (started-ms i64)
  (probes i64)
  (output-bytes i64)
  (poisoned bool))

;: An opened session or the reason it could not open.
(defenum ResultProbeSession
  (:must-use)
  (:cleanup cleanup-result-probe-session)
  (OkProbeSession ProbeSession (:owned))
  (ErrProbeSession ProbeFailure))

;: Stable provenance of a finished session whose identity never changed.
(defstruct ProbeProvenance
  (path String)
  (size i64)
  (digest String)
  (probes i64)
  (output-bytes i64)
  (elapsed-ms i64))

;: Provenance or the reason none can be returned.
(defenum ResultProbeProvenance
  (:must-use)
  (OkProbeProvenance ProbeProvenance)
  (ErrProbeProvenance ProbeFailure))

(define (never-cancelled [_mask : i64]) : bool
  false)

;: Grant probe launches to an explicit setup or import action.
(define (setup-discovery-authority) : ProbeAuthority
  (ProbeAuthority true -1 never-cancelled))

;: Grant probe launches to `typelisp build`'s native dynamic link, which
;: derives its sealed toolchain profile from the configured C driver, inside
;: the link's cancel scope: `cancelled?` of `cancel-mask` (when it is zero or
;: more) reports a deferred interrupt.
(define (native-link-discovery-authority
  [cancel-mask : i64]
  [cancelled? : (-> i64 bool)]) : ProbeAuthority
  (ProbeAuthority true cancel-mask cancelled?))

;: The authority held by ordinary operations: every launch fails.
(define (no-discovery-authority) : ProbeAuthority
  (ProbeAuthority false -1 never-cancelled))

;: Return whether the cancel scope of `authority` has been interrupted.
(define (cancel-requested? [authority : (& ProbeAuthority)]) : bool
  (and
    (>= authority.cancel-mask 0)
    (authority.cancelled? authority.cancel-mask)))

;: Return whether `authority` admits probe launches.
(define (authority-granted? [authority : (& ProbeAuthority)]) : bool
  authority.granted)

;: Limits suited to a GCC/Clang identity and link-plan matrix.
(define (default-limits) : ProbeLimits
  (ProbeLimits
    10000
    1048576
    1048576
    65536
    64
    32768
    16
    8192
    536870912
    64
    120000
    16777216))

(define (limit-error [field : (& str)] [low : i64] [high : i64]) : ProbeFailure
  (ProbeInvalidPolicy
    (str_cat.str-cat
      "probe: "
      field
      " must be between "
      (string.int->string low)
      " and "
      (string.int->string high))))

(define (limit-in? [value : i64] [low : i64] [high : i64]) : bool
  (and (>= value low) (<= value high)))

;: Validate every limit. Each is finite and has a hard ceiling.
(define (limits [value : ProbeLimits]) : ResultProbeLimits
  (cond
    [(not (limit-in? value.timeout-ms 1 probe-max-timeout-ms))
      (ErrProbeLimits (limit-error "timeout-ms" 1 probe-max-timeout-ms))]
    [(not (limit-in? value.stdout-bytes 0 2147483647))
      (ErrProbeLimits (limit-error "stdout-bytes" 0 2147483647))]
    [(not (limit-in? value.stderr-bytes 0 2147483647))
      (ErrProbeLimits (limit-error "stderr-bytes" 0 2147483647))]
    [(not (limit-in? value.stdin-bytes 0 probe-max-input-bytes))
      (ErrProbeLimits (limit-error "stdin-bytes" 0 probe-max-input-bytes))]
    [(not (limit-in? value.argv-count 0 probe-max-rows))
      (ErrProbeLimits (limit-error "argv-count" 0 probe-max-rows))]
    [(not (limit-in? value.argv-bytes 0 probe-max-input-bytes))
      (ErrProbeLimits (limit-error "argv-bytes" 0 probe-max-input-bytes))]
    [(not (limit-in? value.env-count 0 probe-max-rows))
      (ErrProbeLimits (limit-error "env-count" 0 probe-max-rows))]
    [(not (limit-in? value.env-bytes 0 probe-max-input-bytes))
      (ErrProbeLimits (limit-error "env-bytes" 0 probe-max-input-bytes))]
    [(not (limit-in? value.image-bytes 1 probe-max-image-bytes))
      (ErrProbeLimits (limit-error "image-bytes" 1 probe-max-image-bytes))]
    [(not (limit-in? value.probe-count 1 probe-max-count))
      (ErrProbeLimits (limit-error "probe-count" 1 probe-max-count))]
    [(not (limit-in? value.total-ms value.timeout-ms probe-max-total-ms))
      (ErrProbeLimits
        (limit-error "total-ms" value.timeout-ms probe-max-total-ms))]
    [(not
        (limit-in?
          value.total-output-bytes
          (+ value.stdout-bytes value.stderr-bytes)
          probe-max-total-output-bytes))
      (ErrProbeLimits
        (limit-error
          "total-output-bytes"
          (+ value.stdout-bytes value.stderr-bytes)
          probe-max-total-output-bytes))]
    [else (OkProbeLimits value)]))

;: Return the uppercase ASCII spelling of `text`.
(define (ascii-upper [text : (& str)]) : String
  (let
    [n : i64 (string.string-length text)]
    [bytes : byte_buf.ByteBuf (byte_buf.with-capacity n)]
    (for [i (iterator.range 0 n)]
      (let
        [c : i64 (cast (string.string-ref text i) : i64)]
        (set!
          bytes
          (byte_buf.push
            bytes
            (cast
              (if (and (>= c 97) (<= c 122))
                (- c 32)
                c)
              : u8)))))
    (byte_buf.to-string bytes)))

(define (has-prefix? [text : (& str)] [prefix : (& str)]) : bool
  (string.is-string-prefix-at text prefix 0))

;: Names the child may never receive: search and tool overrides, loader and
;: locale hooks, and credentials. Compared case-insensitively.
(define (env-name-denied? [name : (& str)]) : bool
  (let
    [upper : String (ascii-upper name)]
    [u (& upper)]
    (or
      (string.eq u "PATH")
      (string.eq u "PATHEXT")
      (string.eq u "LIB")
      (string.eq u "LIBPATH")
      (string.eq u "INCLUDE")
      (string.eq u "LINK")
      (string.eq u "_LINK_")
      (string.eq u "CL")
      (string.eq u "_CL_")
      (string.eq u "GCC_EXEC_PREFIX")
      (string.eq u "COMPILER_PATH")
      (string.eq u "LIBRARY_PATH")
      (string.eq u "CPATH")
      (string.eq u "C_INCLUDE_PATH")
      (string.eq u "CPLUS_INCLUDE_PATH")
      (string.eq u "OBJC_INCLUDE_PATH")
      (string.eq u "DEPENDENCIES_OUTPUT")
      (string.eq u "SUNPRO_DEPENDENCIES")
      (string.eq u "GCC_COMPARE_DEBUG")
      (string.eq u "CCC_OVERRIDE_OPTIONS")
      (string.eq u "LOCPATH")
      (string.eq u "NLSPATH")
      (string.eq u "GCONV_PATH")
      (string.eq u "HOME")
      (string.eq u "SSH_AUTH_SOCK")
      (has-prefix? u "LD_")
      (has-prefix? u "DYLD_")
      (has-prefix? u "GCC_")
      (has-prefix? u "CLANG_")
      (has-prefix? u "COLLECT_")
      (has-prefix? u "VS")
      (string.contains u "TOKEN")
      (string.contains u "SECRET")
      (string.contains u "PASSWORD")
      (string.contains u "CREDENTIAL"))))

;: Names admitted without a caller-supplied extra admission.
(define (env-name-default-admitted? [name : (& str)]) : bool
  (let
    [upper : String (ascii-upper name)]
    [u (& upper)]
    (or
      (string.eq u "LC_ALL")
      (string.eq u "LANG")
      (string.eq u "TMPDIR")
      (string.eq u "TMP")
      (string.eq u "TEMP")
      (string.eq u "SYSTEMROOT"))))

;: Environment names are nonempty `[A-Za-z0-9_]` spellings.
(define (env-name-well-formed? [name : (& str)]) : bool
  (let
    [n : i64 (string.string-length name)]
    [ok : bool (> n 0)]
    (for [i (iterator.range 0 n)]
      (let
        [c : i64 (cast (string.string-ref name i) : i64)]
        (when
          (not
            (or
              (and (>= c 48) (<= c 57))
              (and (>= c 65) (<= c 90))
              (and (>= c 97) (<= c 122))
              (= c 95)))
          (set! ok false))))
    ok))

(define (contains-nul? [text : (& str)]) : bool
  (string.contains-char text (cast 0 : char)))

(define (names-contain-folded? [names : (& svec.Vec)] [upper : (& str)]) : bool
  (let
    [found : bool false]
    (for [i (iterator.range 0 (svec.len names))]
      (let
        [item : String (svec.get names i "")]
        (when (string.eq (& (ascii-upper (& item))) upper) (set! found true))))
    found))

;: Reject a caller extra admission that names a denied variable.
(define (extra-env-names-error [names : (& svec.Vec)]) : ProbeFailure
  (let
    [result : ProbeFailure (ProbeInvalidPolicy "")]
    [bad : bool false]
    (for [i (iterator.range 0 (svec.len names))]
      (let
        [name : String (svec.get names i "")]
        (when
          (and
            (not bad)
            (or
              (not (env-name-well-formed? (& name)))
              (env-name-denied? (& name))))
          (set! bad true)
          (set!
            result
            (ProbeInvalidPolicy
              (str_cat.str-cat
                "probe: extra environment admission "
                (string.int->string i)
                " is malformed or denied"))))))
    result))

(define (extra-env-names-valid? [names : (& svec.Vec)]) : bool
  (match (extra-env-names-error names)
    [(ProbeInvalidPolicy message) (= (string.string-length (& message)) 0)]
    [_ false]))

;: Preflight one request against the session limits and environment policy.
;: Returns the empty string when the request is admissible.
(define (request-error
  [request : (& ProbeRequest)]
  [limits : (& ProbeLimits)]
  [extra : (& svec.Vec)]) : String
  (let
    [argc : i64 (svec.len (& request.argv))]
    [envc : i64 (svec.len (& request.env-names))]
    [argv-bytes : i64 0]
    [env-bytes : i64 0]
    [message : String ""]
    (when
      (> argc limits.argv-count)
      (return "probe: argv row count exceeds its limit"))
    (when
      (!= envc (svec.len (& request.env-values)))
      (return "probe: environment names and values differ in length"))
    (when
      (> envc limits.env-count)
      (return "probe: environment row count exceeds its limit"))
    (when
      (> (string.string-length (& request.stdin)) limits.stdin-bytes)
      (return "probe: stdin exceeds its byte limit"))
    (for [i (iterator.range 0 argc)]
      (let
        [arg : String (svec.get (& request.argv) i "")]
        (when
          (contains-nul? (& arg))
          (return
            (str_cat.str-cat
              "probe: argv row "
              (string.int->string i)
              " contains NUL")))
        (+= argv-bytes (+ (string.string-length (& arg)) 1))))
    (when
      (> argv-bytes limits.argv-bytes)
      (return "probe: argv bytes exceed their limit"))
    (for [i (iterator.range 0 envc)]
      (let
        [name : String (svec.get (& request.env-names) i "")]
        [value : String (svec.get (& request.env-values) i "")]
        [upper : String (ascii-upper (& name))]
        [row : String (string.int->string i)]
        (cond
          [(not (env-name-well-formed? (& name)))
            (return
              (str_cat.str-cat
                "probe: environment row "
                row
                " name is malformed"))]
          [(env-name-denied? (& name))
            (return
              (str_cat.str-cat "probe: environment row " row " name is denied"))]
          [(not
              (or
                (env-name-default-admitted? (& name))
                (names-contain-folded? extra (& upper))))
            (return
              (str_cat.str-cat
                "probe: environment row "
                row
                " name is not admitted"))]
          [(contains-nul? (& value))
            (return
              (str_cat.str-cat
                "probe: environment row "
                row
                " value contains NUL"))]
          [else unit])
        (for [j (iterator.range 0 i)]
          (let
            [earlier : String (svec.get (& request.env-names) j "")]
            (when
              (string.eq (& (ascii-upper (& earlier))) (& upper))
              (return
                (str_cat.str-cat
                  "probe: environment row "
                  row
                  " repeats a name")))))
        (+=
          env-bytes
          (+ (string.string-length (& name)) (string.string-length (& value)) 2))))
    (when
      (> env-bytes limits.env-bytes)
      (return "probe: environment bytes exceed their limit"))
    message))

;: Return whether the first image bytes name this host's native executable
;: format: a 64-bit ELF on Linux, a PE `MZ` image on Windows. Scripts and
;: wrappers are rejected.
(define (native-image-prefix? [prefix : (& byte_buf.ByteBuf)]) : bool
  (cfg
    windows
    (and
      (>= (byte_buf.len prefix) 2)
      (= (byte_buf.ref prefix 0) (cast 77 : u8))
      (= (byte_buf.ref prefix 1) (cast 90 : u8)))
    (and
      (>= (byte_buf.len prefix) 5)
      (= (byte_buf.ref prefix 0) (cast 127 : u8))
      (= (byte_buf.ref prefix 1) (cast 69 : u8))
      (= (byte_buf.ref prefix 2) (cast 76 : u8))
      (= (byte_buf.ref prefix 3) (cast 70 : u8))
      (= (byte_buf.ref prefix 4) (cast 2 : u8)))))

;: Measured identity facts of one regular file, or an empty digest on failure.
(defstruct ImageFacts
  (ok bool)
  (reason String)
  (size i64)
  (digest String)
  (device u64)
  (file u64))

(define (image-failure [reason : (& str)]) : ImageFacts
  (ImageFacts false (string.copy reason) 0 "" (cast 0 : u64) (cast 0 : u64)))

;: Stream the file once under `max-bytes`, checking its native prefix when
;: `native` is set and computing its exact length and SHA-256 digest.
(define (measure-image [path : (& str)] [max-bytes : i64] [native : bool]) : ImageFacts
  (match (fs.try-file-metadata path)
    [(ErrFsMetadata _)
      (image-failure "probe: executable metadata is unavailable")]
    [(OkFsMetadata metadata)
      (cond
        [(not (fs.file-kind-regular? (fs.metadata-kind metadata)))
          (image-failure "probe: executable is not a regular file")]
        [(> (fs.metadata-size metadata) max-bytes)
          (image-failure "probe: executable image exceeds its byte limit")]
        [else
          (match (fs.file-identity path)
            [(ErrFsFileIdentity _)
              (image-failure "probe: executable identity is unavailable")]
            [(OkFsFileIdentity identity)
              (match (io.file-open path (OpenRead))
                [(ErrIoFile _)
                  (image-failure "probe: executable cannot be opened")]
                [(OkIoFile handle)
                  (let
                    [state : sha256.Sha256State (sha256.new)]
                    [total : i64 0]
                    [done : bool false]
                    [reason : String ""]
                    (while (and
                      (not done)
                      (= (string.string-length (& reason)) 0))
                      (with-arena
                        digest-chunk
                        (match (io.file-read-chunk
                          handle
                          probe-digest-chunk-bytes)
                          [(ErrIoRead _)
                            (set! reason "probe: executable read failed")]
                          [(OkIoRead read)
                            (let
                              [eof : bool read.eof]
                              [bytes : byte_buf.ByteBuf read.bytes]
                              [n : i64 (byte_buf.len (& bytes))]
                              (cond
                                [(and
                                    native
                                    (= total 0)
                                    (not (native-image-prefix? (& bytes))))
                                  (set!
                                    reason
                                    "probe: executable is not a native image")]
                                [(> (+ total n) max-bytes)
                                  (set!
                                    reason
                                    "probe: executable image exceeds its byte limit")]
                                [else
                                  (match (sha256.update!
                                    (&mut state)
                                    (byte_buf.as-bytes (& bytes)))
                                    [(Sha256UpdateErr _)
                                      (set!
                                        reason
                                        "probe: executable digest failed")]
                                    [(Sha256UpdateOk)
                                      (+= total n)
                                      (when (or eof (= n 0)) (set! done true))])]))])))
                    (match (io.file-close handle)
                      [(ErrIoUnit _)
                        (when
                          (= (string.string-length (& reason)) 0)
                          (set! reason "probe: executable close failed"))]
                      [(OkIoUnit) unit])
                    (cond
                      [(> (string.string-length (& reason)) 0)
                        (image-failure (& reason))]
                      [(!= total (fs.metadata-size metadata))
                        (image-failure
                          "probe: executable length changed while reading")]
                      [else
                        (match (sha256.finalize! (&mut state))
                          [(Sha256FinalizeErr _)
                            (image-failure "probe: executable digest failed")]
                          [(Sha256FinalizeOk digest)
                            (ImageFacts
                              true
                              ""
                              total
                              (sha256.to-hex (& digest))
                              identity.device
                              identity.file)])]))])])])]))

;: Pin any regular file that is read but never run (a library or a tool
;: imported without execution): exact length, SHA-256 and file identity.
(define (measure-file [path : (& str)] [max-bytes : i64]) : ImageFacts
  (measure-image path max-bytes false))

;: Acquire the caller-selected executable. It must be an absolute path to a
;: regular native image no larger than `limits.image-bytes`. `PATH` is never
;: searched.
(define (acquire [path : (& str)] [limits : (& ProbeLimits)]) : ResultPinnedExecutable
  (cond
    [(not (fs.path-absolute? path))
      (ErrPinnedExecutable
        (ProbeInvalidPolicy "probe: executable path must be absolute"))]
    [(contains-nul? path)
      (ErrPinnedExecutable
        (ProbeInvalidPolicy "probe: executable path contains NUL"))]
    [else
      (let
        [facts : ImageFacts (measure-image path limits.image-bytes true)]
        (if facts.ok
          (OkPinnedExecutable
            (PinnedExecutable
              (string.copy path)
              facts.size
              facts.digest
              facts.device
              facts.file))
          (ErrPinnedExecutable (ProbeUnsupportedExecutable facts.reason))))]))

;: Re-measure the selected path. The empty string means it still names the
;: pinned identity.
(define (revalidate [pinned : (& PinnedExecutable)] [limits : (& ProbeLimits)]) : String
  (let
    [facts : ImageFacts (measure-image (& pinned.path) limits.image-bytes true)]
    (cond
      [(not facts.ok) "probe: selected executable can no longer be measured"]
      [(or (!= facts.device pinned.device) (!= facts.file pinned.file))
        "probe: selected executable path was replaced"]
      [(!= facts.size pinned.size) "probe: selected executable length changed"]
      [(not (string.eq (& facts.digest) (& pinned.digest)))
        "probe: selected executable bytes changed"]
      [else ""])))

;: Open a session for one acquired executable and an explicit admitted
;: working directory, sealing the one image all its probes launch.
;: `extra-env-names` admits further caller-enumerated environment names; none
;: may be denied.
(define (open-session
  [authority : ProbeAuthority]
  [executable : (& str)]
  [cwd : (& str)]
  [value : ProbeLimits]
  [extra-env-names : svec.Vec]) : ResultProbeSession
  (match (limits value)
    [(ErrProbeLimits failure) (ErrProbeSession failure)]
    [(OkProbeLimits checked)
      (cond
        [(not authority.granted) (ErrProbeSession (ProbeNotAuthorized))]
        [(not (extra-env-names-valid? (& extra-env-names)))
          (ErrProbeSession (extra-env-names-error (& extra-env-names)))]
        [(or (not (fs.path-absolute? cwd)) (contains-nul? cwd))
          (ErrProbeSession
            (ProbeInvalidPolicy "probe: working directory must be absolute"))]
        [(not
            (match (fs.try-file-metadata cwd)
              [(OkFsMetadata metadata)
                (fs.file-kind-directory? (fs.metadata-kind metadata))]
              [(ErrFsMetadata _) false]))
          (ErrProbeSession
            (ProbeInvalidPolicy "probe: working directory is not a directory"))]
        [else
          (let
            [started : i64 (time.ms-or (time.monotonic-ms) -1)]
            (if (< started 0)
              (ErrProbeSession
                (ProbeInvalidPolicy "probe: monotonic clock is unavailable"))
              (match (acquire executable (& checked))
                [(ErrPinnedExecutable failure) (ErrProbeSession failure)]
                [(OkPinnedExecutable pinned)
                  (match (snapshot (& pinned) (& checked))
                    [(ErrSnapshot failure) (ErrProbeSession failure)]
                    [(OkSnapshot image)
                      (OkProbeSession
                        (ProbeSession
                          authority
                          pinned
                          image
                          (string.copy cwd)
                          checked
                          extra-env-names
                          started
                          0
                          0
                          false))])])))])]))

;: Map a sealed image failure to a probe failure. A length change since
;: acquisition is an identity change; an unsupported host fails closed.
(define (snapshot-failure [failure : (& process.ProcessImageFailure)]) : ProbeFailure
  (match failure
    [(ProcessImageUnsupported _)
      (ProbeUnsupportedExecutable
        "probe: executable sealed snapshots are unsupported on this host")]
    [(ProcessImageScript)
      (ProbeUnsupportedExecutable "probe: executable is not a native image")]
    [(ProcessImageTooLarge)
      (ProbeIdentityChanged "probe: selected executable length changed")]
    [(ProcessImageShortCopy)
      (ProbeIdentityChanged
        "probe: selected executable length changed while sealing")]
    [(ProcessImageSealFailed _)
      (ProbeSpawnFailed "probe: executable snapshot seals did not verify")]
    [(ProcessImageIo _)
      (ProbeSpawnFailed "probe: executable snapshot could not be built")]))

;: Hash the exact bytes of a sealed image. The empty string means they are
;: the pinned length and SHA-256 digest.
(define (snapshot-digest-error
  [image : (& process.ProcessSealedImage)]
  [pinned : (& PinnedExecutable)]) : String
  (let
    [state : sha256.Sha256State (sha256.new)]
    [total : i64 0]
    [done : bool false]
    [reason : String ""]
    (while (and (not done) (= (string.string-length (& reason)) 0))
      (with-arena
        snapshot-chunk
        (match (process.sealed-image-read image total probe-digest-chunk-bytes)
          [(ProcessImageReadErr _)
            (set! reason "probe: executable snapshot read failed")]
          [(ProcessImageReadOk bytes)
            (let
              [n : i64 (byte_buf.len (& bytes))]
              (cond
                [(> (+ total n) pinned.size)
                  (set! reason "probe: executable snapshot length differs")]
                [else
                  (match (sha256.update!
                    (&mut state)
                    (byte_buf.as-bytes (& bytes)))
                    [(Sha256UpdateErr _)
                      (set! reason "probe: executable digest failed")]
                    [(Sha256UpdateOk)
                      (+= total n)
                      (when (< n probe-digest-chunk-bytes) (set! done true))])]))])))
    (cond
      [(> (string.string-length (& reason)) 0) reason]
      [(!= total pinned.size) "probe: executable snapshot length differs"]
      [else
        (match (sha256.finalize! (&mut state))
          [(Sha256FinalizeErr _) "probe: executable digest failed"]
          [(Sha256FinalizeOk digest)
            (if (string.eq (& (sha256.to-hex (& digest))) (& pinned.digest))
              ""
              "probe: executable snapshot bytes differ from the pinned digest")])])))

;: Seal the session's launch snapshot of the pinned executable. Its exact
;: bytes are read back and must hash to the pinned length and digest, and the
;: selected path must still name the pinned file.
(define (snapshot [pinned : (& PinnedExecutable)] [limits : (& ProbeLimits)]) : ResultSnapshot
  (match (process.seal-image (& pinned.path) limits.image-bytes)
    [(ErrProcessSealedImage failure)
      (ErrSnapshot (snapshot-failure (& failure)))]
    [(OkProcessSealedImage image)
      (let
        [mismatch : String
          (match (fs.file-identity (& pinned.path))
            [(ErrFsFileIdentity _)
              "probe: selected executable can no longer be measured"]
            [(OkFsFileIdentity identity)
              (if (or
                (!= identity.device pinned.device)
                (!= identity.file pinned.file))
                "probe: selected executable path was replaced"
                (snapshot-digest-error (& image) pinned))])]
        (if (= (string.string-length (& mismatch)) 0)
          (OkSnapshot image)
          (begin
            (process.cleanup-process-sealed-image image)
            (ErrSnapshot (ProbeIdentityChanged mismatch)))))]))

(define (string-list [values : (& svec.Vec)]) : (__tl_dyn-array String)
  (let
    [n : i64 (svec.len values)]
    [slots : (__tl_dyn-array String) (__tl_make-array String n)]
    (for [i (iterator.range 0 n)]
      (set! (array-ref slots i) (svec.get values i "")))
    slots))

;: The launch seam: start the session's verified sealed image with exact
;: argv, environment, stdin and working directory in a contained,
;: capture-limited tree. `argv[0]` is the selected path.
(define (launch
  [session : (& ProbeSession)]
  [request : (& ProbeRequest)]
  [capture : (& process.ProcessCaptureLimits)]) : process.ResultProcessChild
  (process.start-bounded-image
    (process.ProcessCommand
      (string.copy (& session.pinned.path))
      (process.ProcessStringList (string-list (& request.argv)))
      (process.cwd (string.copy (& session.cwd)))
      (process.ProcessEnvList
        (string-list (& request.env-names))
        (string-list (& request.env-values)))
      (process.ProcessEnvExact)
      (process.stdin-string (string.copy (& request.stdin)))
      false)
    (& session.image)
    capture))

(define (now-ms) : i64
  (time.ms-or (time.monotonic-ms) -1))

(define (transcript [output : process.ProcessCapturedOutput] [elapsed : i64]) : ProbeTranscript
  (ProbeTranscript
    output.status
    output.stdout.bytes
    output.stdout.observed
    output.stderr.bytes
    output.stderr.observed
    elapsed))

(define (capture-failure-text [failure : (& process.ProcessCaptureFailure)]) : String
  (match failure
    [(ProcessCaptureProcessFailed _) "probe: process wait failed"]
    [(ProcessCaptureObservationFailed _ _) "probe: capture observation failed"]
    [(ProcessCaptureReadbackFailed _ _) "probe: capture readback failed"]))

;: Polling interval of a cancellable probe's wait.
(define probe-cancel-poll-ms : i64
  20)

;: Drive one started tree to completion, its deadline or an output limit.
;: A timeout terminates the whole contained tree and keeps bounded prefixes.
;: Under a cancel scope the wait polls `cancel-requested?`, and an interrupt
;: terminates the whole contained tree.
(define (await
  [authority : (& ProbeAuthority)]
  [child : (&mut process.ProcessChild)]
  [deadline-ms : i64]
  [started : i64]) : ProbeResult
  (let
    [left : i64
      (let
        [rest : i64 (- deadline-ms (- (now-ms) started))]
        (if (< rest 0)
          0
          rest))]
    [slice : i64
      (if (and (>= authority.cancel-mask 0) (> left probe-cancel-poll-ms))
        probe-cancel-poll-ms
        left)]
    (await-slice authority child deadline-ms started left slice)))

(define (await-slice
  [authority : (& ProbeAuthority)]
  [child : (&mut process.ProcessChild)]
  [deadline-ms : i64]
  [started : i64]
  [left : i64]
  [slice : i64]) : ProbeResult
  (match (process.wait-for-capture child slice)
    [(ProcessCaptureReady output)
      (let
        [result : ProbeTranscript (transcript output (- (now-ms) started))]
        (if (= result.status 0)
          (ProbeOk result)
          (ProbeErr (ProbeExitStatus result))))]
    [(ProcessCaptureOutputLimit output)
      (ProbeErr (ProbeOutputLimit (transcript output (- (now-ms) started))))]
    [(ProcessCaptureTimeout running)
      (with
        ([pending running process.cleanup-process-child])
        (when
          (cancel-requested? authority)
          (process.cleanup-process-capture-wait-result
            (process.terminate-and-wait-capture (&mut pending)))
          (return (ProbeErr (ProbeCancelled))))
        (when
          (< slice left)
          (return (await authority (&mut pending) deadline-ms started)))
        (match (process.terminate-and-wait-capture (&mut pending))
          [(ProcessCaptureReady output)
            (ProbeErr (ProbeTimedOut (transcript output (- (now-ms) started))))]
          [(ProcessCaptureOutputLimit output)
            (ProbeErr
              (ProbeOutputLimit (transcript output (- (now-ms) started))))]
          [(ProcessCaptureWaitErr failure)
            (ProbeErr (ProbeReadbackFailed (capture-failure-text (& failure))))]
          [(ProcessCaptureTimeout live)
            (with
              ([_child live process.cleanup-process-child])
              (ProbeErr
                (ProbeTerminationFailed
                  "probe: termination did not settle the probe tree")))]))]
    [(ProcessCaptureWaitErr failure)
      (process.cleanup-process-capture-wait-result
        (process.terminate-and-wait-capture child))
      (ProbeErr (ProbeReadbackFailed (capture-failure-text (& failure))))]))

(define (result-output-bytes [result : (& ProbeResult)]) : i64
  (match result
    [(ProbeOk t) (+ (byte_buf.len (& t.stdout)) (byte_buf.len (& t.stderr)))]
    [(ProbeErr (ProbeTimedOut t))
      (+ (byte_buf.len (& t.stdout)) (byte_buf.len (& t.stderr)))]
    [(ProbeErr (ProbeOutputLimit t))
      (+ (byte_buf.len (& t.stdout)) (byte_buf.len (& t.stderr)))]
    [(ProbeErr (ProbeExitStatus t))
      (+ (byte_buf.len (& t.stdout)) (byte_buf.len (& t.stderr)))]
    [_ 0]))

;: Preflight the session budgets. The empty string admits one more probe.
(define (budget-error [session : (& ProbeSession)] [now : i64]) : String
  (cond
    [(>= session.probes session.limits.probe-count)
      "probe: session probe count is exhausted"]
    [(>= (- now session.started-ms) session.limits.total-ms)
      "probe: session wall-time budget is exhausted"]
    [(<
        (- session.limits.total-output-bytes session.output-bytes)
        (+ session.limits.stdout-bytes session.limits.stderr-bytes))
      "probe: session output budget is exhausted"]
    [else ""]))

;: Check, without reading its bytes, that the selected path still names the
;: pinned regular file with the pinned length and, on Windows, the file the
;: session's image handle pins. The empty string means it does. `finish`
;: also checks the path's full digest.
(define (path-error [session : (& ProbeSession)]) : String
  (if (process.sealed-image-names-path? (& session.image))
    (pinned-path-error (& session.pinned))
    "probe: selected executable path was replaced"))

;: Check that the selected path still names the pinned regular file with the
;: pinned length.
(define (pinned-path-error [pinned : (& PinnedExecutable)]) : String
  (match (fs.file-identity (& pinned.path))
    [(ErrFsFileIdentity _)
      "probe: selected executable can no longer be measured"]
    [(OkFsFileIdentity identity)
      (cond
        [(or (!= identity.device pinned.device) (!= identity.file pinned.file))
          "probe: selected executable path was replaced"]
        [else
          (match (fs.try-file-metadata (& pinned.path))
            [(ErrFsMetadata _)
              "probe: selected executable can no longer be measured"]
            [(OkFsMetadata metadata)
              (if (and
                (fs.file-kind-regular? (fs.metadata-kind metadata))
                (= (fs.metadata-size metadata) pinned.size))
                ""
                "probe: selected executable length changed")])])]))

;: Run one probe. Every policy, budget and path identity check happens before
;: spawn and the path is checked again after the tree has settled. A changed
;: identity poisons the session and discards the transcript.
(define (run [session : (&mut ProbeSession)] [request : (& ProbeRequest)]) : ProbeResult
  (when
    (not session.authority.granted)
    (return (ProbeErr (ProbeNotAuthorized))))
  (when session.poisoned (return (ProbeErr (ProbeSessionPoisoned))))
  (when
    (cancel-requested? (& session.authority))
    (set! session.poisoned true)
    (return (ProbeErr (ProbeCancelled))))
  (let
    [policy : String
      (request-error request (& session.limits) (& session.extra-env-names))]
    [started : i64 (now-ms)]
    (when
      (> (string.string-length (& policy)) 0)
      (return (ProbeErr (ProbeInvalidPolicy policy))))
    (when
      (< started 0)
      (return
        (ProbeErr (ProbeInvalidPolicy "probe: monotonic clock is unavailable"))))
    (let
      [budget : String (budget-error session started)]
      (when
        (> (string.string-length (& budget)) 0)
        (return (ProbeErr (ProbeBudgetExhausted budget)))))
    (let
      [before : String (path-error session)]
      (when
        (> (string.string-length (& before)) 0)
        (set! session.poisoned true)
        (return (ProbeErr (ProbeIdentityChanged before)))))
    (let
      [remaining : i64
        (- session.limits.total-ms (- started session.started-ms))]
      (when
        (<= remaining 0)
        (return
          (ProbeErr
            (ProbeBudgetExhausted
              "probe: session wall-time budget is exhausted"))))
      (+= session.probes 1)
      (run-launched session request started remaining))))

;; Spawn one admitted probe at `launched` with `remaining` session time.
(define (run-launched
  [session : (&mut ProbeSession)]
  [request : (& ProbeRequest)]
  [launched : i64]
  [remaining : i64]) : ProbeResult
  (let
    [deadline : i64
      (if (< remaining session.limits.timeout-ms)
        remaining
        session.limits.timeout-ms)]
    [result : ProbeResult
      (match (process.capture-limits
        session.limits.stdout-bytes
        session.limits.stderr-bytes
        (process.FailAndTerminate))
        [(ErrProcessCaptureLimits _)
          (ProbeErr (ProbeInvalidPolicy "probe: capture limits are invalid"))]
        [(OkProcessCaptureLimits capture)
          (match (launch session request (& capture))
            [(ErrProcessChild _)
              (ProbeErr
                (ProbeSpawnFailed "probe: executable could not be started"))]
            [(OkProcessChild started-child)
              (with
                ([child started-child process.cleanup-process-child])
                (await (& session.authority) (&mut child) deadline launched))])])]
    (+= session.output-bytes (result-output-bytes (& result)))
    (let
      [after : String (path-error session)]
      (if (> (string.string-length (& after)) 0)
        (begin
          (set! session.poisoned true)
          (ProbeErr (ProbeIdentityChanged after)))
        result))))

;: Finish a session: revalidate the identity once more and return its
;: provenance, or the reason no provenance exists.
(define (finish [session : (& ProbeSession)]) : ResultProbeProvenance
  (if session.poisoned
    (ErrProbeProvenance (ProbeSessionPoisoned))
    (let
      [after : String
        (if (process.sealed-image-names-path? (& session.image))
          (revalidate (& session.pinned) (& session.limits))
          "probe: selected executable path was replaced")]
      (if (> (string.string-length (& after)) 0)
        (ErrProbeProvenance (ProbeIdentityChanged after))
        (OkProbeProvenance
          (ProbeProvenance
            (string.copy (& session.pinned.path))
            session.pinned.size
            (string.copy (& session.pinned.digest))
            session.probes
            session.output-bytes
            (- (now-ms) session.started-ms)))))))

;: Short stable name of a failure, for diagnostics and tests.
(define (failure-kind [failure : (& ProbeFailure)]) : String
  (match failure
    [(ProbeInvalidPolicy _) "invalid-policy"]
    [(ProbeNotAuthorized) "not-authorized"]
    [(ProbeUnsupportedExecutable _) "unsupported-executable"]
    [(ProbeIdentityChanged _) "identity-changed"]
    [(ProbeBudgetExhausted _) "budget-exhausted"]
    [(ProbeSpawnFailed _) "spawn-failed"]
    [(ProbeTimedOut _) "timeout"]
    [(ProbeOutputLimit _) "output-limit"]
    [(ProbeExitStatus _) "exit-status"]
    [(ProbeReadbackFailed _) "readback-failed"]
    [(ProbeTerminationFailed _) "termination-failed"]
    [(ProbeSessionPoisoned) "session-poisoned"]
    [(ProbeCancelled) "cancelled"]))

;: Redacted one-line diagnostic: a fixed text and counts, never child bytes,
;: paths or environment values.
(define (failure-message [failure : (& ProbeFailure)]) : String
  (match failure
    [(ProbeInvalidPolicy message) (string.copy message)]
    [(ProbeNotAuthorized)
      "probe: discovery is not authorized for this operation"]
    [(ProbeUnsupportedExecutable message) (string.copy message)]
    [(ProbeIdentityChanged message) (string.copy message)]
    [(ProbeBudgetExhausted message) (string.copy message)]
    [(ProbeSpawnFailed message) (string.copy message)]
    [(ProbeTimedOut t)
      (str_cat.str-cat
        "probe: timed out after "
        (string.int->string t.elapsed-ms)
        " ms")]
    [(ProbeOutputLimit t)
      (str_cat.str-cat
        "probe: output limit exceeded (stdout "
        (string.int->string t.stdout-observed)
        ", stderr "
        (string.int->string t.stderr-observed)
        " bytes)")]
    [(ProbeExitStatus t)
      (str_cat.str-cat
        "probe: exited with status "
        (string.int->string t.status))]
    [(ProbeReadbackFailed message) (string.copy message)]
    [(ProbeTerminationFailed message) (string.copy message)]
    [(ProbeSessionPoisoned)
      "probe: session identity changed earlier; no further probes"]
    [(ProbeCancelled) "probe: interrupted"]))

;: Build a request from argv rows, exact environment rows and stdin.
(define (request
  [argv : svec.Vec]
  [env-names : svec.Vec]
  [env-values : svec.Vec]
  [stdin : String]) : ProbeRequest
  (ProbeRequest argv env-names env-values stdin))