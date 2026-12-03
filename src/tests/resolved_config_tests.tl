(import native_tool_config_core as native_tools)
(import cli_option_core as cli)
(import compiler_target_cfg_core as target_cfg)
(import compiler_load as load)
(import stdlib.env)
(import stdlib.byte_buf)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.process)
(import build_run_core as native)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String) as svec)
(import (vector.vector load.ResolvedCompilerOrigin core) as origin_vec)

(define (config-test-check [ok : bool] [message : String]) : unit
  (unless ok (io.panic message)))

(define (config-test-options
  [target : target_cfg.CompilerTargetCfg]
  [level : i64]) : cli.CliCompileOptions
  (let
    [options : cli.CliCompileOptions (cli.cli-compile-options)]
    (set! options.target target)
    (set! options.opt-level level)
    options))

(test
  resolved-config-precedence
  (let
    [options : cli.CliCompileOptions (config-test-options Linux 0)]
    [settings : load.CompilerPkgSettings (load.compiler-pkg-settings-empty)]
    [builtin : load.ResolvedCompilerConfig
      (load.compiler-pkg-resolve-root-config (& settings) "." (& options))]
    (set! options.has-target true)
    (set! options.has-opt-level true)
    (let
      [explicit : load.ResolvedCompilerConfig
        (load.compiler-pkg-resolve-root-config (& settings) "." (& options))]
      (config-test-check
        (load.resolved-compiler-values-equal?
          (& builtin.values)
          (& explicit.values))
        "explicit defaults must have equal effective values")
      (config-test-check
        (match builtin.origins.target
          [(Builtin) true]
          [_ false])
        "default target origin")
      (config-test-check
        (match explicit.origins.target
          [(Invocation) true]
          [_ false])
        "explicit target origin"))
    (set! options.has-target false)
    (set! options.has-opt-level false)
    (set! settings.target Windows)
    (set! settings.has-target true)
    (set! settings.dev.opt-level 1)
    (set! settings.dev.debug true)
    (set! settings.dev.has-debug true)
    (svec.push-ref! (&mut settings.project.cfgs) "project")
    (svec.push-ref! (&mut settings.windows.cfgs) "target")
    (svec.push-ref! (&mut options.cfgs) "invocation")
    (let
      [project : load.ResolvedCompilerConfig
        (load.compiler-pkg-resolve-root-config (& settings) "." (& options))]
      [origins (origin_vec.view (& project.origins.cfgs))]
      (config-test-check
        (and
          (match project.origins.target
            [(ManifestProject) true]
            [_ false])
          (match project.origins.opt-level
            [(ManifestProfile) true]
            [_ false])
          (match project.origins.debug
            [(ManifestProfile) true]
            [_ false])
          (match origins
            [(slice (Invocation) (ManifestTarget) (ManifestProject)) true]
            [_ false])
          (= project.values.opt-level 1)
          project.values.debug
          (string.eq (svec.get (& project.values.cfgs) 0 "") "invocation")
          (string.eq (svec.get (& project.values.cfgs) 1 "") "target")
          (string.eq (svec.get (& project.values.cfgs) 2 "") "project"))
        "project, target, profile and invocation layers"))
    (set! options.has-opt-level true)
    (let
      [explicit : load.ResolvedCompilerConfig
        (load.compiler-pkg-resolve-root-config (& settings) "." (& options))]
      (config-test-check
        (and
          (= explicit.values.opt-level 0)
          (match explicit.origins.opt-level
            [(Invocation) true]
            [_ false]))
        "invocation wins over named profile"))))

