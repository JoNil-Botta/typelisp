;# Opt-in discovery from one caller-selected x86-64 Linux GCC or Clang driver.
;#
;# Discovery runs only a fixed, versioned matrix of bounded print and dry-run
;# probes through `toolchain_profile_probe`, with `LC_ALL=C` as the whole
;# environment. Probes run in a fresh private directory that discovery creates
;# inside the caller's absolute scratch directory; the embedded probe object is
;# created there with a create-new open that never follows or overwrites an
;# existing path, and the directory is removed before discovery returns.
;# Nothing else in the scratch directory is touched, and every filesystem
;# failure is a typed discovery error. It never searches `PATH`, never executes
;# an emitted command and never persists anything: the result is one
;# `LinuxDiscoveredImportRequest` for the explicit importer.
;#
;# Probe matrix v1: target (`-dumpmachine`), version (GCC `-dumpfullversion`,
;# Clang `-dumpversion`), GCC `-print-sysroot`, `-print-search-dirs`,
;# `-print-prog-name=` for `as`, `ld` and `ar`, `-print-file-name=` for
;# glibc's `libc_nonshared.a`, and one `-###` link plan per output mode over
;# the embedded probe object. Every Clang probe passes `--no-default-config`;
;# GCC link plans pass `-fno-use-linker-plugin`.
(import toolchain_profile_probe as probe)
(import toolchain_profile_linux_discovery_types as d)
(import toolchain_profile_linux_discovery_parse as parse)
(import stdlib.byte_buf)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat)
(import stdlib.text_buf)
(import stdlib.vector)
(import (vector.vector String) as svec)

;: Version of the fixed probe matrix.
(define probe-matrix-version : u32
  1)

;: Probe object file name inside the private probe directory.
(define probe-object-name : String
  "typelisp-probe.o")

;: Probe output file name inside the private probe directory. Dry runs
;: never create it.
(define probe-output-name : String
  "typelisp-probe.out")

;: A discovered request or the fixed reason discovery failed.
(defenum ResultLinuxDiscovery
  (:must-use)
  (OkLinuxDiscovery d.LinuxDiscoveredImportRequest)
  (ErrLinuxDiscovery String))

;: Probe stdout/stderr text, or the failure that ends discovery.
(defenum QueryResult
  (QueryOk String String)
  (QueryRejected i64)
  (QueryErr String))

;: Limits for the discovery matrix.
(define (discovery-limits) : probe.ProbeLimits
  (let
    [limits : probe.ProbeLimits (probe.default-limits)]
    (set! limits.probe-count 24)
    (set! limits.stdout-bytes 262144)
    (set! limits.stderr-bytes 262144)
    limits))

(define (byte-text [values : (& (Slice i64))]) : String
  (let
    [buf : byte_buf.ByteBuf (byte_buf.with-capacity (length values))]
    (for [i (iterator.range 0 (length values))]
      (set! buf (byte_buf.push buf (cast (array-ref values i) : u8))))
    (byte_buf.to-string buf)))

;: The deterministic embedded probe object: a 64-byte ELF64 x86-64
;: relocatable header with no sections.
(define (probe-object-bytes) : String
  (let
    [header : (Array i64 64)
      (array
        127
        69
        76
        70
        2
        1
        1
        0
        0
        0
        0
        0
        0
        0
        0
        0
        1
        0
        62
        0
        1
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        64
        0
        0
        0
        0
        0
        64
        0
        0
        0
        0
        0)]
    (byte-text (& header))))

(define (strings [items : (& (Slice String))]) : svec.Vec
  (let
    [v : svec.Vec (svec.new)]
    (for [i (iterator.range 0 (length items))]
      (svec.push-ref! (&mut v) (string.copy (& (array-ref items i)))))
    v))

(define (append-all [into : (&mut svec.Vec)] [items : (& svec.Vec)]) : unit
  (for [i (iterator.range 0 (svec.len items))]
    (svec.push-ref! into (svec.get items i ""))))

;: Discovery inputs shared by every probe.
(defstruct Context
  (dialect d.LinuxDriverDialect)
  (scratch String)
  (env-names svec.Vec)
  (env-values svec.Vec))

