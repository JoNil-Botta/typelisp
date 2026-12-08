;# Execute external tool plans on GNU/Linux. Immediately before the spawn, every
;# bound tool is rehashed against its sealed identity and every input is
;# reopened beneath its bound root (openat2, no symlinks or `..`), checked for
;# its ELF/archive shape and, when the plan names one, its exact digest. Any
;# mismatch returns `NotRun` and nothing is spawned. The child gets exactly the
;# plan's environment rows.
;#
;# The tool then reopens these paths itself, so this is a check-then-use
;# boundary, not through-use sealing; #7508 owns binding the admitted bytes
;# through the spawn.
(import external_link_plan as plan)
(import native_link_manifest_types as n)
(import native_link_manifest_builder as builder)
(import native_link_manifest_core as core)
(import native_link_manifest_profiles as profiles)
(import stdlib.byte_buf)
(import stdlib.crypto_sha256 as sha)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.process)
(import stdlib.string)
(import stdlib.str_cat)
(import stdlib.vector)
(import (vector.vector String) as svec)
(cfg (not windows) (import stdlib.fs_rooted_linux as lx))

(defenum ExternalVerify
  (ExternalVerified)
  (ExternalStale String))

(defenum ExternalAdmit
  (ExternalAdmitted plan.ExternalToolBinding)
  (ExternalAdmitFailed String))

(defenum ExternalRun
  (ExternalRan process.ProcessOutput)
  (ExternalNotRun String)
  (ExternalSpawnFailed String))

(defstruct FileDigest
  (error String)
  (sha256 (Array u8 32))
  (head (Array u8 8))
  (head-length i64))

(define (failed-digest [error : String]) : FileDigest
  (FileDigest error (make-array u8 32) (make-array u8 8) 0))

(define (finish-digest
  [state : (&mut state sha.Sha256State)]
  [digest : (&mut d FileDigest)]) : unit
  (match (sha.finalize! state)
    [(sha.Sha256FinalizeOk value)
      (set! digest.sha256 (sha.digest-bytes (& value)))]
    [_ (set! digest.error "digest failed")]))

(define (remember-head! [digest : (&mut d FileDigest)] [data : (& data bytes)]) : unit
  (let
    [i : i64 0]
    (while (and (< digest.head-length 8) (< i (byte_buf.bytes-length data)))
      (set!
        (array-ref digest.head digest.head-length)
        (byte_buf.bytes-ref data i))
      (set! digest.head-length (+ digest.head-length 1))
      (set! i (+ i 1)))))

;: Tools are hashed through their absolute path, as execve resolves it.
(define (digest-tool [path : (& path str)]) : FileDigest
  (match (io.try-read-file path)
    [(ErrIoBytes error)
      (failed-digest
        (str_cat.str-cat "cannot read tool: " (io.error-message error)))]
    [(OkIoBytes contents)
      (let
        [digest : FileDigest (failed-digest "")]
        [state : sha.Sha256State (sha.new)]
        (remember-head! (&mut digest) (byte_buf.as-bytes (& contents)))
        (match (sha.update! (&mut state) (byte_buf.as-bytes (& contents)))
          [(sha.Sha256UpdateOk) (finish-digest (&mut state) (&mut digest))]
          [_ (set! digest.error "digest failed")])
        digest)]))

(cfg
  (not windows)
  (define (digest-read-file [file : (&mut f lx.FsLinuxRootedReadFile)]) : FileDigest
    (let
      [digest : FileDigest (failed-digest "")]
      [state : sha.Sha256State (sha.new)]
      (while true
        (let
          [chunk
            (lx.linux-rooted-read-file-chunk!
              file
              65536
              lx.linux-rooted-never-cancelled)]
          (unless
            (lx.linux-rooted-result-ok? chunk.operation)
            (return (failed-digest "input read failed")))
          (remember-head! (&mut digest) (byte_buf.as-bytes (& chunk.bytes)))
          (match (sha.update! (&mut state) (byte_buf.as-bytes (& chunk.bytes)))
            [(sha.Sha256UpdateOk) unit]
            [_ (return (failed-digest "digest failed"))])
          (when chunk.eof (break))))
      (finish-digest (&mut state) (&mut digest))
      digest)))