(test
  resolved-config-dependency-target-origin
  (let
    [options : cli.CliCompileOptions (config-test-options Linux 0)]
    [settings : load.CompilerPkgSettings (load.compiler-pkg-settings-empty)]
    (set! settings.has-target true)
    (set! settings.target Windows)
    (svec.push-ref! (&mut settings.linux.cfgs) "linux-dependency")
    (let
      [dependency : load.ResolvedCompilerConfig
        (load.compiler-pkg-resolve-dependency-config
          (& settings)
          "."
          (& options))]
      (config-test-check
        (and
          (match dependency.values.target
            [(Linux) true]
            [_ false])
          (match dependency.origins.target
            [(GraphTarget) true]
            [_ false])
          (svec.contains? (& dependency.values.cfgs) "linux-dependency"))
        "the graph target overrides a dependency manifest's default target"))))

(test
  resolved-config-environment-snapshot
  (let
    [variable : String "TYPELISP_STDLIB_ROOT"]
    [saved : env.EnvMaybeString (env.get (& variable))]
    [_old : bool (env.set! (& variable) "old-stdlib")]
    [options : cli.CliCompileOptions (config-test-options Linux 0)]
    [_new : bool (env.set! (& variable) "new-stdlib")]
    [settings : load.CompilerPkgSettings (load.compiler-pkg-settings-empty)]
    [_root : unit
      (svec.push-ref! (&mut settings.project.stdlib-roots) "project-stdlib")]
    [snapshot : load.ResolvedCompilerConfig
      (load.compiler-pkg-resolve-root-config (& settings) "." (& options))]
    [current : load.ResolvedCompilerConfig
      (load.compiler-pkg-resolve-root-config
        (& settings)
        "."
        (& (config-test-options Linux 0)))]
    [origins (origin_vec.view (& snapshot.origins.stdlib-roots))]
    (match saved
      [(EnvSomeString value)
        (env.set! (& variable) (& value))
        unit]
      [(EnvNoString)
        (env.unset! (& variable))
        unit])
    (config-test-check
      (and
        (match origins
          [(slice (ManifestProject) (Environment)) true]
          [_ false])
        (string.eq
          (fs.basename (& (svec.get (& snapshot.values.stdlib-roots) 0 "")))
          "project-stdlib")
        (string.eq
          (fs.basename (& (svec.get (& snapshot.values.stdlib-roots) 1 "")))
          "old-stdlib")
        (string.eq
          (fs.basename (& (svec.get (& current.values.stdlib-roots) 1 "")))
          "new-stdlib"))
      "stdlib fallback and later invocations must use their own environment snapshots")))

(test
  resolved-compiler-cache-effects
  (config-test-check
    (=
      (load.resolved-compiler-field-count)
      (comptime (enum-variant-count (type load.ResolvedCompilerField))))
    "every resolved compiler field must have a cache effect")
  (let
    [target : load.ResolvedCompilerEffects
      (load.resolved-compiler-field-effects Target)]
    [backend : load.ResolvedCompilerEffects
      (load.resolved-compiler-field-effects BackendMode)]
    [opt-level : load.ResolvedCompilerEffects
      (load.resolved-compiler-field-effects OptLevel)]
    [stdlib-roots : load.ResolvedCompilerEffects
      (load.resolved-compiler-field-effects StdlibRoots)]
    [cfgs : load.ResolvedCompilerEffects
      (load.resolved-compiler-field-effects Cfg)]
    [debug : load.ResolvedCompilerEffects
      (load.resolved-compiler-field-effects Debug)]
    [profile : load.ResolvedCompilerEffects
      (load.resolved-compiler-field-effects Profile)]
    (config-test-check
      (and
        target.frontend
        target.runtime-lower
        target.runtime-codegen
        target.artifact-lookup
        backend.runtime-lower
        backend.runtime-codegen
        backend.tlci-catalog
        opt-level.runtime-lower
        opt-level.runtime-optimize
        opt-level.runtime-codegen
        stdlib-roots.discovery
        cfgs.frontend
        cfgs.runtime-codegen
        debug.frontend
        debug.runtime-lower
        debug.runtime-optimize
        debug.runtime-codegen
        profile.artifact-lookup
        (not
          (or
            backend.frontend
            opt-level.frontend
            profile.frontend
            profile.runtime-codegen)))
      "config fields must be classified by their consumers")))