(define (dialect-prefix [dialect : (& d.LinuxDriverDialect)]) : svec.Vec
  (match dialect
    [(DialectGcc) (svec.new)]
    [(DialectClang)
      (let
        [v : svec.Vec (svec.new)]
        (svec.push-ref! (&mut v) "--no-default-config")
        v)]))

;: Run one probe with the dialect prefix and return both streams as text.
;: A nonzero exit is `QueryRejected`; every other failure ends discovery.
(define (query
  [session : (&mut probe.ProbeSession)]
  [context : (& Context)]
  [args : svec.Vec]) : QueryResult
  (let
    [argv : svec.Vec (dialect-prefix (& context.dialect))]
    (append-all (&mut argv) (& args))
    (match (probe.run
      session
      (&
        (probe.request
          argv
          (svec.clone-vec (& context.env-names))
          (svec.clone-vec (& context.env-values))
          "")))
      [(ProbeOk transcript)
        (QueryOk
          (byte_buf.to-string transcript.stdout)
          (byte_buf.to-string transcript.stderr))]
      [(ProbeErr (ProbeExitStatus transcript))
        (QueryRejected transcript.status)]
      [(ProbeErr failure) (QueryErr (probe.failure-message (& failure)))])))

(define (query1
  [session : (&mut probe.ProbeSession)]
  [context : (& Context)]
  [arg : (& str)]) : QueryResult
  (let
    [items : (Array String 1) (array (string.copy arg))]
    (query session context (strings (& items)))))

;: A print/dump query's single stdout line. Its stderr must be empty.
(define (query-line
  [session : (&mut probe.ProbeSession)]
  [context : (& Context)]
  [arg : (& str)]
  [optional : bool]) : parse.TextResult
  (match (query1 session context arg)
    [(QueryOk stdout stderr)
      (if (> (string.string-length (& stderr)) 0)
        (parse.TextErr "query wrote to stderr")
        (if optional
          (parse.optional-line (& stdout))
          (parse.single-line (& stdout))))]
    [(QueryRejected _) (parse.TextErr "driver rejected a fixed query")]
    [(QueryErr message) (parse.TextErr message)]))

(define (to-array [values : (& svec.Vec)]) : (__tl_dyn-array String)
  (let
    [n : i64 (svec.len values)]
    [out : (__tl_dyn-array String) (__tl_make-array String n)]
    (for [i (iterator.range 0 n)]
      (set! (array-ref out i) (svec.get values i "")))
    out))

(define (regular-file? [path : (& str)]) : bool
  (match (fs.try-file-metadata path)
    [(OkFsMetadata metadata)
      (fs.file-kind-regular? (fs.metadata-kind metadata))]
    [(ErrFsMetadata _) false]))

;: A resolved tool's pinned identity, or why it is unsupported.
(defenum ToolPin
  (ToolPinned probe.PinnedExecutable)
  (ToolNotPinned String))

;: Resolve one `-print-prog-name` result. An absolute result is pinned
;: directly. A bare name is looked up only in the driver directory and then
;: the driver-reported program directories, never `PATH` or the working
;: directory, and must name exactly one file identity.
(define (resolve-tool
  [reported : (& str)]
  [driver-dir : (& str)]
  [program-dirs : (& svec.Vec)]
  [limits : (& probe.ProbeLimits)]) : ToolPin
  (let
    [chosen : String ""]
    (cond
      [(string.is-string-prefix-at reported "/" 0)
        (set! chosen (string.copy reported))]
      [(string.contains-char reported '/')
        (return (ToolNotPinned "tool result is a relative path"))]
      [else
        (let
          [dirs : svec.Vec (svec.new)]
          [device : u64 (cast 0 : u64)]
          [file : u64 (cast 0 : u64)]
          (svec.push-ref! (&mut dirs) (string.copy driver-dir))
          (append-all (&mut dirs) program-dirs)
          (for [i (iterator.range 0 (svec.len (& dirs)))]
            (let
              [candidate : String
                (fs.path-join (& (svec.get (& dirs) i "")) reported)]
              (when
                (regular-file? (& candidate))
                (match (fs.file-identity (& candidate))
                  [(ErrFsFileIdentity _)
                    (return
                      (ToolNotPinned "tool candidate identity is unavailable"))]
                  [(OkFsFileIdentity identity)
                    (cond
                      [(= (string.string-length (& chosen)) 0)
                        (set! chosen candidate)
                        (set! device identity.device)
                        (set! file identity.file)]
                      [(or (!= identity.device device) (!= identity.file file))
                        (return
                          (ToolNotPinned "tool name matches more than one file"))]
                      [else unit])]))))
          (when
            (= (string.string-length (& chosen)) 0)
            (return
              (ToolNotPinned
                "tool name matches no file in the driver program directories"))))])
    (match (probe.acquire (& chosen) limits)
      [(OkPinnedExecutable pinned) (ToolPinned pinned)]
      [(ErrPinnedExecutable failure)
        (ToolNotPinned (probe.failure-message (& failure)))])))