;; Walk `relative` one component at a time beneath `dir`.
(cfg
  (not windows)
  (define (digest-beneath
    [dir : (& dir lx.FsLinuxRootedDirectory)]
    [relative : (& rel str)]
    [start : i64]) : FileDigest
    (let
      [end : i64 (string.index-of-byte relative start (cast '/' : u8))]
      (if (< end 0)
        (with
          ([file
              (lx.linux-rooted-reopen-file
                dir
                (&
                  (string.substring
                    relative
                    start
                    (- (string.string-length relative) start)))
                lx.linux-rooted-never-cancelled)
              lx.cleanup-linux-rooted-read-file])
          (if (lx.linux-rooted-result-ok?
            (lx.linux-rooted-read-file-result (& file)))
            (digest-read-file (&mut file))
            (failed-digest
              "input is missing, not a regular file, or escapes its root")))
        (with
          ([child
              (lx.linux-rooted-reopen-directory
                dir
                (& (string.substring relative start (- end start)))
                lx.linux-rooted-never-cancelled)
              lx.cleanup-linux-rooted-directory])
          (if (lx.linux-rooted-result-ok?
            (lx.linux-rooted-directory-result (& child)))
            (digest-beneath (& child) relative (+ end 1))
            (failed-digest "input directory is missing or escapes its root")))))))

(cfg
  (not windows)
  (define (digest-input [check : (& c plan.ExternalFileCheck)]) : FileDigest
    (with
      ([root
          (lx.linux-rooted-open-root
            (& check.root-host)
            lx.linux-rooted-never-cancelled)
          lx.cleanup-linux-rooted-directory])
      (if (lx.linux-rooted-result-ok?
        (lx.linux-rooted-directory-result (& root)))
        (digest-beneath (& root) (& check.relative) 0)
        (failed-digest "input root cannot be opened")))))

(cfg
  windows
  (define (digest-input [_check : (& c plan.ExternalFileCheck)]) : FileDigest
    (failed-digest "external tool plans run only on GNU/Linux")))

(define (same-content?
  [expected : (& e n.ExpectedContent)]
  [digest : (& d FileDigest)]) : bool
  (match expected
    [(n.UnspecifiedContent) true]
    [(n.ExactContent identity)
      (and
        (= identity.algorithm-version (cast 1 : u32))
        (all? [i (iterator.range 0 32)]
          (= (array-ref identity.sha256 i) (array-ref digest.sha256 i))))]))

(define (head-is?
  [digest : (& d FileDigest)]
  [magic : (& m (Array u8 8))]
  [count : i64]) : bool
  (and
    (>= digest.head-length count)
    (all? [i (iterator.range 0 count)]
      (= (array-ref digest.head i) (array-ref magic i)))))

;: ELF objects and shared objects start with 7f 'E' 'L' 'F'; archives with
;: "!<arch>\n".
(define (shape-ok?
  [shape : (& s plan.ExternalFileShape)]
  [digest : (& d FileDigest)]) : bool
  (match shape
    [(plan.ElfFile)
      (head-is?
        digest
        (&
          (array
            (cast 127 : u8)
            (cast 69 : u8)
            (cast 76 : u8)
            (cast 70 : u8)
            (cast 0 : u8)
            (cast 0 : u8)
            (cast 0 : u8)
            (cast 0 : u8)))
        4)]
    [(plan.ArchiveFile)
      (head-is?
        digest
        (&
          (array
            (cast 33 : u8)
            (cast 60 : u8)
            (cast 97 : u8)
            (cast 114 : u8)
            (cast 99 : u8)
            (cast 104 : u8)
            (cast 62 : u8)
            (cast 10 : u8)))
        8)]
    [(plan.AnyFile) true]))

(define (verify-tool [tool : (& t plan.ExternalToolBinding)]) : ExternalVerify
  (let
    [digest : FileDigest (digest-tool (& tool.host-path))]
    (cond
      [(not (string.eq (& digest.error) ""))
        (ExternalStale
          (str_cat.str-cat (string.copy (& tool.host-path)) ": " digest.error))]
      [(not (same-content? (& tool.content) (& digest)))
        (ExternalStale
          (str_cat.str-cat
            (string.copy (& tool.host-path))
            ": tool bytes differ from the sealed identity"))]
      [else (ExternalVerified)])))