(test
  resolved-source-config-command-defaults
  (let
    [options : cli.CliCompileOptions (config-test-options Linux 1)]
    [_cfg : unit (svec.push-ref! (&mut options.cfgs) "source-feature")]
    [_duplicate : unit (svec.push-ref! (&mut options.cfgs) "source-feature")]
    [resolved : load.ResolvedCompilerConfig
      (load.compiler-resolve-source-config (& options))]
    (config-test-check
      (and
        (= resolved.values.opt-level 1)
        (match resolved.origins.opt-level
          [(Builtin) true]
          [_ false])
        (= (svec.len (& resolved.values.cfgs)) 1)
        (string.eq (svec.get (& resolved.values.cfgs) 0 "") "source-feature"))
      "a source command keeps its default level and sees the effective cfg set")))

(define (config-test-restore-env [name : (& str)] [saved : env.EnvMaybeString]) : unit
  (match saved
    [(EnvSomeString value)
      (env.set! name (& value))
      unit]
    [(EnvNoString)
      (env.unset! name)
      unit]))

(test
  resolved-native-tools-snapshot
  (let
    [linux-name : String "TYPELISP_LINUX_CC"]
    [windows-name : String "TYPELISP_WINDOWS_LINK"]
    [saved-linux : env.EnvMaybeString (env.get (& linux-name))]
    [saved-windows : env.EnvMaybeString (env.get (& windows-name))]
    [cwd : String (fs.current-dir)]
    [_old-linux : bool (env.set! (& linux-name) "old/cc")]
    [_old-windows : bool (env.set! (& windows-name) "old/link.exe")]
    [first : cli.CompilerInvocationPaths (cli.compiler-invocation-paths)]
    [_new-linux : bool (env.set! (& linux-name) "new/cc")]
    [_new-windows : bool (env.set! (& windows-name) "new/link.exe")]
    [second : cli.CompilerInvocationPaths (cli.compiler-invocation-paths)]
    [saved : load.CompilerCommandSession
      (load.compiler-command-session-enter (& first))]
    [linux : native_tools.SourceToolBindings
      (load.compiler-load-native-bindings Linux)]
    [windows : native_tools.SourceToolBindings
      (load.compiler-load-native-bindings Windows)]
    [later-linux : native_tools.SourceToolBindings
      (native_tools.bindings (& second.native-tools) Linux)]
    [later-windows : native_tools.SourceToolBindings
      (native_tools.bindings (& second.native-tools) Windows)]
    [link : native.ResultSourceToolCommand
      (native.source-tool-windows-linker-command
        (& windows)
        "app.obj"
        "app.exe"
        (native.source-tool-link-inputs-empty)
        false
        "")]
    (load.compiler-command-session-finish saved 0)
    (config-test-restore-env (& linux-name) saved-linux)
    (config-test-restore-env (& windows-name) saved-windows)
    (config-test-check
      (and
        (string.eq
          (process.command-executable (& linux.crt-linker))
          (cli.compiler-invocation-path "old/cc" (& cwd)))
        (string.eq linux.origins.assembler "in-process Linux assembler")
        (string.eq windows.origins.assembler "in-process Windows assembler")
        (string.eq linux.origins.crt-linker "TYPELISP_LINUX_CC")
        (string.eq windows.origins.linker "TYPELISP_WINDOWS_LINK")
        (match link
          [(Ok command)
            (string.eq
              (process.command-executable (& command))
              (cli.compiler-invocation-path "old/link.exe" (& cwd)))]
          [_ false])
        (string.eq
          (process.command-executable (& later-linux.crt-linker))
          (cli.compiler-invocation-path "new/cc" (& cwd)))
        (string.eq
          (process.command-executable (& later-windows.linker))
          (cli.compiler-invocation-path "new/link.exe" (& cwd))))
      "native command bindings must survive changes between invocations")))