;: The discovered form of a resolved tool.
(define (discovered-tool [tool : (& ToolPin)]) : d.DiscoveredTool
  (match tool
    [(ToolPinned pinned)
      (d.ToolResolved
        (d.DiscoveredFile
          (string.copy (& pinned.path))
          pinned.size
          (string.copy (& pinned.digest))))]
    [(ToolNotPinned reason) (d.ToolUnsupported (string.copy reason))]))

(define (tool-path [tool : (& ToolPin)]) : String
  (match tool
    [(ToolPinned pinned) (string.copy (& pinned.path))]
    [(ToolNotPinned _) ""]))

;: Re-measure a resolved tool, file identity included, exactly as the probe
;: runner revalidates its driver.
(define (tool-changed? [tool : (& ToolPin)] [limits : (& probe.ProbeLimits)]) : bool
  (match tool
    [(ToolNotPinned _) false]
    [(ToolPinned pinned)
      (> (string.string-length (& (probe.revalidate pinned limits))) 0)]))

(define (unsupported-plan [mode : d.LinuxOutputMode] [reason : (& str)]) : d.DiscoveredLinkPlan
  (d.DiscoveredLinkPlan
    mode
    false
    (string.copy reason)
    (__tl_make-array d.LinkArg 0)))

;: Probe and translate one output mode's link plan. Returns the plan and,
;: through `loader`, any `-dynamic-linker` operand it named.
(define (discover-plan
  [session : (&mut probe.ProbeSession)]
  [context : (& Context)]
  [mode : d.LinuxOutputMode]
  [linker-path : (& str)]
  [programs : (& svec.Vec)]) : ResultPlan
  (let
    [object : String (fs.path-join (& context.scratch) (& probe-object-name))]
    [output : String (fs.path-join (& context.scratch) (& probe-output-name))]
    [args : svec.Vec (svec.new)]
    (when
      (not
        (match (io.try-read-file (& object))
          [(OkIoBytes bytes)
            (string.eq (& (byte_buf.to-string bytes)) (& (probe-object-bytes)))]
          [(ErrIoBytes _) false]))
      (return (ErrPlan "probe object bytes changed")))
    (match context.dialect
      [(DialectGcc) (svec.push-ref! (&mut args) "-fno-use-linker-plugin")]
      [(DialectClang) unit])
    (svec.push-ref! (&mut args) "-###")
    (svec.push-ref! (&mut args) (d.mode-flag (& mode)))
    (svec.push-ref! (&mut args) (string.copy (& object)))
    (svec.push-ref! (&mut args) "-o")
    (svec.push-ref! (&mut args) (string.copy (& output)))
    (match (query session context args)
      [(QueryErr message) (ErrPlan message)]
      [(QueryRejected _)
        (OkPlan
          (unsupported-plan mode "driver rejected this output mode")
          (string.copy ""))]
      [(QueryOk stdout stderr)
        (if (> (string.string-length (& stdout)) 0)
          (OkPlan
            (unsupported-plan mode "dry run wrote to stdout")
            (string.copy ""))
          (match (parse.single-command (& stderr))
            [(TokensErr reason)
              (OkPlan (unsupported-plan mode (& reason)) (string.copy ""))]
            [(TokensOk tokens)
              (let
                [program : String (svec.get (& tokens) 0 "")]
                [wrapper : String
                  (parse.wrapper-error
                    (& context.dialect)
                    (& program)
                    linker-path
                    programs)]
                (if (> (string.string-length (& wrapper)) 0)
                  (OkPlan (unsupported-plan mode (& wrapper)) (string.copy ""))
                  (match (parse.link-args
                    (& tokens)
                    (& object)
                    (& output)
                    (& context.scratch))
                    [(LinkArgsErr reason)
                      (OkPlan
                        (unsupported-plan mode (& reason))
                        (string.copy ""))]
                    [(LinkArgsOk rows)
                      (OkPlan
                        (d.DiscoveredLinkPlan mode true "" rows)
                        (parse.dynamic-loader (& tokens)))])))]))])))

