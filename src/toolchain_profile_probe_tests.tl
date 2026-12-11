(import toolchain_profile_probe as probe)
(import stdlib.byte_buf)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat)
(import stdlib.test)
(import stdlib.vector)
(import (vector.vector String) as svec)

(define (strings1 [a : String]) : svec.Vec
  (let
    [v : svec.Vec (svec.new)]
    (svec.push-ref! (&mut v) a)
    v))

(define (strings2 [a : String] [b : String]) : svec.Vec
  (let
    [v : svec.Vec (strings1 a)]
    (svec.push-ref! (&mut v) b)
    v))

(define (empty) : svec.Vec
  (svec.new))

;; Source literals have no byte escapes; build exact bytes here.
(define (byte-text [values : (& (Slice i64))]) : String
  (let
    [buf : byte_buf.ByteBuf (byte_buf.new)]
    (for [i (iterator.range 0 (length values))]
      (set! buf (byte_buf.push buf (cast (array-ref values i) : u8))))
    (byte_buf.to-string buf)))

(define (with-nul [left : (& str)] [right : (& str)]) : String
  (let
    [nul : (Array i64 1) (array 0)]
    (str_cat.str-cat left (byte-text (& nul)) right)))

(define (env-request [name : String] [value : String]) : probe.ProbeRequest
  (probe.request (strings1 "-dumpmachine") (strings1 name) (strings1 value) ""))

(define (error-of
  [request : probe.ProbeRequest]
  [limits : probe.ProbeLimits]
  [extra : svec.Vec]) : String
  (probe.request-error (& request) (& limits) (& extra)))

(define (admitted? [request : probe.ProbeRequest]) : bool
  (=
    (string.string-length (& (error-of request (probe.default-limits) (empty))))
    0))

(define (rejected? [request : probe.ProbeRequest]) : bool
  (not (admitted? request)))

(define (limits-ok? [value : probe.ProbeLimits]) : bool
  (match (probe.limits value)
    [(OkProbeLimits _) true]
    [(ErrProbeLimits _) false]))

(define (session-failure-kind [result : probe.ResultProbeSession]) : String
  (match result
    [(OkProbeSession session)
      (probe.cleanup-probe-session session)
      "ok"]
    [(ErrProbeSession failure) (probe.failure-kind (& failure))]))

(test
  toolchain-probe-limits-are-finite-and-bounded
  (let
    [base : probe.ProbeLimits (probe.default-limits)]
    (test.assert-true (limits-ok? base) "default limits validate")
    (let
      [v : probe.ProbeLimits (probe.default-limits)]
      (set! v.timeout-ms 0)
      (test.assert-true (not (limits-ok? v)) "a zero deadline is rejected"))
    (let
      [v : probe.ProbeLimits (probe.default-limits)]
      (set! v.timeout-ms 600001)
      (test.assert-true (not (limits-ok? v)) "deadline ceiling"))
    (let
      [v : probe.ProbeLimits (probe.default-limits)]
      (set! v.total-ms (- v.timeout-ms 1))
      (test.assert-true (not (limits-ok? v)) "total wall time covers one probe"))
    (let
      [v : probe.ProbeLimits (probe.default-limits)]
      (set! v.stdout-bytes -1)
      (test.assert-true (not (limits-ok? v)) "negative stdout cap"))
    (let
      [v : probe.ProbeLimits (probe.default-limits)]
      (set! v.stderr-bytes 2147483648)
      (test.assert-true (not (limits-ok? v)) "stderr cap ceiling"))
    (let
      [v : probe.ProbeLimits (probe.default-limits)]
      (set! v.total-output-bytes (- (+ v.stdout-bytes v.stderr-bytes) 1))
      (test.assert-true (not (limits-ok? v)) "total output covers one probe"))
    (let
      [v : probe.ProbeLimits (probe.default-limits)]
      (set! v.image-bytes 0)
      (test.assert-true (not (limits-ok? v)) "image cap must be positive"))
    (let
      [v : probe.ProbeLimits (probe.default-limits)]
      (set! v.probe-count 0)
      (test.assert-true (not (limits-ok? v)) "probe count must be positive"))
    (let
      [v : probe.ProbeLimits (probe.default-limits)]
      (set! v.stdin-bytes 1048577)
      (test.assert-true (not (limits-ok? v)) "stdin cap ceiling"))))