(test
  resolved-root-bindings-follow-their-declaring-directory
  (let
    [settings : load.CompilerPkgSettings (load.compiler-pkg-settings-empty)]
    [first : cli.CliCompileOptions (config-test-options Linux 1)]
    [second : cli.CliCompileOptions (cli.clone-cli-compile-options (& first))]
    (set! first.paths.cwd "/first/project/src")
    (set! second.paths.cwd "/second/project/src")
    (set! first.paths.stdlib-fallback "")
    (set! second.paths.stdlib-fallback "")
    (svec.push-ref! (&mut settings.project.stdlib-roots) "roots")
    (svec.push-ref! (&mut first.stdlib-roots) "local")
    (svec.push-ref! (&mut second.stdlib-roots) "local")
    (let
      [a : load.ResolvedCompilerConfig
        (load.compiler-pkg-resolve-root-config (& settings) ".." (& first))]
      [b : load.ResolvedCompilerConfig
        (load.compiler-pkg-resolve-root-config (& settings) ".." (& second))]
      (config-test-check
        (and
          (load.resolved-compiler-values-equal? (& a.values) (& b.values))
          (string.eq (svec.get (& a.values.stdlib-roots) 0 "") "src/local")
          (string.eq (svec.get (& a.values.stdlib-roots) 1 "") "roots")
          (string.eq
            (svec.get (& a.stdlib-bindings) 0 "")
            "/first/project/src/local")
          (string.eq
            (svec.get (& b.stdlib-bindings) 1 "")
            "/second/project/roots"))
        "relocating the same project must change only its root bindings"))))

(test
  resolved-session-tli-options-survive-nesting
  (let
    [outer : cli.CompilerInvocationPaths (cli.compiler-invocation-paths)]
    [inner : cli.CompilerInvocationPaths
      (cli.clone-compiler-invocation-paths (& outer))]
    (set! outer.sysroot.explicit-root "outer-sysroot")
    (set! outer.debug-info true)
    (set! inner.sysroot.disabled true)
    (svec.push-ref! (&mut outer.extra-tli-paths) "outer.tli")
    (let
      [first : load.CompilerCommandSession
        (load.compiler-command-session-enter (& outer))]
      [second : load.CompilerCommandSession
        (load.compiler-command-session-enter (& inner))]
      [nested : cli.CompilerInvocationPaths
        (load.compiler-load-active-invocation-paths)]
      [failed : i64 (load.compiler-command-session-finish second 7)]
      [restored : cli.CompilerInvocationPaths
        (load.compiler-load-active-invocation-paths)]
      [_outer : i64 (load.compiler-command-session-finish first 0)]
      (config-test-check
        (and
          nested.sysroot.disabled
          (not nested.debug-info)
          (= failed 7)
          restored.debug-info
          (svec.is-empty? (& nested.extra-tli-paths))
          (not restored.sysroot.disabled)
          (string.eq restored.sysroot.explicit-root "outer-sysroot")
          (string.eq (svec.get (& restored.extra-tli-paths) 0 "") "outer.tli")
          (string.eq
            (cli.compiler-invocation-origin (& nested) Sysroot)
            "--no-prebuilt-stdlib")
          (string.eq
            (cli.compiler-invocation-origin (& restored) Sysroot)
            "--sysroot"))
        "a failed nested job must restore its caller's debug mode and TLI options"))))