;: One plan or the failure that ends discovery.
(defenum ResultPlan
  (OkPlan d.DiscoveredLinkPlan String)
  (ErrPlan String))

;; A failed query keeps discovery's control flow linear: its text starts with
;; a NUL byte, which admitted transcript text never holds.
(define (failure-marker) : String
  (byte_buf.to-string (byte_buf.push (byte_buf.new) (cast 0 : u8))))

(define (line-or-fail [result : parse.TextResult] [what : (& str)]) : String
  (match result
    [(TextOk text) text]
    [(TextErr reason) (str_cat.str-cat (failure-marker) what ": " reason)]))

(define (failed? [text : (& str)]) : bool
  (and
    (> (string.string-length text) 0)
    (= (cast (string.string-ref text 0) : i64) 0)))

;: The failure carried by a marked text, without its marker.
(define (fail-marked [text : (& str)]) : ResultLinuxDiscovery
  (ErrLinuxDiscovery
    (string.substring text 1 (- (string.string-length text) 1))))

;: Create the probe object with a create-new open, which fails on any
;: existing path, a symlink included, instead of following or truncating it.
(define (write-probe-object [path : (& str)]) : bool
  (match (io.file-open path (OpenWriteCreateNew))
    [(ErrIoFile _) false]
    [(OkIoFile handle)
      (let
        [image : String (probe-object-bytes)]
        [written : bool
          (match (io.file-write (& handle) (byte_buf.str-as-bytes (& image)))
            [(OkIoUnit) true]
            [(ErrIoUnit _) false])]
        (match (io.file-close handle)
          [(OkIoUnit) written]
          [(ErrIoUnit _) false]))]))

(define (removed? [result : io.ResultIoUnit]) : bool
  (match result
    [(OkIoUnit) true]
    [(ErrIoUnit _) false]))

;: Remove the private directory: only the names discovery owns, then the
;: directory itself, which must then be empty.
(define (remove-private-dir [private : (& str)]) : bool
  (let
    [object : bool
      (removed?
        (fs.try-remove-file-if-exists
          (& (fs.path-join private (& probe-object-name)))))]
    [output : bool
      (removed?
        (fs.try-remove-file-if-exists
          (& (fs.path-join private (& probe-output-name)))))]
    [dir : bool (removed? (fs.try-remove-dir private))]
    (and object output dir)))

;: Discover one driver. `scratch` must be an existing absolute directory.
;: Discovery creates a fresh private directory inside it, runs every probe
;: there, creates the probe object there with a create-new open and removes
;: the directory again on every path; nothing else in `scratch` is touched.
;: Every failure, filesystem ones included, is an `ErrLinuxDiscovery`.
;: `extra-env-names`/`extra-env-values` add caller-admitted rows after
;: `LC_ALL=C`; they must pass the runner policy.
(define (discover
  [authority : probe.ProbeAuthority]
  [driver : (& str)]
  [dialect : d.LinuxDriverDialect]
  [scratch : (& str)]
  [extra-env-names : svec.Vec]
  [extra-env-values : svec.Vec]) : ResultLinuxDiscovery
  (when
    (not (fs.path-absolute? scratch))
    (return (fail "scratch directory must be absolute")))
  (match (fs.try-create-temp-dir-in scratch "typelisp-probe")
    [(ErrIoString _)
      (fail "a private probe directory could not be created in scratch")]
    [(OkIoString private)
      (let
        [result : ResultLinuxDiscovery
          (discover-in
            authority
            driver
            dialect
            (& private)
            extra-env-names
            extra-env-values)]
        [cleaned : bool (remove-private-dir (& private))]
        [ok : bool
          (match (& result)
            [(OkLinuxDiscovery _) true]
            [(ErrLinuxDiscovery _) false])]
        (if (and ok (not cleaned))
          (fail "the private probe directory could not be removed")
          result))]))