(test
  toolchain-probe-env-denies-inherited-search-and-loader-variables
  (test.assert-true (rejected? (env-request "PATH" "/usr/bin")) "PATH")
  (test.assert-true
    (rejected? (env-request "Path" "C:\\Windows"))
    "Path folded")
  (test.assert-true (rejected? (env-request "LIB" "x")) "LIB")
  (test.assert-true (rejected? (env-request "INCLUDE" "x")) "INCLUDE")
  (test.assert-true (rejected? (env-request "LINK" "x")) "LINK")
  (test.assert-true (rejected? (env-request "LD_PRELOAD" "x")) "LD_PRELOAD")
  (test.assert-true
    (rejected? (env-request "LD_LIBRARY_PATH" "x"))
    "LD_LIBRARY_PATH")
  (test.assert-true
    (rejected? (env-request "GCC_EXEC_PREFIX" "x"))
    "GCC_EXEC_PREFIX")
  (test.assert-true
    (rejected? (env-request "COMPILER_PATH" "x"))
    "COMPILER_PATH")
  (test.assert-true (rejected? (env-request "LIBRARY_PATH" "x")) "LIBRARY_PATH")
  (test.assert-true (rejected? (env-request "CPATH" "x")) "CPATH")
  (test.assert-true
    (rejected? (env-request "CCC_OVERRIDE_OPTIONS" "x"))
    "clang override")
  (test.assert-true (rejected? (env-request "GCONV_PATH" "x")) "locale hook")
  (test.assert-true (rejected? (env-request "GITHUB_TOKEN" "x")) "credential")
  (test.assert-true (rejected? (env-request "HOME" "/root")) "HOME")
  (test.assert-true (rejected? (env-request "EDITOR" "vi")) "not admitted")
  (test.assert-true (rejected? (env-request "" "x")) "empty name")
  (test.assert-true (rejected? (env-request "A=B" "x")) "name with =")
  (test.assert-true (admitted? (env-request "LC_ALL" "C")) "LC_ALL")
  (test.assert-true (admitted? (env-request "lc_all" "C")) "folded LC_ALL")
  (test.assert-true (admitted? (env-request "TMPDIR" "/tmp/x")) "TMPDIR"))

(test
  toolchain-probe-env-extra-admissions
  (let
    [request : probe.ProbeRequest (env-request "TYPELISP_PROBE_FIXTURE" "echo")]
    [limits : probe.ProbeLimits (probe.default-limits)]
    (test.assert-true
      (> (string.string-length (& (error-of request limits (empty)))) 0)
      "unlisted name is rejected")
    (test.assert-true
      (=
        (string.string-length
          (&
            (error-of
              (env-request "TYPELISP_PROBE_FIXTURE" "echo")
              limits
              (strings1 "typelisp_probe_fixture"))))
        0)
      "a caller admission matches case-insensitively")
    (test.assert-true
      (probe.extra-env-names-valid? (& (strings1 "TYPELISP_PROBE_FIXTURE")))
      "fixture admission is valid")
    (test.assert-true
      (not (probe.extra-env-names-valid? (& (strings1 "PATH"))))
      "a denied name cannot be admitted")
    (test.assert-true
      (not (probe.extra-env-names-valid? (& (strings1 "LD_AUDIT"))))
      "a loader hook cannot be admitted")
    (test.assert-true
      (not (probe.extra-env-names-valid? (& (strings1 "BAD NAME"))))
      "malformed admission")))

(test
  toolchain-probe-env-rows-are-exact
  (test.assert-true
    (rejected?
      (probe.request (empty) (strings2 "LC_ALL" "lc_all") (strings2 "C" "C") ""))
    "a repeated name is rejected case-insensitively")
  (test.assert-true
    (rejected? (probe.request (empty) (strings1 "LC_ALL") (empty) ""))
    "names and values pair up")
  (test.assert-true
    (rejected? (env-request "LC_ALL" (with-nul "C" "x")))
    "NUL in a value is rejected"))

(test
  toolchain-probe-argv-and-stdin-overflow-fail-before-spawn
  (let
    [limits : probe.ProbeLimits (probe.default-limits)]
    (set! limits.argv-count 2)
    (set! limits.argv-bytes 5)
    (set! limits.stdin-bytes 3)
    (set! limits.env-count 1)
    (set! limits.env-bytes 9)
    (test.assert-true
      (=
        (string.string-length
          (&
            (error-of
              (probe.request (strings2 "ab" "c") (empty) (empty) "abc")
              limits
              (empty))))
        0)
      "exact argv count, argv bytes and stdin bytes are admitted")
    (test.assert-true
      (>
        (string.string-length
          (&
            (error-of
              (probe.request (strings2 "ab" "cd") (empty) (empty) "")
              limits
              (empty))))
        0)
      "argv bytes + 1")
    (let
      [three : svec.Vec (strings2 "a" "b")]
      (svec.push-ref! (&mut three) "c")
      (test.assert-true
        (>
          (string.string-length
            (&
              (error-of (probe.request three (empty) (empty) "") limits (empty))))
          0)
        "argv count + 1"))
    (test.assert-true
      (>
        (string.string-length
          (&
            (error-of
              (probe.request (empty) (empty) (empty) "abcd")
              limits
              (empty))))
        0)
      "stdin bytes + 1")
    (test.assert-true
      (=
        (string.string-length
          (&
            (error-of
              (probe.request (empty) (strings1 "LANG") (strings1 "C.U") "")
              limits
              (empty))))
        0)
      "exact environment bytes are admitted")
    (test.assert-true
      (>
        (string.string-length
          (&
            (error-of
              (probe.request (empty) (strings1 "LANG") (strings1 "C.UT") "")
              limits
              (empty))))
        0)
      "environment bytes + 1")
    (test.assert-true
      (>
        (string.string-length
          (&
            (error-of
              (probe.request
                (empty)
                (strings2 "LANG" "TMP")
                (strings2 "C" "t")
                "")
              limits
              (empty))))
        0)
      "environment count + 1")
    (test.assert-true
      (>
        (string.string-length
          (&
            (error-of
              (probe.request (strings1 (with-nul "a" "b")) (empty) (empty) "")
              (probe.default-limits)
              (empty))))
        0)
      "NUL in argv")))

