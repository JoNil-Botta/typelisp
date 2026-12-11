;; `typelisp build`'s C-runtime link on Linux (C282). A program that names a
;; native library (`--link-lib`, `--link-search`, `--link-arg`) links into a
;; dynamic ET_EXEC through the internal dynamic link driver, under the
;; dyn-nonpie mode of a sealed toolchain profile: its start and end files,
;; runtime libraries, loader and PT_INTERP spelling, and its library search
;; roots. `acquire-profile` derives that profile from the configured C driver
;; by in-process discovery and import (about fifteen driver probes), which
;; run in the link's cancel scope; a persisted profile cached by driver
;; identity (#11469) replaces only that function. Before the link, every
;; sealed file's digest is checked against its profile row; the link then
;; reads the files again, so a change between the two is not caught (#11469
;; closes that window).
(import native_link_manifest_types as n)
(import toolchain_profile_probe as probe)
(import toolchain_profile_linux_discovery as discovery)
(import toolchain_profile_linux_discovery_types as d)
(import toolchain_profile_linux_discovery_import as discovery_import)
(import toolchain_profile_linux_import_types as t)
(import toolchain_profile_revalidate as rv)
(import linker_elf_dynamic_link as driver)
(import linker_elf_dynamic_bind as bind)
(import linker_elf_static as static_elf)
(import linker_script_subset as script)
(import stdlib.byte_buf)
(import stdlib.env)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.process)
(import stdlib.string)
(import stdlib.str_cat_runtime as cat)
(import stdlib.vector)
(import (vector.vector String) as svec)
(import (vector.vector bool) as bools)

;: A sealed profile and the machine-local bindings of its logical roots.
(defstruct SealedProfile
  (profile n.NativeToolchainProfile)
  (bindings rv.ToolchainRootBindings))

(defenum ProfileResult
  (Ok SealedProfile)
  (Err String)
  (Interrupted))

;: `Interrupted`: the link's cancel scope was interrupted while discovery
;: probed the C driver; the running probe tree was terminated.
(defenum LinkResult
  (:must-use)
  (Ok)
  (Err String)
  (Interrupted))

;: The link's cancel scope: `cancelled?` of `mask` reports a deferred
;: interrupt when `mask` is zero or more; -1 is no scope.
(defstruct CancelScope
  (mask i64)
  (cancelled? (-> i64 bool)))

(define (no-cancel-scope) : CancelScope
  (CancelScope -1 probe.never-cancelled))

(define (interrupted? [cancel : (& CancelScope)]) : bool
  (and (>= cancel.mask 0) (cancel.cancelled? cancel.mask)))

(define (discover
  [driver-path : (& str)]
  [dialect : d.LinuxDriverDialect]
  [scratch : (& str)]
  [cancel : (& CancelScope)]) : discovery.ResultLinuxDiscovery
  (discovery.discover
    (probe.native-link-discovery-authority cancel.mask cancel.cancelled?)
    driver-path
    dialect
    scratch
    (svec.new)
    (svec.new)))