;: Recheck every tool and input of `step`. Nothing is spawned here.
(define (verify [step : (& s plan.ExternalStep)]) : ExternalVerify
  (match (verify-tool (& step.tool))
    [(ExternalStale why) (return (ExternalStale why))]
    [_ unit])
  (for [i (iterator.range 0 (array-length (& step.helpers)))]
    (match (verify-tool (& (array-ref step.helpers i)))
      [(ExternalStale why) (return (ExternalStale why))]
      [_ unit]))
  (for [i (iterator.range 0 step.input-count)]
    (let
      [check : (& s plan.ExternalFileCheck) (& (array-ref step.inputs i))]
      [digest : FileDigest (digest-input check)]
      [name : String
        (str_cat.str-cat
          (string.copy (& check.root-host))
          "/"
          (string.copy (& check.relative)))]
      (cond
        [(not (string.eq (& digest.error) ""))
          (return (ExternalStale (str_cat.str-cat name ": " digest.error)))]
        [(not (shape-ok? (& check.shape) (& digest)))
          (return
            (ExternalStale
              (str_cat.str-cat name ": input kind does not match its file")))]
        [(not (same-content? (& check.content) (& digest)))
          (return
            (ExternalStale
              (str_cat.str-cat
                name
                ": input bytes differ from the manifest identity")))]
        [else unit])))
  (ExternalVerified))

;: Seal a configured tool by its current bytes. The path must be absolute.
(define (admit-tool [flavor : plan.ExternalToolFlavor] [path : (& path str)]) : ExternalAdmit
  (when
    (not (string.is-string-prefix-at path "/" 0))
    (return
      (ExternalAdmitFailed
        (str_cat.str-cat
          "tool '"
          (string.copy path)
          "' is not an absolute path"))))
  (let
    [digest : FileDigest (digest-tool path)]
    (if (string.eq (& digest.error) "")
      (ExternalAdmitted
        (plan.ExternalToolBinding
          flavor
          (string.copy path)
          (n.ExactContent (n.ContentIdentity (cast 1 : u32) digest.sha256))))
      (ExternalAdmitFailed
        (str_cat.str-cat (string.copy path) ": " digest.error)))))

;: The process command for `step`: argv as planned and exactly its env rows.
(define (command [step : (& s plan.ExternalStep)]) : process.ProcessCommand
  (let
    [env : process.ProcessEnvList (process.env-empty)]
    [i : i64 (- (array-length (& step.env)) 1)]
    (while (>= i 0)
      (set!
        env
        (process.env-cons
          (string.copy (& (array-ref step.env i).name))
          (string.copy (& (array-ref step.env i).value))
          env))
      (set! i (- i 1)))
    (process.command-with-exact-env-list
      (process.command
        (string.copy (& step.tool.host-path))
        (process.args-from-string-vec (& step.argv)))
      env)))

;: Verify, then spawn. A stale binding returns `ExternalNotRun` with zero spawns.
(define (run [step : (& s plan.ExternalStep)]) : ExternalRun
  (match (verify step)
    [(ExternalStale why) (return (ExternalNotRun why))]
    [_ unit])
  (match (process.output (command step))
    [(OkProcessOutput output) (ExternalRan output)]
    [(ErrProcessOutput error)
      (ExternalSpawnFailed (process.error-message error))]))

(defenum ExternalHostCommand
  (ExternalHostReady process.ProcessCommand)
  (ExternalHostRejected String))

;: Logical root and relative name of a host path: its directory and basename.
(define (host-root [path : (& p str)]) : (Tuple String String)
  (let
    [i : i64 (- (string.string-length path) 1)]
    (while (and (>= i 0) (!= (string.string-ref path i) '/'))
      (set! i (- i 1)))
    (cond
      [(< i 0) (tuple "." (string.copy path))]
      [(= i 0)
        (tuple "/" (string.substring path 1 (- (string.string-length path) 1)))]
      [else
        (tuple
          (string.substring path 0 i)
          (string.substring
            path
            (+ i 1)
            (- (string.string-length path) (+ i 1))))])))

(define (host-file!
  [events : (&mut e builder.NativeEventBuilder)]
  [roots : (&mut r (__tl_dyn-array n.NativeRootBinding))]
  [logical : (&mut l (__tl_dyn-array n.LogicalRoot))]
  [index : i64]
  [path : (& p str)]
  [kind : n.NativeFileKind]
  [origin : n.NativeLinkProvenance]) : unit
  (let
    [split : (Tuple String String) (host-root path)]
    [id : String (str_cat.str-cat "input" (string.int->string index))]
    (set!
      (array-ref roots index)
      (n.NativeRootBinding (string.copy (& id)) (tuple-ref split 0)))
    (set!
      (array-ref logical index)
      (n.LogicalRoot (string.copy (& id)) (n.UnspecifiedContent)))
    (builder.append!
      events
      origin
      (n.FileInput
        (n.NativePathRef id (tuple-ref split 1) kind (n.UnspecifiedContent))))))