(test
  toolchain-probe-session-requires-authority-absolute-paths-and-no-path-search
  (test.assert-true
    (string.eq
      (&
        (session-failure-kind
          (probe.open-session
            (probe.no-discovery-authority)
            "/usr/bin/cc"
            "/"
            (probe.default-limits)
            (empty))))
      "not-authorized")
    "ordinary operations cannot launch probes")
  (test.assert-true
    (not (probe.authority-granted? (& (probe.no-discovery-authority))))
    "no-discovery authority")
  (test.assert-true
    (probe.authority-granted? (& (probe.setup-discovery-authority)))
    "setup authority")
  (test.assert-true
    (string.eq
      (&
        (session-failure-kind
          (probe.open-session
            (probe.setup-discovery-authority)
            "cc"
            "/"
            (probe.default-limits)
            (empty))))
      "invalid-policy")
    "a bare program name is never searched on PATH")
  (test.assert-true
    (string.eq
      (&
        (session-failure-kind
          (probe.open-session
            (probe.setup-discovery-authority)
            "/usr/bin/cc"
            "relative"
            (probe.default-limits)
            (empty))))
      "invalid-policy")
    "the working directory is explicit and absolute")
  (test.assert-true
    (string.eq
      (&
        (session-failure-kind
          (probe.open-session
            (probe.setup-discovery-authority)
            "/usr/bin/cc"
            "/"
            (probe.default-limits)
            (strings1 "PATH"))))
      "invalid-policy")
    "a denied extra admission rejects the session"))

(test
  toolchain-probe-native-image-admission
  (let
    [elf-bytes : (Array i64 6) (array 127 69 76 70 2 1)]
    [pe-bytes : (Array i64 4) (array 77 90 144 0)]
    [elf32-bytes : (Array i64 6) (array 127 69 76 70 1 1)]
    [elf : byte_buf.ByteBuf (byte_buf.from-string (byte-text (& elf-bytes)))]
    [pe : byte_buf.ByteBuf (byte_buf.from-string (byte-text (& pe-bytes)))]
    [script : byte_buf.ByteBuf (byte_buf.from-string "#!/bin/sh\n")]
    [elf32 : byte_buf.ByteBuf
      (byte_buf.from-string (byte-text (& elf32-bytes)))]
    (test.assert-true (not (probe.native-image-prefix? (& script))) "scripts")
    (test.assert-true (not (probe.native-image-prefix? (& elf32))) "32-bit ELF")
    (cfg
      windows
      (begin
        (test.assert-true (probe.native-image-prefix? (& pe)) "PE image")
        (test.assert-true
          (not (probe.native-image-prefix? (& elf)))
          "ELF on Windows"))
      (begin
        (test.assert-true (probe.native-image-prefix? (& elf)) "ELF64 image")
        (test.assert-true
          (not (probe.native-image-prefix? (& pe)))
          "PE on Linux")))))

(test
  toolchain-probe-diagnostics-redact-child-output
  (let
    [secret : String "/home/someone/secret-path"]
    [failure : probe.ProbeFailure
      (probe.ProbeExitStatus
        (probe.ProbeTranscript
          3
          (byte_buf.from-string (string.copy (& secret)))
          25
          (byte_buf.from-string (string.copy (& secret)))
          25
          4))]
    [message : String (probe.failure-message (& failure))]
    (test.assert-true
      (not (string.contains (& message) (& secret)))
      "no child bytes")
    (test.assert-true
      (string.eq (& message) "probe: exited with status 3")
      "fixed exit text")
    (test.assert-true
      (string.eq (& (probe.failure-kind (& failure))) "exit-status")
      "stable kind")))