;: The dyn-nonpie profile of the C driver at `driver-path`, a GCC- or
;: Clang-compatible x86-64 Linux driver, probed in a private directory beneath
;: `scratch`. The build declares no C runtime floor; 1.0 is the least the
;: importer admits and records.
(define (acquire-profile
  [driver-path : (& str)]
  [scratch : (& str)]
  [cancel : (& CancelScope)]) : ProfileResult
  (unless
    (fs.path-absolute? driver-path)
    (return
      (Err
        (cat.str-cat
          "the C driver `"
          (string.copy driver-path)
          "` is not an absolute path; it was not found on PATH (set TYPELISP_LINUX_CC or CC)"))))
  (let
    [request : d.LinuxDiscoveredImportRequest
      (match (discover driver-path (d.DialectGcc) scratch cancel)
        [(OkLinuxDiscovery found) found]
        [(ErrLinuxDiscovery gcc-why)
          (when (interrupted? cancel) (return (Interrupted)))
          (match (discover driver-path (d.DialectClang) scratch cancel)
            [(OkLinuxDiscovery found) found]
            [(ErrLinuxDiscovery clang-why)
              (when (interrupted? cancel) (return (Interrupted)))
              (return
                (Err
                  (cat.str-cat
                    "toolchain discovery of "
                    (string.copy driver-path)
                    " failed as a GCC driver: "
                    gcc-why
                    "; as a Clang driver: "
                    clang-why)))])])]
    (match (discovery_import.plan-import
      (& request)
      (n.RuntimeVersion (cast 1 : u32) (cast 0 : u32) (cast 0 : u32))
      "build")
      [(ErrImportPlan why)
        (Err (cat.str-cat "toolchain profile import failed: " why))]
      [(OkImportPlan planned)
        (match (discovery_import.import-plan (& planned))
          [(ErrImportRun why)
            (Err (cat.str-cat "toolchain profile import failed: " why))]
          [(OkImportRun run)
            (match run.outcome
              [(ErrLinuxImport error)
                (Err
                  (cat.str-cat
                    "toolchain profile import rejected "
                    error.field
                    ": "
                    error.detail))]
              [(OkLinuxImport result)
                (for [i (iterator.range 0 (array-length result.modes))]
                  (let
                    [outcome : (& result t.LinuxModeOutcome)
                      (& (array-ref result.modes i))]
                    (when
                      (match (& outcome.kind)
                        [(t.ModeDynNonPie) true]
                        [_ false])
                      (return
                        (match (& outcome.status)
                          [(ModeProfile profile _ _)
                            (Ok
                              (SealedProfile
                                (n.clone-native-toolchain-profile profile)
                                (rv.ToolchainRootBindings
                                  rv.bindings-version
                                  (rv.copy-roots (& planned.roots)))))]
                          [(ModeNotSupported _)
                            (Err
                              (cat.str-cat
                                "toolchain profile lacks the dyn-nonpie mode: "
                                (string.copy (& (array-ref planned.reasons 1)))))])))))
                (Err "toolchain profile lacks the dyn-nonpie mode")])])])))

;; The host path of a profile path: its root's binding joined with it.
(define (host-path [s : (& s SealedProfile)] [path : (& n.NativePathRef)]) : String
  (for [i (iterator.range 0 (array-length s.bindings.roots))]
    (let
      [root : (& s n.NativeRootBinding) (& (array-ref s.bindings.roots i))]
      (when
        (string.eq (& root.root-id) (& path.root-id))
        (return
          (if (string.eq (& path.relative) "")
            (string.copy (& root.host-path))
            (fs.path-join (& root.host-path) (& path.relative)))))))
  "")

(define (file-path [s : (& s SealedProfile)] [id : (& str)]) : String
  (for [i (iterator.range 0 (array-length s.profile.files))]
    (let
      [file : (& s n.ProfileFile) (& (array-ref s.profile.files i))]
      (when (string.eq (& file.id) id) (return (host-path s (& file.path))))))
  "")

(define (regular-file? [path : (& str)]) : bool
  (match (fs.try-file-metadata path)
    [(OkFsMetadata metadata)
      (fs.file-kind-regular? (fs.metadata-kind metadata))]
    [(ErrFsMetadata _) false]))

;; The ordered link inputs, each with its as-needed state, and the files a
;; linker script or a DSO's DT_NEEDED may name.
(defstruct Inputs
  (paths svec.Vec)
  (as-needed bools.Vec)
  (group-start i64)
  (group-end i64)
  (named svec.Vec)
  ;; The program's object, whose DWARF a debug link keeps.
  (object i64))

(define (push! [inputs : (&mut Inputs)] [path : String] [as-needed : bool]) : unit
  (svec.push-ref! (&mut inputs.paths) path)
  (bools.push-ref! (&mut inputs.as-needed) as-needed))