(test
  resolved-root-bindings-across-volumes
  (let
    [a : cli.CliCompileOptions (config-test-options Windows 1)]
    [b : cli.CliCompileOptions (cli.clone-cli-compile-options (& a))]
    (set! a.paths.cwd "C:/work/project")
    (set! b.paths.cwd "F:/other/project")
    (set! a.paths.stdlib-fallback "")
    (set! b.paths.stdlib-fallback "")
    (svec.push-ref! (&mut a.stdlib-roots) "c:/work/project/local")
    (svec.push-ref! (&mut a.stdlib-roots) "D:/sdk/first")
    (svec.push-ref! (&mut a.stdlib-roots) "E:/sdk/first")
    (svec.push-ref! (&mut a.stdlib-roots) "d:/sdk/second")
    (svec.push-ref! (&mut b.stdlib-roots) "local")
    (svec.push-ref! (&mut b.stdlib-roots) "G:/sdk/first")
    (svec.push-ref! (&mut b.stdlib-roots) "H:/sdk/first")
    (svec.push-ref! (&mut b.stdlib-roots) "G:/sdk/second")
    (let
      [left : load.ResolvedCompilerConfig
        (load.compiler-resolve-source-config (& a))]
      [right : load.ResolvedCompilerConfig
        (load.compiler-resolve-source-config (& b))]
      (config-test-check
        (and
          (load.resolved-compiler-values-equal?
            (& left.values)
            (& right.values))
          (string.eq (svec.get (& left.values.stdlib-roots) 0 "") "local")
          (string.eq
            (svec.get (& left.values.stdlib-roots) 1 "")
            "./volume-0/sdk/first")
          (string.eq
            (svec.get (& left.values.stdlib-roots) 2 "")
            "./volume-1/sdk/first")
          (string.eq
            (svec.get (& left.values.stdlib-roots) 3 "")
            "./volume-0/sdk/second")
          (string.eq (svec.get (& left.stdlib-bindings) 1 "") "D:/sdk/first")
          (string.eq (svec.get (& right.stdlib-bindings) 1 "") "G:/sdk/first"))
        "logical paths preserve external volume roles and exclude host drive letters"))))

(test
  rejected-manifest-input-survives-repair
  (match (fs.try-create-temp-dir "typelisp-resolved-manifest")
    [(ErrIoString error) (config-test-check false (io.error-message error))]
    [(OkIoString dir)
      (let
        [path : String (fs.path-join (& dir) "typelisp.pkg")]
        [invalid : String "broken-manifest-before-dispatch"]
        [valid : String
          "(package (name \"repaired\") (version \"1\") (kind lib))"]
        [paths : cli.CompilerInvocationPaths (cli.compiler-invocation-paths)]
        (io.write-file (& path) (byte_buf.str-as-bytes (& invalid)))
        (let
          [inputs : (__tl_dyn-array load.CompilerPackageManifestInput)
            (__tl_make-array
              (load.compiler-load-capture-manifest-input (& path) "dep"))]
          [saved : load.CompilerCommandSession
            (load.compiler-command-session-enter-with-manifests
              (& paths)
              inputs)]
          (io.write-file (& path) (byte_buf.str-as-bytes (& valid)))
          (let
            [frozen : bool
              (match (load.compiler-load-read-manifest (& path))
                [(Ok _) false]
                [(Err diag)
                  (string.contains
                    (&
                      (load.compiler-load-render-manifest-diagnostic
                        (deref diag)))
                    (& invalid))])]
            (load.compiler-command-session-finish saved 0)
            (let
              [fresh : bool
                (match (load.compiler-load-read-manifest (& path))
                  [(Ok manifest) (string.eq manifest.name "repaired")]
                  [(Err _) false])]
              (fs.try-remove-file (& path))
              (fs.try-remove-dir (& dir))
              (config-test-check
                (and frozen fresh)
                "each session keeps its acquired manifest or diagnostic")))))]))

(test
  resolved-lock-operation-origin
  (let
    [key : String "TYPELISP_PACKAGE_LOCK_TEST_FAULT"]
    [saved : env.EnvMaybeString (env.get (& key))]
    (env.set! (& key) "before-stage")
    (let
      [paths : cli.CompilerInvocationPaths (cli.compiler-invocation-paths)]
      (env.unset! (& key))
      (let
        [copy : cli.CompilerInvocationPaths
          (cli.clone-compiler-invocation-paths (& paths))]
        (match saved
          [(EnvNoString) unit]
          [(EnvSomeString value)
            (env.set! (& key) (& value))
            unit])
        (config-test-check
          (and
            (string.eq copy.lock-controls.fault "before-stage")
            (string.eq (cli.compiler-invocation-origin (& copy) LockFault) key))
          "lock transactions use the fault and origin captured at submission")))))