;: Discover with `private`, which `discover` owns, as the probes' working
;: directory and the probe object's location.
(define (discover-in
  [authority : probe.ProbeAuthority]
  [driver : (& str)]
  [dialect : d.LinuxDriverDialect]
  [private : (& str)]
  [extra-env-names : svec.Vec]
  [extra-env-values : svec.Vec]) : ResultLinuxDiscovery
  (let
    [limits : probe.ProbeLimits (discovery-limits)]
    [env-names : svec.Vec (svec.new)]
    [env-values : svec.Vec (svec.new)]
    (svec.push-ref! (&mut env-names) "LC_ALL")
    (svec.push-ref! (&mut env-values) "C")
    (append-all (&mut env-names) (& extra-env-names))
    (append-all (&mut env-values) (& extra-env-values))
    (match (probe.open-session authority driver private limits extra-env-names)
      [(ErrProbeSession failure)
        (ErrLinuxDiscovery (probe.failure-message (& failure)))]
      [(OkProbeSession opened)
        (let
          [session : probe.ProbeSession opened]
          [context : Context
            (Context dialect (string.copy private) env-names env-values)]
          (if (write-probe-object
            (& (fs.path-join private (& probe-object-name))))
            (discover-with (&mut session) (& context) driver)
            (fail "the probe object could not be created")))])))

(define (fail [message : (& str)]) : ResultLinuxDiscovery
  (ErrLinuxDiscovery (string.copy message)))

(define (discover-with
  [session : (&mut probe.ProbeSession)]
  [context : (& Context)]
  [driver : (& str)]) : ResultLinuxDiscovery
  (let
    [target : String
      (line-or-fail (query-line session context "-dumpmachine" false) "target")]
    (when (failed? (& target)) (return (fail-marked (& target))))
    (when
      (not
        (and
          (string.is-string-prefix-at (& target) "x86_64-" 0)
          (string.contains (& target) "-linux-")))
      (return (fail "target is not x86-64 Linux")))
    (let
      [version-flag : String
        (match context.dialect
          [(DialectGcc) (string.copy "-dumpfullversion")]
          [(DialectClang) (string.copy "-dumpversion")])]
      [version : String
        (line-or-fail
          (query-line session context (& version-flag) false)
          "version")]
      [sysroot : String
        (match context.dialect
          [(DialectGcc)
            (line-or-fail
              (query-line session context "-print-sysroot" true)
              "sysroot")]
          [(DialectClang) (string.copy "")])]
      (when (failed? (& version)) (return (fail-marked (& version))))
      (when (failed? (& sysroot)) (return (fail-marked (& sysroot))))
      (match (query1 session context "-print-search-dirs")
        [(QueryErr message) (fail (& message))]
        [(QueryRejected _) (fail "driver rejected -print-search-dirs")]
        [(QueryOk stdout _)
          (match (parse.search-dirs (& stdout) "programs")
            [(TokensErr reason) (fail (& reason))]
            [(TokensOk programs)
              (match (parse.search-dirs (& stdout) "libraries")
                [(TokensErr reason) (fail (& reason))]
                [(TokensOk libraries)
                  (discover-tools
                    session
                    context
                    driver
                    target
                    version
                    sysroot
                    programs
                    libraries)])])]))))