(define (position-rank [position : (& n.InputPosition)]) : i64
  (match position
    [(n.StartupInput) 0]
    [(or (n.DefaultInput) (n.RuntimeInput)) 1]
    [(n.EndInput) 2]))

;; The profile's input rows of `rank` (0 start files, 1 runtime libraries, 2
;; end files), in profile order.
(define (profile-rows!
  [inputs : (&mut Inputs)]
  [s : (& s SealedProfile)]
  [rank : i64]) : LinkResult
  (for [i (iterator.range 0 (array-length s.profile.inputs))]
    (let
      [row : (& s n.ProfileInput) (& (array-ref s.profile.inputs i))]
      (when
        (= (position-rank (& row.position)) rank)
        (let
          [path : String (file-path s (& row.file-id))]
          (when
            (string.eq (& path) "")
            (return
              (Err
                (cat.str-cat
                  "toolchain profile lacks the file of input row "
                  (string.copy (& row.file-id))))))
          (push! inputs path row.as-needed)))))
  (Ok))

;; `-lNAME` as GNU ld finds it: `libNAME.so`, then `libNAME.a`, in each
;; directory of `dirs` in order.
(define (find-library [dirs : (& svec.Vec)] [name : (& str)]) : String
  (for [i (iterator.range 0 (svec.len dirs))]
    (let
      [dir : String (svec.get dirs i "")]
      (for [suffix (iterator.range 0 2)]
        (let
          [path : String
            (fs.path-join
              (& dir)
              (&
                (cat.str-cat
                  "lib"
                  (string.copy name)
                  (if (= suffix 0)
                    ".so"
                    ".a"))))]
          (when (regular-file? (& path)) (return path))))))
  "")

(define (text-at? [bytes : (& byte_buf.ByteBuf)] [at : i64] [text : (& str)]) : bool
  (and
    (>= bytes.len (+ at (string.string-length text)))
    (all? [k (iterator.range 0 (string.string-length text))]
      (=
        (cast (array-ref bytes.slots (+ at k)) : i64)
        (cast (string.char-at text k) : i64)))))

;; Whether the file at `path` is a linker script: neither an ELF file nor an
;; `!<arch>` archive, judged by its first eight bytes alone.
(defenum HeadKind
  (Binary)
  (Script)
  (Unreadable String))

(define (head-kind [path : (& str)]) : HeadKind
  (match (io.file-open path (OpenRead))
    [(ErrIoFile why)
      (Unreadable (cat.str-cat (string.copy path) ": " (io.error-message why)))]
    [(OkIoFile handle)
      (let
        [kind : HeadKind
          (match (io.file-read-chunk (& handle) 8)
            [(ErrIoRead why)
              (Unreadable
                (cat.str-cat (string.copy path) ": " (io.error-message why)))]
            [(OkIoRead read)
              (let
                [head : byte_buf.ByteBuf (io.file-read-bytes read)]
                (if (or
                  (and
                    (> head.len 0)
                    (= (cast (array-ref head.slots 0) : i64) 127)
                    (text-at? (& head) 1 "ELF"))
                  (text-at? (& head) 0 "!<arch>\n"))
                  (Binary)
                  (Script)))])]
        (io.file-close handle)
        kind)]))

;; GNU ld's nesting bound for linker scripts.
(define max-script-depth : i64
  16)

(define (name-file! [inputs : (&mut Inputs)] [path : String]) : unit
  (unless
    (any? [k (iterator.range 0 (svec.len (& inputs.named)))]
      (string.eq (& (svec.get (& inputs.named) k "")) (& path)))
    (svec.push-ref! (&mut inputs.named) path)))