;: The freestanding GNU/Linux executable link of a source or package build:
;: the object, then every dependency archive in one ordered group, under the
;: compiler-owned freestanding profile. The configured linker is sealed by
;: its bytes; its configured env rows are the child's whole environment.
;: With `verify?`, tool and inputs are rechecked immediately before use.
(define (freestanding-command
  [linker : (& t str)]
  [env : (& v process.ProcessEnvList)]
  [object : (& o str)]
  [archives : (& a process.ProcessStringList)]
  [output : (& out str)]
  [verify? : bool]) : ExternalHostCommand
  (let
    [count : i64 (+ 1 (process.args-count archives))]
    [profile : n.NativeToolchainProfile
      (profiles.freestanding-profile (n.LinuxX86_64))]
    [kind : n.NativeOutputKind (n.FreestandingStaticExecutable)]
    [limits : core.NativeLinkLimits (core.default-limits)]
    [events : builder.NativeEventBuilder (builder.event-builder (+ count 20))]
    [roots : (__tl_dyn-array n.NativeRootBinding)
      (__tl_make-array n.NativeRootBinding count)]
    [logical : (__tl_dyn-array n.LogicalRoot)
      (__tl_make-array n.LogicalRoot count)]
    [rows : (__tl_dyn-array plan.ExternalEnvRow)
      (__tl_make-array plan.ExternalEnvRow (process.env-count env))]
    [base : String (tuple-ref (host-root linker) 1)]
    (host-file!
      (&mut events)
      (&mut roots)
      (&mut logical)
      0
      object
      (n.ObjectFile)
      (n.ArtifactOrigin
        "typelisp.external-executable"
        "native-object"
        (cast 0 : u64)))
    (when
      (> count 1)
      (builder.append!
        (&mut events)
        (n.ArtifactOrigin
          "typelisp.external-executable"
          "dependency-group"
          (cast 0 : u64))
        (n.BeginGroup (cast 1 : u64)))
      (for [i (iterator.range 1 count)]
        (host-file!
          (&mut events)
          (&mut roots)
          (&mut logical)
          i
          (& (process.args-ref archives (- i 1)))
          (n.StaticArchiveFile)
          (n.ArtifactOrigin
            "typelisp.external-executable"
            "dependency-archive"
            (cast i : u64))))
      (builder.append!
        (&mut events)
        (n.ArtifactOrigin
          "typelisp.external-executable"
          "dependency-group"
          (cast 1 : u64))
        (n.EndGroup (cast 1 : u64))))
    (builder.append-controls-with-section-gc!
      (&mut events)
      (& profile)
      (& kind)
      (n.CollectUnusedSections)
      (builder.ExplicitSectionGcOrigin
        (n.CompilerRuntimeOrigin
          "typelisp.external-link.section-gc"
          (cast 0 : u64)))
      (& limits))
    (for [i (iterator.range 0 (process.env-count env))]
      (set!
        (array-ref rows i)
        (plan.ExternalEnvRow
          (process.env-name-ref env i)
          (process.env-value-ref env i))))
    (let
      [input : n.NativeLinkSemanticInput
        (match (builder.finish
          events
          (& profile)
          kind
          "typelisp.external-executable"
          logical
          (n.HermeticInputs)
          (& limits))
          [(builder.BuiltManifest manifest)
            (n.NativeLinkSemanticInput manifest profile)]
          [(builder.BuildRejected why) (return (ExternalHostRejected why))])]
      [tool : plan.ExternalToolBinding
        (match (admit-tool
          (if (or (string.eq (& base) "ld.lld") (string.eq (& base) "lld"))
            (plan.LldElf)
            (plan.GnuLd))
          linker)
          [(ExternalAdmitted binding) binding]
          [(ExternalAdmitFailed why) (return (ExternalHostRejected why))])]
      [request : plan.ExternalLinkRequest
        (plan.ExternalLinkRequest
          input
          roots
          tool
          (__tl_make-array plan.ExternalToolBinding 0)
          rows
          (string.copy output))]
      (match (plan.render (& request))
        [(plan.ExternalRejected why)
          (ExternalHostRejected (plan.rejection-text (& why)))]
        [(plan.ExternalPlanned step)
          (when
            verify?
            (match (verify (& step))
              [(ExternalStale why) (return (ExternalHostRejected why))]
              [_ unit]))
          (ExternalHostReady (command (& step)))]))))