(define (discover-tools
  [session : (&mut probe.ProbeSession)]
  [context : (& Context)]
  [driver : (& str)]
  [target : String]
  [version : String]
  [sysroot : String]
  [programs : svec.Vec]
  [libraries : svec.Vec]) : ResultLinuxDiscovery
  (let
    [limits : probe.ProbeLimits (discovery-limits)]
    [driver-dir : String (fs.dirname driver)]
    [as-name : String
      (line-or-fail
        (query-line session context "-print-prog-name=as" false)
        "assembler")]
    [ld-name : String
      (line-or-fail
        (query-line session context "-print-prog-name=ld" false)
        "linker")]
    [ar-name : String
      (line-or-fail
        (query-line session context "-print-prog-name=ar" false)
        "archiver")]
    [nonshared : String
      (line-or-fail
        (query-line session context "-print-file-name=libc_nonshared.a" false)
        "runtime")]
    (when (failed? (& as-name)) (return (fail-marked (& as-name))))
    (when (failed? (& ld-name)) (return (fail-marked (& ld-name))))
    (when (failed? (& ar-name)) (return (fail-marked (& ar-name))))
    (when (failed? (& nonshared)) (return (fail-marked (& nonshared))))
    (let
      [assembler : ToolPin
        (resolve-tool (& as-name) (& driver-dir) (& programs) (& limits))]
      [linker : ToolPin
        (resolve-tool (& ld-name) (& driver-dir) (& programs) (& limits))]
      [archiver : ToolPin
        (resolve-tool (& ar-name) (& driver-dir) (& programs) (& limits))]
      [linker-path : String (tool-path (& linker))]
      [loader : String (string.copy "")]
      [modes : (Array d.LinuxOutputMode 6) (d.output-modes)]
      [plans : (__tl_dyn-array d.DiscoveredLinkPlan)
        (__tl_make-array d.DiscoveredLinkPlan 6)]
      (for [i (iterator.range 0 6)]
        (match (discover-plan
          session
          context
          (replace! (array-ref modes i) (d.ModeRelocatable))
          (& linker-path)
          (& programs))
          [(ErrPlan message) (return (fail (& message)))]
          [(OkPlan plan named)
            (when
              (and
                (= (string.string-length (& loader)) 0)
                (> (string.string-length (& named)) 0))
              (set! loader named))
            (set! (array-ref plans i) plan)]))
      (let
        [runtime : d.LinuxRuntimeFamily
          (parse.classify-runtime
            (& target)
            (& loader)
            ;; A reported path counts only when it names a regular file.
            (&
              (if (regular-file? (& nonshared))
                (string.copy (& nonshared))
                (string.copy "libc_nonshared.a"))))]
        (when
          (or
            (tool-changed? (& assembler) (& limits))
            (tool-changed? (& linker) (& limits))
            (tool-changed? (& archiver) (& limits)))
          (return (fail "a resolved tool changed during discovery")))
        (match (probe.finish session)
          [(ErrProbeProvenance failure)
            (ErrLinuxDiscovery (probe.failure-message (& failure)))]
          [(OkProbeProvenance provenance)
            (OkLinuxDiscovery
              (d.LinuxDiscoveredImportRequest
                d.discovered-request-schema
                (match context.dialect
                  [(DialectGcc) (d.DialectGcc)]
                  [(DialectClang) (d.DialectClang)])
                (d.DiscoveredFile
                  provenance.path
                  provenance.size
                  provenance.digest)
                target
                version
                sysroot
                runtime
                loader
                (to-array (& programs))
                (to-array (& libraries))
                (discovered-tool (& assembler))
                (discovered-tool (& linker))
                (discovered-tool (& archiver))
                plans
                (d.DiscoveryMetrics
                  provenance.probes
                  provenance.output-bytes
                  provenance.elapsed-ms)))])))))

;; ---- canonical text --------------------------------------------------------
(define (quoted [text : (& str)]) : String
  (let
    [out : text_buf.TextBuf (text_buf.empty)]
    (text_buf.append! out "\"")
    (for [i (iterator.range 0 (string.string-length text))]
      (let
        [c : char (string.string-ref text i)]
        (when
          (or (string.char-eq c '"') (string.char-eq c '\\'))
          (text_buf.append! out "\\"))
        (text_buf.append-char! out c)))
    (text_buf.append! out "\"")
    (text_buf.render out)))