;; A file a linker script names: an absolute path as written; a bare name
;; (ncurses' `INPUT(libncursesw.so.6 -ltinfo)`) in each directory of `dirs`,
;; as GNU ld looks it up on its library search path; `-lNAME` as
;; `find-library` finds it.
(define (script-input-path
  [dirs : (& svec.Vec)]
  [input : (& script.LinkerScriptInput)]) : String
  (match input.kind
    [(script.Library) (find-library dirs (& input.name))]
    [(script.Path)
      (when
        (fs.path-absolute? (& input.name))
        (return (string.copy (& input.name))))
      (for [i (iterator.range 0 (svec.len dirs))]
        (let
          [path : String (fs.path-join (& (svec.get dirs i "")) (& input.name))]
          (when (regular-file? (& path)) (return path))))
      ""]))

;; A library that is a GNU linker script (glibc's libm.so, ncurses'
;; libncursesw.so) names further files: each becomes a named file the driver
;; resolves the script's inputs to, and is itself read when it is a script.
(define (script-files!
  [inputs : (&mut Inputs)]
  [dirs : (& svec.Vec)]
  [path : (& str)]
  [depth : i64]) : LinkResult
  (match (head-kind path)
    [(Unreadable why) (return (Err why))]
    [(Binary) (return (Ok))]
    [(Script) unit])
  (when
    (>= depth max-script-depth)
    (return
      (Err (cat.str-cat (string.copy path) ": linker scripts nest too deeply"))))
  (match (io.try-read-file path)
    [(ErrIoBytes why)
      (Err (cat.str-cat (string.copy path) ": " (io.error-message why)))]
    [(OkIoBytes bytes)
      (match (script.read-linker-script
        path
        (& bytes.slots)
        (& (script.default-limits)))
        [(Err why) (Err why.message)]
        [(Ok parsed)
          (for [i (iterator.range 0 parsed.inputs.len)]
            (let
              [input : (& parsed script.LinkerScriptInput)
                (& (array-ref parsed.inputs.slots i))]
              [found : String (script-input-path dirs input)]
              (when
                (string.eq (& found) "")
                (return
                  (Err
                    (cat.str-cat
                      (string.copy path)
                      ": cannot find "
                      (match input.kind
                        [(script.Library) "-l"]
                        [(script.Path) ""])
                      (string.copy (& input.name))
                      " in "
                      (joined dirs)))))
              (match (script-files! inputs dirs (& found) (+ depth 1))
                [(Err why) (return (Err why))]
                [_ unit])
              (name-file! inputs found)))
          (Ok)])]))

(define (suffix? [text : (& str)] [tail : (& str)]) : bool
  (let
    [at : i64 (- (string.string-length text) (string.string-length tail))]
    (and (>= at 0) (string.is-string-prefix-at text tail at))))

(define (joined [values : (& svec.Vec)]) : String
  (let
    [out : String ""]
    (for [i (iterator.range 0 (svec.len values))]
      (set!
        out
        (cat.str-cat
          out
          (if (= i 0)
            ""
            ", ")
          (svec.get values i ""))))
    out))

;; A `--link-arg` input path: an existing object, archive or shared object.
(define (input-path? [arg : (& str)]) : bool
  (and
    (regular-file? arg)
    (or
      (suffix? arg ".o")
      (suffix? arg ".a")
      (suffix? arg ".so")
      (string.contains arg ".so."))))

;; `-l` searches the declared search paths, then `library-path` (the
;; dispatch-time LIBRARY_PATH, as the C driver appended it to its own
;; library search path), then the profile's search roots.
(define (link-inputs
  [s : (& s SealedProfile)]
  [obj : (& str)]
  [libs : (& process.ProcessStringList)]
  [search-dirs : (& process.ProcessStringList)]
  [library-path : (& str)]
  [raw-args : (& process.ProcessStringList)]
  [archives : (& process.ProcessStringList)]) : (Tuple LinkResult Inputs)
  (let
    [inputs : Inputs (Inputs (svec.new) (bools.new) -1 -1 (svec.new) -1)]
    [dirs : svec.Vec (svec.new)]
    [listed : svec.Vec (env.path-split-with-separator-vec library-path ":")]
    (for [i (iterator.range 0 (process.args-count search-dirs))]
      (svec.push-ref!
        (&mut dirs)
        (string.copy (process.args-ref search-dirs i))))
    (for [i (iterator.range 0 (svec.len (& listed)))]
      (let
        [dir : String (svec.get (& listed) i "")]
        (unless (string.eq (& dir) "") (svec.push-ref! (&mut dirs) dir))))
    (for [i (iterator.range 0 (array-length s.profile.search-roots))]
      (let
        [root : (& s n.ProfileSearchRoot)
          (& (array-ref s.profile.search-roots i))]
        (svec.push-ref!
          (&mut dirs)
          (host-path
            s
            (&
              (n.NativePathRef
                (string.copy (& root.root-id))
                (string.copy (& root.relative))
                (n.ObjectFile)
                (n.UnspecifiedContent)))))))
    (match (profile-rows! (&mut inputs) s 0)
      [(Err why) (return (tuple (Err why) inputs))]
      [_ unit])
    (set! inputs.object (svec.len (& inputs.paths)))
    (push! (&mut inputs) (string.copy obj) false)
    ;; Libraries, raw arguments and archives form one group in the host
    ;; link's order: an archive may need a library named before it.
    (set! inputs.group-start (svec.len (& inputs.paths)))
    (for [i (iterator.range 0 (process.args-count libs))]
      (let
        [name : String (string.copy (process.args-ref libs i))]
        [path : String (find-library (& dirs) (& name))]
        (when
          (string.eq (& path) "")
          (return
            (tuple
              (Err
                (cat.str-cat
                  "cannot find -l"
                  name
                  ": no libNAME.so or libNAME.a in "
                  (joined (& dirs))
                  (if (= (array-length s.profile.search-roots) 0)
                    " (the toolchain profile declares no library search root)"
                    "")))
              inputs)))
        (match (script-files! (&mut inputs) (& dirs) (& path) 0)
          [(Err why) (return (tuple (Err why) inputs))]
          [_ unit])
        (push! (&mut inputs) path false)))
    ;; `--as-needed` holds for the program's later inputs; `--no-undefined`
    ;; is an executable's own rule.
    (let
      [as-needed : bool false]
      (for [i (iterator.range 0 (process.args-count raw-args))]
        (let
          [arg : String (string.copy (process.args-ref raw-args i))]
          (cond
            [(string.eq (& arg) "-Wl,--as-needed") (set! as-needed true)]
            [(string.eq (& arg) "-Wl,--no-as-needed") (set! as-needed false)]
            [(string.eq (& arg) "-Wl,--no-undefined") unit]
            [(input-path? (& arg)) (push! (&mut inputs) arg as-needed)]
            [else
              (return
                (tuple
                  (Err
                    (cat.str-cat
                      "--link-arg `"
                      arg
                      "` has no internal dynamic-link rendering: only an existing object, archive or shared object path, -Wl,--as-needed, -Wl,--no-as-needed and -Wl,--no-undefined are linked"))
                  inputs))])))
      (for [i (iterator.range 0 (process.args-count archives))]
        (push!
          (&mut inputs)
          (string.copy (process.args-ref archives i))
          as-needed)))
    (set! inputs.group-end (svec.len (& inputs.paths)))
    (match (profile-rows! (&mut inputs) s 1)
      [(Err why) (return (tuple (Err why) inputs))]
      [_ unit])
    (match (profile-rows! (&mut inputs) s 2)
      [(Err why) (return (tuple (Err why) inputs))]
      [_ unit])
    ;; The profile's shared objects and loader, which DT_NEEDED may name.
    (for [i (iterator.range 0 (array-length s.profile.files))]
      (let
        [file : (& s n.ProfileFile) (& (array-ref s.profile.files i))]
        (match file.path.kind
          [(or (n.SharedObjectFile) (n.RuntimeFile))
            (let
              [path : String (host-path s (& file.path))]
              (unless
                (any? [k (iterator.range 0 (svec.len (& inputs.paths)))]
                  (string.eq (& (svec.get (& inputs.paths) k "")) (& path)))
                (svec.push-ref! (&mut inputs.named) path)))]
          [_ unit])))
    (tuple (Ok) inputs)))

(define (bool-array [values : (& bools.Vec)]) : (__tl_dyn-array bool)
  (let
    [out : (__tl_dyn-array bool) (__tl_make-array bool values.len)]
    (for [i (iterator.range 0 values.len)]
      (set! (array-ref out i) (array-ref values.slots i)))
    out))

(define (to-array [values : (& svec.Vec)]) : (__tl_dyn-array String)
  (let
    [out : (__tl_dyn-array String) (__tl_make-array String (svec.len values))]
    (for [i (iterator.range 0 (svec.len values))]
      (set! (array-ref out i) (svec.get values i "")))
    out))

;; Hardening policy (C282): a native dynamic executable has RELRO unless its
;; profile explicitly says norelro, so it never has less hardening than the
;; host `cc` link it replaces, whose GNU ld applies `-z relro` by default. A v1
;; profile cannot say norelro (discovery rejects `-z norelro`); an off row only
;; means the driver left RELRO to the linker's default. The loader writes
;; RELRO as full RELRO, with BIND_NOW.
(define (relro-default) : n.NativeLinkEvent
  (n.NativeLinkEvent
    (cast 0 : u64)
    "build.hardening.relro"
    (n.CommandLineOrigin (cast 0 : u64))
    (n.Control
      (n.HardeningControl
        (n.HardeningRow
          (n.Relro)
          (n.Required)
          "typelisp.native-link.hardening.v1"
          (string.copy (& n.elf-full-relro-contract)))))))

;; Gate-only (scripts/verify-elf-dynamic-image.sh): when this variable names
;; a path prefix, a successful link also keeps its object as `<prefix>.o` and
;; writes the GNU ld arguments of its ordered inputs to `<prefix>.link-inputs`,
;; one per line, so the gate links the same inputs with ld.lld.
(define link-inputs-variable : String
  "TYPELISP_TEST_LINK_INPUTS")

(define (write-link-inputs!
  [prefix : (& str)]
  [obj : (& str)]
  [inputs : (& Inputs)]) : LinkResult
  (let
    [copy : String (cat.str-cat (string.copy prefix) ".o")]
    [text : String ""]
    (match (io.try-read-file obj)
      [(ErrIoBytes why) (return (Err (io.error-message why)))]
      [(OkIoBytes bytes)
        (match (io.try-write-file (& copy) (byte_buf.as-bytes (& bytes)))
          [(ErrIoUnit why) (return (Err (io.error-message why)))]
          [(OkIoUnit) unit])])
    (for [i (iterator.range 0 (svec.len (& inputs.paths)))]
      (let
        [as-needed : bool (array-ref inputs.as-needed.slots i)]
        [group : bool (< inputs.group-start inputs.group-end)]
        (when
          (and group (= i inputs.group-start))
          (set! text (cat.str-cat text "--start-group\n")))
        (when as-needed (set! text (cat.str-cat text "--as-needed\n")))
        (set!
          text
          (cat.str-cat
            text
            (if (= i inputs.object)
              (string.copy (& copy))
              (svec.get (& inputs.paths) i ""))
            "\n"))
        (when as-needed (set! text (cat.str-cat text "--no-as-needed\n")))
        (when
          (and group (= (+ i 1) inputs.group-end))
          (set! text (cat.str-cat text "--end-group\n")))))
    (match (io.try-write-file
      (& (cat.str-cat (string.copy prefix) ".link-inputs"))
      (byte_buf.str-as-bytes (& text)))
      [(ErrIoUnit why) (Err (io.error-message why))]
      [(OkIoUnit) (Ok)])))

;: Link `obj` with the C runtime, the libraries, raw input paths and archives
;: into the dynamic ET_EXEC `out`, under the dyn-nonpie profile of the C
;: driver at `driver-path`; `debug?` keeps the program object's DWARF (the
;: dependency archives' is stripped: one compilation unit is linked).
;: `library-path` is the dispatch-time LIBRARY_PATH. Discovery's probes run
;: in `cancel`: an interrupt terminates the running probe and returns
;: `Interrupted`.
(define (link!
  [driver-path : (& str)]
  [scratch : (& str)]
  [obj : (& str)]
  [out : (& str)]
  [libs : (& process.ProcessStringList)]
  [search-dirs : (& process.ProcessStringList)]
  [library-path : (& str)]
  [raw-args : (& process.ProcessStringList)]
  [archives : (& process.ProcessStringList)]
  [debug? : bool]
  [cancel : (& CancelScope)]) : LinkResult
  (let
    [sealed : SealedProfile
      (match (acquire-profile driver-path scratch cancel)
        [(Ok value) value]
        [(Err why) (return (Err why))]
        [(Interrupted) (return (Interrupted))])]
    ;; A digest check of every sealed file against its row; the link reads
    ;; the files again afterwards (#11469 closes that window).
    (match (rv.revalidate
      (& sealed.bindings)
      (& (rv.profile-seals (& sealed.profile)))
      false
      rv.max-total-bytes)
      [(InventoryRejected why)
        (return
          (Err
            (cat.str-cat
              "toolchain profile file changed since it was sealed: "
              (rv.rejection-text (& why)))))]
      [_ unit])
    (let
      [planned : (Tuple LinkResult Inputs)
        (link-inputs
          (& sealed)
          obj
          libs
          search-dirs
          library-path
          raw-args
          archives)]
      [inputs : Inputs (tuple-ref planned 1)]
      (match (tuple-ref planned 0)
        [(Err why) (return (Err why))]
        [_ unit])
      (let
        [request : driver.Request
          (driver.Request
            (bind.Policy
              (bind.DynamicExec)
              false
              true
              (bind.ExportReferenced)
              (__tl_make-array String 0))
            (n.NativeLinkSemanticInput
              (n.NativeLinkManifest
                (cast 1 : u32)
                (cast 0 : u32)
                (n.LinuxX86_64)
                (string.copy (& sealed.profile.target-triple))
                (n.SysVAMD64)
                (n.DynamicExecutable)
                "typelisp.build"
                (n.ProfileIdentity
                  (string.copy (& sealed.profile.id))
                  sealed.profile.version
                  (n.ContentIdentity (cast 1 : u32) (make-array u8 32)))
                (n.HermeticInputs)
                (__tl_make-array n.LogicalRoot 0)
                (__tl_make-array (relro-default)))
              sealed.profile)
            (to-array (& inputs.paths))
            (bool-array (& inputs.as-needed))
            inputs.group-start
            inputs.group-end
            (to-array (& inputs.named))
            "_start"
            (if debug?
              inputs.object
              -1))]
        (match (driver.link (& request))
          [(Err why) (Err why)]
          [(Ok image)
            (let
              [bytes : byte_buf.ByteBuf (byte_buf.from-array image.bytes)]
              (match (static_elf.publish out (byte_buf.as-bytes (& bytes)))
                [(Ok)
                  (let
                    [prefix : String (env.var-value link-inputs-variable)]
                    ;; The image is published: a sidecar failure only warns.
                    (unless
                      (string.eq (& prefix) "")
                      (match (write-link-inputs! (& prefix) obj (& inputs))
                        [(Err why)
                          (let
                            [warning : String
                              (cat.str-cat
                                "warning: "
                                (string.copy (& link-inputs-variable))
                                " sidecar not written: "
                                why
                                "\n")]
                            (io.stderr-write
                              (byte_buf.str-as-bytes (& warning))))]
                        [_ unit]))
                    (Ok))]
                [(Err why) (Err why)]))])))))