(test
  admitted-entry-retains-existing-package-boundary
  (match (fs.try-create-temp-dir "typelisp-resolved-boundary")
    [(ErrIoString error) (config-test-check false (io.error-message error))]
    [(OkIoString dir)
      (let
        [path : String (fs.path-join (& dir) "typelisp.pkg")]
        [child : String (fs.path-join (& dir) "child")]
        [marker : String (fs.path-join (& child) "typelisp.pkg")]
        [source : String
          "(package (name \"outer\") (version \"1\") (kind lib) (entry \"child/lib.tl\"))"]
        [paths : cli.CompilerInvocationPaths (cli.compiler-invocation-paths)]
        (fs.mkdir-status (& child))
        (io.write-file (& path) (byte_buf.str-as-bytes (& source)))
        (io.write-file (& marker) (byte_buf.str-as-bytes (& source)))
        (let
          [inputs : (__tl_dyn-array load.CompilerPackageManifestInput)
            (__tl_make-array
              (load.compiler-load-capture-manifest-input (& path) ""))]
          [saved : load.CompilerCommandSession
            (load.compiler-command-session-enter-with-manifests
              (& paths)
              inputs)]
          (fs.try-remove-file (& marker))
          (let
            [frozen : bool (load.compiler-load-manifest-present? (& marker))]
            (load.compiler-command-session-finish saved 0)
            (let
              [fresh : bool (load.compiler-load-manifest-present? (& marker))]
              (fs.try-remove-file (& path))
              (fs.try-remove-dir (& child))
              (fs.try-remove-dir (& dir))
              (config-test-check
                (and frozen (not fresh))
                "an acquired entry keeps its nested package boundary until the session ends")))))]))

(test
  windows-native-tool-environment-reaches-worker
  (let
    [tools : native_tools.SourceToolBindings
      (native_tools.bindings (& (native_tools.capture ".")) Windows)]
    [received : native_tools.SourceToolBindings
      (native_tools.clone-source-tool-bindings (& tools))]
    [before : process.ProcessEnvList
      (process.env-cons
        "PATH"
        "tool/bin"
        (process.env-cons "LIB" "tool/lib" (process.env-empty)))]
    (set!
      tools.linker
      (process.command-with-env-list
        (process.command "link.exe" (process.args-empty))
        before))
    (set! received.linker (process.command "link.exe" (process.args-empty)))
    (let
      [args : process.ProcessStringList
        (native.source-tool-worker-append-tools (process.args-empty) (& tools))]
      [i : i64 0]
      (while (< i (- (process.args-count (& args)) 3))
        (when
          (string.eq (process.args-ref (& args) i) "--worker-tool-env")
          (when
            (string.eq (process.args-ref (& args) (+ i 1)) "linker")
            (match (native.source-tool-worker-add-env
              received
              "linker"
              (process.args-ref (& args) (+ i 2))
              (process.args-ref (& args) (+ i 3)))
              [(Ok updated) (set! received updated)]
              [(Err message) (io.panic message)]))
          (set! i (+ i 3)))
        (set! i (+ i 1)))
      (let
        [actual : process.ProcessEnvList
          (process.command-env (& received.linker))]
        (config-test-check
          (and
            (= (process.env-count (& actual)) 2)
            (string.eq (process.env-name-ref (& actual) 0) "PATH")
            (string.eq (process.env-value-ref (& actual) 0) "tool/bin")
            (string.eq (process.env-name-ref (& actual) 1) "LIB")
            (string.eq (process.env-value-ref (& actual) 1) "tool/lib"))
          "the worker must retain MSVC command-specific environment values and order")))))