(define (file-text [file : (& d.DiscoveredFile)]) : String
  (str_cat.str-cat
    (quoted (& file.path))
    " size "
    (string.int->string file.size)
    " sha256 "
    file.digest))

(define (tool-text [role : (& str)] [tool : (& d.DiscoveredTool)]) : String
  (match tool
    [(ToolResolved file)
      (str_cat.str-cat "tool " role " " (file-text file) "\n")]
    [(ToolUnsupported reason)
      (str_cat.str-cat "tool " role " unsupported " (quoted reason) "\n")]))

(define (runtime-text [runtime : (& d.LinuxRuntimeFamily)]) : String
  (match runtime
    [(RuntimeGlibc) "glibc"]
    [(RuntimeMusl) "musl"]
    [(RuntimeUnknown reason) (str_cat.str-cat "unknown " (quoted reason))]))

;: Canonical text of one plan.
(define (plan-text [plan : (& d.DiscoveredLinkPlan)]) : String
  (if plan.supported
    (let
      [out : text_buf.TextBuf (text_buf.empty)]
      (text_buf.append!
        out
        (str_cat.str-cat "plan " (d.mode-name (& plan.mode)) "\n"))
      (for [k (iterator.range 0 (array-length plan.args))]
        (text_buf.append! out (arg-text (& (array-ref plan.args k)))))
      (text_buf.render out))
    (str_cat.str-cat
      "plan "
      (d.mode-name (& plan.mode))
      " unsupported "
      (quoted (& plan.reason))
      "\n")))

(define (arg-text [arg : (& d.LinkArg)]) : String
  (match arg
    [(LinkLiteral text) (str_cat.str-cat "  arg " (quoted text) "\n")]
    [(LinkCallerObjects) (string.copy "  objects\n")]
    [(LinkCallerOutput) (string.copy "  output\n")]))

;: Canonical, deterministic text of a discovered request: one fact per line
;: in schema order, strings quoted.
(define (render [request : (& d.LinuxDiscoveredImportRequest)]) : String
  (let
    [out : text_buf.TextBuf (text_buf.empty)]
    (text_buf.append!
      out
      (str_cat.str-cat
        "schema "
        (string.int->string (cast request.schema : i64))
        "\n"))
    (text_buf.append!
      out
      (str_cat.str-cat
        "probe-matrix "
        (string.int->string (cast probe-matrix-version : i64))
        "\n"))
    (text_buf.append!
      out
      (str_cat.str-cat "dialect " (d.dialect-name (& request.dialect)) "\n"))
    (text_buf.append!
      out
      (str_cat.str-cat "driver " (file-text (& request.driver)) "\n"))
    (text_buf.append!
      out
      (str_cat.str-cat "target " (quoted (& request.target-triple)) "\n"))
    (text_buf.append!
      out
      (str_cat.str-cat "version " (quoted (& request.driver-version)) "\n"))
    (text_buf.append!
      out
      (str_cat.str-cat "sysroot " (quoted (& request.sysroot)) "\n"))
    (text_buf.append!
      out
      (str_cat.str-cat "runtime " (runtime-text (& request.runtime)) "\n"))
    (text_buf.append!
      out
      (str_cat.str-cat "loader " (quoted (& request.loader)) "\n"))
    (for [i (iterator.range 0 (array-length request.program-dirs))]
      (text_buf.append!
        out
        (str_cat.str-cat
          "program-dir "
          (quoted (& (array-ref request.program-dirs i)))
          "\n")))
    (for [i (iterator.range 0 (array-length request.library-dirs))]
      (text_buf.append!
        out
        (str_cat.str-cat
          "library-dir "
          (quoted (& (array-ref request.library-dirs i)))
          "\n")))
    (text_buf.append! out (tool-text "assembler" (& request.assembler)))
    (text_buf.append! out (tool-text "linker" (& request.linker)))
    (text_buf.append! out (tool-text "archiver" (& request.archiver)))
    (for [i (iterator.range 0 (array-length request.plans))]
      (text_buf.append! out (plan-text (& (array-ref request.plans i)))))
    (text_buf.render out)))