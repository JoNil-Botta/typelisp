;# Hand a discovered Linux GCC/Clang request to the explicit importer.
;#
;# `plan-import` translates every supported dry-run link plan, token by token,
;# against the fixed admitted v1 table below into the importer's typed file
;# roles and ordered startup/default/runtime/end rows. Each token becomes a
;# typed input, a flag implied by its output mode, a recorded linker
;# convention, or an explicit per-mode unsupported reason; nothing is dropped
;# silently. Library operands resolve only through the plan's own `-L`
;# directories, never `PATH` or the working directory. Each `-L` must be an
;# absolute path naming a real directory; it is canonicalized like a file,
;# a later spelling of an earlier directory is dropped (it is never searched
;# first), and the final-link modes must agree on the list. The list is
;# sealed as the profile's ordered default search roots: beneath the deepest
;# admitted root that holds it, or else as its own pinned `search-N` library
;# search root bound to the directory itself (Ubuntu's `/usr/lib` beside its
;# multiarch sysroot). GNU ld scripts (`libc.so`, `libgcc_s.so`,
;# `*_asneeded.so`) are read by a bounded, fail-closed reader that admits
;# only `OUTPUT_FORMAT(elf64-x86-64)`, `GROUP`, `INPUT` and `AS_NEEDED`. Every selected path is resolved to its
;# symlink-free spelling (`readlink` per component, `..` climbing real
;# directories), so the rooted no-follow open of `external_link_plan_exec`
;# reaches it, and is assigned to the sysroot, compiler-runtime or tools root.
;# A driver may add allowlisted runtime libraries (GCC's libatomic) as typed
;# runtime rows, and `-z relro`/`-z now`/`-z noexecstack` become required
;# hardening rows attested by the ELF linker contracts.
;#
;# `import-plan` re-observes every selected file through that rooted open
;# immediately before calling the importer: a file that changed after
;# discovery, a tool included, fails the import.
(import toolchain_profile_linux_discovery_types as d)
(import toolchain_profile_host as host)
(import host_fs_link as link)
(import toolchain_profile_linux_import_types as t)
(import toolchain_profile_linux_import_core as import_core)
(import toolchain_profile_linux_import as linux_import)
(import native_link_manifest_types as n)
(import toolchain_profile_revalidate as rv)
(import linker_script_subset as lss)
(import stdlib.byte_buf)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.text_buf)
(import stdlib.str_cat)
(import stdlib.vector)
(import (vector.vector String) as svec)

;: Version of the admitted translation table. It keys stored profiles
;: (`toolchain_profile_store`): any change to the import must bump it, or users
;: keep the profiles the old import produced.
(define translation-version : u32
  1)

;: Largest number of inputs one mode may visit, scripts included.
(define max-inputs : i64
  64)

;: Largest admitted GNU ld script.
(define max-script-bytes : i64
  4096)

;: Deepest admitted script nesting (`libgcc_s_asneeded.so` -> `libgcc_s.so`).
;: Most canonical `-L` directories one plan may name, and most of them that
;: may lie outside the sysroot, compiler-runtime and tools roots.
(define max-search-dirs : i64
  32)
(define max-search-roots : i64
  8)
(define max-script-depth : i64
  4)

;: Number of fixed runtime file roles (`crt1.o` .. the loader). Selection
;: slots from here on hold driver runtime libraries, role
;: `import_core.runtime-library-role`.
(define runtime-roles : i64
  17)

;: Role index of the first tool (the assembler).
(define first-tool-role : i64
  18)

;; The importer role of a selection slot.
(define (slot-role [slot : i64]) : i64
  (if (< slot runtime-roles)
    slot
    import_core.runtime-library-role))

;; The file id of a selection slot: the fixed role's id, or `runtime-` and
;; the library's leaf.
(define (slot-id [selected : (& svec.Vec)] [slot : i64]) : String
  (if (< slot runtime-roles)
    (role-id slot)
    (str_cat.str-cat "runtime-" (fs.basename (& (svec.get selected slot ""))))))

;; 0 object, 1 archive, 2 shared object, 3 executable.
(define (slot-kind [selected : (& svec.Vec)] [slot : i64]) : i64
  (if (< slot runtime-roles)
    (import_core.role-kind slot)
    (library-kind (& (fs.basename (& (svec.get selected slot "")))))))

(define (library-kind [leaf : (& str)]) : i64
  (let
    [n : i64 (string.string-length leaf)]
    (if (and (>= n 2) (string.eq (& (string.substring leaf (- n 2) 2)) ".a"))
      1
      2)))

;: The file id of each importer role, in role-index order.
(define (role-id [role : i64]) : String
  (let
    [ids : (Array String 22)
      (array
        "crt1"
        "scrt1"
        "rcrt1"
        "crti"
        "crtn"
        "crtbegin"
        "crtbegins"
        "crtbegint"
        "crtend"
        "crtends"
        "libc-a"
        "libc-so"
        "libc-nonshared"
        "libgcc"
        "libgcc-eh"
        "libgcc-s"
        "loader"
        "runtime-library"
        "as"
        "ar"
        "ld"
        "driver")]
    (string.copy (& (array-ref ids role)))))

(define (role-value [role : i64]) : t.LinuxFileRole
  (let
    [roles : (Array t.LinuxFileRole 22)
      (array
        (t.Crt1)
        (t.Scrt1)
        (t.Rcrt1)
        (t.Crti)
        (t.Crtn)
        (t.CrtBegin)
        (t.CrtBeginS)
        (t.CrtBeginT)
        (t.CrtEnd)
        (t.CrtEndS)
        (t.LibcArchive)
        (t.LibcShared)
        (t.LibcNonshared)
        (t.Libgcc)
        (t.LibgccEh)
        (t.LibgccShared)
        (t.Loader)
        (t.DriverRuntimeLibrary)
        (t.Assembler)
        (t.Archiver)
        (t.Linker)
        (t.Driver))]
    (replace! (array-ref roles role) (t.Crt1))))

;; 0 startup, 1 end, 2 default, 3 runtime: the importer's position indices.
(define (role-position [role : i64]) : i64
  (cond
    [(or (= role 4) (= role 8) (= role 9)) 1]
    [(or (= role 10) (= role 11) (= role 12) (= role 16)) 2]
    [(and (>= role 13) (<= role 15)) 3]
    [(= role 17) 3]
    [else 0]))

(define (position-value [position : i64]) : n.InputPosition
  (cond
    [(= position 0) (n.StartupInput)]
    [(= position 1) (n.EndInput)]
    [(= position 2) (n.DefaultInput)]
    [else (n.RuntimeInput)]))

;; The runtime role whose fixed leaf is `leaf`, or -1.
(define (leaf-role [leaf : (& str)] [musl : bool]) : i64
  (for [role (iterator.range 0 runtime-roles)]
    (when (string.eq leaf (& (import_core.role-leaf role musl))) (return role)))
  -1)

;; ---- paths -----------------------------------------------------------------
(define (empty? [text : (& str)]) : bool
  (= (string.string-length text) 0))

(define (prefix? [text : (& str)] [prefix : (& str)]) : bool
  (string.is-string-prefix-at text prefix 0))

(define (rest [text : (& str)] [start : i64]) : String
  (string.substring text start (- (string.string-length text) start)))

(define (byte [text : (& str)] [index : i64]) : i64
  (cast (string.string-ref text index) : i64))

(define (real-dir? [path : (& str)]) : bool
  (= (fs.file-kind-status-no-follow path) fs.fs-file-kind-directory-code))

(define (real-file? [path : (& str)]) : bool
  (= (fs.file-kind-status-no-follow path) fs.fs-file-kind-regular-code))

;; A regular file once symlinks are followed, as ld opens it.
(define (present? [path : (& str)]) : bool
  (= (fs.file-kind-status path) fs.fs-file-kind-regular-code))

(define (same-identity? [a : (& str)] [b : (& str)]) : bool
  (match (fs.file-identity a)
    [(ErrFsFileIdentity _) false]
    [(OkFsFileIdentity x)
      (match (fs.file-identity b)
        [(ErrFsFileIdentity _) false]
        [(OkFsFileIdentity y) (and (= x.device y.device) (= x.file y.file))])]))

;; The lexical parent of an absolute path without its trailing name; the root
;; is the empty string.
(define (parent-of [path : (& str)]) : String
  (let
    [cut : i64 0]
    (for [i (iterator.range 0 (string.string-length path))]
      (when (= (byte path i) 47) (set! cut i)))
    (string.substring path 0 cut)))

;: Largest number of symlinks one resolution follows (the kernel's limit).
(define max-links : i64
  40)

;: The symlink-free absolute spelling of the regular file (or, with `dir`,
;: the directory) `path` names. Each component is checked without following
;: it; a symlink's target (`readlink`) is spliced in and the walk restarts
;: from the root, so `..` always climbs a real directory. Empty when `path`
;: is not absolute, names something else, or follows more than `max-links`
;: symlinks.
(define (resolve [path : (& str)] [dir : bool]) : String
  (when (not (prefix? path "/")) (return ""))
  (let
    [pending : String (string.copy path)]
    [done : String ""]
    [links : i64 0]
    [start : i64 1]
    (while (<= start (string.string-length (& pending)))
      (let
        [n : i64 (string.string-length (& pending))]
        [found : i64 (string.index-of-byte (& pending) start (cast 47 : u8))]
        [stop : i64
          (if (< found 0)
            n
            found)]
        [part : String (string.substring (& pending) start (- stop start))]
        (cond
          [(or (empty? (& part)) (string.eq (& part) "."))
            (set! start (+ stop 1))]
          [(string.eq (& part) "..")
            (set! done (parent-of (& done)))
            (set! start (+ stop 1))]
          [else
            (let
              [candidate : String
                (str_cat.str-cat (string.copy (& done)) "/" part)]
              (if (or (real-dir? (& candidate)) (real-file? (& candidate)))
                (begin
                  (set! done candidate)
                  (set! start (+ stop 1)))
                (let
                  [target : String (link.read-link (& candidate))]
                  (+= links 1)
                  (when
                    (or (empty? (& target)) (> links max-links))
                    (return ""))
                  (set!
                    pending
                    (str_cat.str-cat
                      (if (prefix? (& target) "/")
                        (string.copy "")
                        (string.copy (& done)))
                      "/"
                      target
                      (rest (& pending) stop)))
                  (set! done "")
                  (set! start 1))))])))
    (cond
      [(and dir (empty? (& done))) "/"]
      [(and dir (real-dir? (& done))) done]
      [(and (not dir) (real-file? (& done))) done]
      [else ""])))

;; ---- one mode --------------------------------------------------------------
;; Translation state of one mode. `selected` starts as a copy of the roles
;; earlier supported modes chose and is committed only when this mode is.
(defstruct Walk
  (musl bool)
  (static bool)
  ;; The canonical `-L` directories, first spelling of each, in order.
  (search svec.Vec)
  (selected svec.Vec)
  (positions (Array i64 64))
  (roles (Array i64 64))
  (needed (Array bool 64))
  (count i64)
  (group bool)
  (group-defaults (Array i64 8))
  (group-needed (Array bool 8))
  (group-count i64)
  (objects bool)
  (ended bool)
  (inputs i64)
  (interpreter String)
  (build-id bool)
  (relro bool)
  (now bool)
  (noexecstack bool)
  ;; The as-needed state and the `--push-state` stack that saves it.
  (as-needed bool)
  (states (Array bool 8))
  (state-count i64)
  (conventions svec.Vec)
  (error String))

(define (fail! [walk : (&mut Walk)] [reason : String]) : unit
  (when (empty? (& walk.error)) (set! walk.error reason)))

(define (convention! [walk : (&mut Walk)] [token : (& str)]) : unit
  (unless
    (svec.contains? (& walk.conventions) (string.copy token))
    (svec.push-ref! (&mut walk.conventions) (string.copy token))))

;; Select `host` for a fixed role, or (role `runtime-roles`) as a driver
;; runtime library slot, and record its row.
(define (select! [walk : (&mut Walk)] [role : i64] [host : (& str)]) : unit
  (let
    [slot : i64 (library-slot walk role host)]
    [prior : String (svec.get (& walk.selected) slot "")]
    [position : i64 (role-position (slot-role slot))]
    (cond
      [(< slot 0)
        (fail!
          walk
          (str_cat.str-cat
            "two files claim one driver runtime library: "
            (fs.basename host)))]
      [(and (not (empty? (& prior))) (not (string.eq (& prior) host)))
        (fail!
          walk
          (str_cat.str-cat "two files claim one role: " (fs.basename host)))]
      [(>= walk.count 64) (fail! walk "input rows exceed the bound")]
      [(and
          walk.static
          (>= slot runtime-roles)
          (!= (library-kind (& (fs.basename host))) 1))
        (fail! walk "a static link names a shared driver runtime library")]
      [(and (= position 0) walk.objects)
        (fail! walk "a startup file follows the caller objects")]
      [(and (!= position 0) (not walk.objects))
        (fail! walk "a library or end file precedes the caller objects")]
      [(and (>= position 2) walk.ended)
        (fail! walk "a library follows an end file")]
      [else
        (if (< slot (svec.len (& walk.selected)))
          (svec.set-ref! (&mut walk.selected) slot (string.copy host))
          (svec.push-ref! (&mut walk.selected) (string.copy host)))
        (when (= position 1) (set! walk.ended true))
        (let
          ;; As-needed only changes a shared object's DT_NEEDED.
          [needed : bool
            (and
              walk.as-needed
              (=
                (if (< slot runtime-roles)
                  (import_core.role-kind slot)
                  (library-kind (& (fs.basename host))))
                2))]
          (when
            (and walk.group (= position 2) (< walk.group-count 8))
            (set! (array-ref walk.group-defaults walk.group-count) slot)
            (set! (array-ref walk.group-needed walk.group-count) needed)
            (+= walk.group-count 1))
          (set! (array-ref walk.positions walk.count) position)
          (set! (array-ref walk.roles walk.count) slot)
          (set! (array-ref walk.needed walk.count) needed)
          (+= walk.count 1))])))

;; The selection slot of a fixed role is the role itself. A driver runtime
;; library reuses the slot already holding `host`, or takes the next one; -1
;; when another file already has its leaf.
(define (library-slot [walk : (& Walk)] [role : i64] [host : (& str)]) : i64
  (when (< role runtime-roles) (return role))
  (for [slot (iterator.range runtime-roles (svec.len (& walk.selected)))]
    (let
      [prior : String (svec.get (& walk.selected) slot "")]
      (when (string.eq (& prior) host) (return slot))
      (when
        (string.eq (& (fs.basename (& prior))) (& (fs.basename host)))
        (return -1))))
  (svec.len (& walk.selected)))

;; The `-l` operand as ld finds it: per directory, the shared object first
;; unless the link is static, then the archive.
(define (find-library [walk : (& Walk)] [name : (& str)]) : String
  (for [i (iterator.range 0 (svec.len (& walk.search)))]
    (let
      [dir : String (svec.get (& walk.search) i "")]
      [shared : String
        (fs.path-join
          (& dir)
          (& (str_cat.str-cat "lib" (string.copy name) ".so")))]
      [archive : String
        (fs.path-join
          (& dir)
          (& (str_cat.str-cat "lib" (string.copy name) ".a")))]
      (when (and (not walk.static) (present? (& shared))) (return shared))
      (when (present? (& archive)) (return archive))))
  "")

;; A bare script operand, searched in the `-L` directories only.
(define (find-file [walk : (& Walk)] [name : (& str)]) : String
  (for [i (iterator.range 0 (svec.len (& walk.search)))]
    (let
      [path : String (fs.path-join (& (svec.get (& walk.search) i "")) name)]
      (when (present? (& path)) (return path))))
  "")

;; Observe `relative` beneath `root` through the importer's rooted no-follow
;; revalidation, hashing it in full when `hash?`.
(define (observe-one [root : (& str)] [relative : (& str)] [hash? : bool]) : rv.ToolchainInventory
  (let
    [roots : (__tl_dyn-array n.NativeRootBinding)
      (__tl_make-array n.NativeRootBinding 1)]
    [seals : (__tl_dyn-array rv.ToolchainFileSeal)
      (__tl_make-array rv.ToolchainFileSeal 1)]
    (set! (array-ref roots 0) (n.NativeRootBinding "file" (string.copy root)))
    (set!
      (array-ref seals 0)
      (rv.ToolchainFileSeal
        "file"
        (string.copy relative)
        (rv.AnyFile)
        -1
        (n.UnspecifiedContent)))
    (rv.revalidate
      (& (rv.ToolchainRootBindings rv.bindings-version roots))
      (& seals)
      hash?
      rv.max-total-bytes)))

;; 0 ELF, 1 archive, 2 anything else, -1 unreadable, rooted at the file's
;; own (symlink-free) directory so no mount point is crossed.
(define (head-kind [host : (& str)]) : i64
  (match (observe-one (& (fs.dirname host)) (& (fs.basename host)) false)
    [(rv.InventoryRejected _) -1]
    [(rv.InventoryAdmitted rows)
      (cond
        [(rv.shape-ok? (& (rv.ElfFile)) (& (array-ref rows 0))) 0]
        [(rv.shape-ok? (& (rv.ArchiveFile)) (& (array-ref rows 0))) 1]
        [else 2])]))

(define (add-input! [walk : (&mut Walk)] [path : (& str)] [depth : i64]) : unit
  (when (not (empty? (& walk.error))) (return unit))
  (+= walk.inputs 1)
  (when
    (> walk.inputs max-inputs)
    (fail! walk "input count exceeds the bound")
    (return unit))
  (let
    [host : String (resolve path false)]
    (when
      (empty? (& host))
      (fail!
        walk
        (str_cat.str-cat
          "input has no admitted symlink-free spelling: "
          (string.copy path)))
      (return unit))
    (let
      [head : i64 (head-kind (& host))]
      [leaf : String (fs.basename (& host))]
      [fixed : i64 (leaf-role (& leaf) walk.musl)]
      [role : i64
        (cond
          [(>= fixed 0) fixed]
          [(import_core.driver-runtime-library? (& leaf)) runtime-roles]
          [else -1])]
      (cond
        [(< head 0)
          (fail! walk (str_cat.str-cat "input cannot be read: " leaf))]
        [(= head 2) (read-script! walk (& host) depth)]
        [(< role 0)
          (fail! walk (str_cat.str-cat "input has no profile role: " leaf))]
        [(!=
            (= head 1)
            (=
              (if (< role runtime-roles)
                (import_core.role-kind role)
                (library-kind (& leaf)))
              1))
          (fail!
            walk
            (str_cat.str-cat "input format disagrees with its role: " leaf))]
        [else (select! walk role (& host))]))))

(define (add-library! [walk : (&mut Walk)] [name : (& str)] [depth : i64]) : unit
  (let
    [found : String (find-library walk name)]
    (if (empty? (& found))
      (fail!
        walk
        (str_cat.str-cat
          "library is not in the plan's -L directories: -l"
          (string.copy name)))
      (add-input! walk (& found) depth))))

;; ---- GNU ld scripts --------------------------------------------------------
;; Admit one INPUT/GROUP file of a script `linker_script_subset` read: an
;; absolute path, `-lNAME` or a bare name searched in the -L directories,
;; as-needed inside AS_NEEDED.
(define (script-input!
  [walk : (&mut Walk)]
  [input : (& i lss.LinkerScriptInput)]
  [depth : i64]) : unit
  (let
    [outer : bool walk.as-needed]
    [name : (& i str) (& input.name)]
    (set! walk.as-needed (or outer input.as-needed))
    (match input.kind
      [(lss.Library) (add-library! walk name (+ depth 1))]
      [(lss.Path)
        (cond
          [(prefix? name "/") (add-input! walk name (+ depth 1))]
          [(string.contains-char name '/')
            (fail!
              walk
              (str_cat.str-cat
                "unadmitted linker script operand: "
                (string.copy name)))]
          [else
            (let
              [found : String (find-file walk name)]
              (if (empty? (& found))
                (fail!
                  walk
                  (str_cat.str-cat
                    "script operand is not in the plan's -L directories: "
                    (string.copy name)))
                (add-input! walk (& found) (+ depth 1))))])])
    (set! walk.as-needed outer)))

;; Read a bounded GNU ld script through `linker_script_subset`; only
;; OUTPUT_FORMAT(elf64-x86-64), INPUT and GROUP (with AS_NEEDED) are admitted.
(define (read-script! [walk : (&mut Walk)] [host : (& str)] [depth : i64]) : unit
  (when
    (>= depth max-script-depth)
    (fail! walk "linker scripts nest too deeply")
    (return unit))
  (let
    [size : i64
      (match (fs.try-file-metadata-no-follow host)
        [(OkFsMetadata metadata) (fs.metadata-size metadata)]
        [(ErrFsMetadata _) -1])]
    [limits : lss.LinkerScriptLimits (lss.default-limits)]
    (set! limits.max-bytes max-script-bytes)
    (when
      (or (< size 0) (> size max-script-bytes))
      (fail!
        walk
        (str_cat.str-cat
          "input is neither ELF, an archive nor a bounded linker script: "
          (fs.basename host)))
      (return unit))
    (match (io.try-read-file host)
      [(ErrIoBytes _) (fail! walk "linker script cannot be read")]
      [(OkIoBytes bytes)
        (let
          [data : (__tl_dyn-array u8) (byte_buf.to-array bytes)]
          (match (lss.read-linker-script
            (& (fs.basename host))
            (& data)
            (& limits))
            [(lss.Err error)
              (fail!
                walk
                (str_cat.str-cat
                  "linker script: "
                  (string.copy (& error.message))))]
            [(lss.Ok script)
              (for [i (iterator.range 0 script.items.len)]
                (match (& (array-ref script.items.slots i).command)
                  [(lss.OutputFormat format)
                    (unless
                      (string.eq format "elf64-x86-64")
                      (fail!
                        walk
                        (str_cat.str-cat
                          "unadmitted linker script output format: "
                          (string.copy format))))]
                  [(or (lss.Input first count) (lss.Group first count))
                    (for [j (iterator.range first (+ first count))]
                      (when
                        (empty? (& walk.error))
                        (script-input!
                          walk
                          (& (array-ref script.inputs.slots j))
                          depth)))]
                  [(lss.SearchDir _)
                    (fail!
                      walk
                      "unadmitted linker script statement: SEARCH_DIR")]
                  [(lss.OutputFormatEndian _ _ _)
                    (fail!
                      walk
                      "unadmitted linker script statement: OUTPUT_FORMAT with endian targets")]))]))])))

;; ---- argv ------------------------------------------------------------------
;; Mode flags each output mode's own plan carries.
;; Admit one `-L` operand: an absolute real directory, canonicalized; a
;; later spelling of an admitted directory is never searched first, so it is
;; dropped.
(define (search-dir! [walk : (&mut Walk)] [path : (& str)]) : unit
  (let
    [dir : String (resolve path true)]
    (cond
      [(not (prefix? path "/"))
        (fail!
          walk
          (str_cat.str-cat "relative -L directory: -L" (string.copy path)))]
      [(empty? (& dir))
        (fail!
          walk
          (str_cat.str-cat "-L is not a real directory: " (string.copy path)))]
      [(any? [k (iterator.range 0 (svec.len (& walk.search)))]
          (string.eq (& (svec.get (& walk.search) k "")) (& dir)))
        unit]
      [(>= (svec.len (& walk.search)) max-search-dirs)
        (fail! walk "the plan names too many -L directories")]
      [else (svec.push-ref! (&mut walk.search) dir)])))

(define (mode-flag? [token : (& str)] [mode : i64]) : bool
  (cond
    [(string.eq token "-r") (= mode 0)]
    [(string.eq token "-pie") (or (= mode 2) (= mode 4))]
    [(string.eq token "-static") (or (= mode 3) (= mode 4))]
    [(string.eq token "-shared") (= mode 5)]
    [(string.eq token "--no-dynamic-linker") (= mode 4)]
    [else false]))

;; Linker conventions a profile consumer owns. They are recorded per mode in
;; the report: symbol hash style and `.eh_frame_hdr`.
(define (convention? [token : (& str)]) : bool
  (or (string.eq token "--hash-style=gnu") (string.eq token "--eh-frame-hdr")))

(define (literal [args : (& (__tl_dyn-array d.LinkArg))] [i : i64]) : String
  (if (< i (array-length args))
    (match (& (array-ref args i))
      [(LinkLiteral text) (string.copy text)]
      [_ ""])
    ""))

(define (walk-args!
  [walk : (&mut Walk)]
  [args : (& (__tl_dyn-array d.LinkArg))]
  [mode : i64]) : unit
  (let
    [i : i64 0]
    (while (and (< i (array-length args)) (empty? (& walk.error)))
      (match (& (array-ref args i))
        [(LinkCallerObjects)
          (set! walk.objects true)
          (+= i 1)]
        [(LinkCallerOutput) (+= i 1)]
        [(LinkLiteral token)
          (let
            [next : String (literal args (+ i 1))]
            (cond
              [(string.eq token "-o") (+= i 1)]
              [(mode-flag? token mode) (+= i 1)]
              [(and (string.eq token "-m") (string.eq (& next) "elf_x86_64"))
                (+= i 2)]
              [(and
                  (string.eq token "-z")
                  (string.eq (& next) "text")
                  (= mode 4))
                (+= i 2)]
              [(and (string.eq token "-z") (string.eq (& next) "relro"))
                (set! walk.relro true)
                (+= i 2)]
              [(and (string.eq token "-z") (string.eq (& next) "now"))
                (set! walk.now true)
                (+= i 2)]
              [(and (string.eq token "-z") (string.eq (& next) "noexecstack"))
                (set! walk.noexecstack true)
                (+= i 2)]
              [(string.eq token "-z")
                (fail!
                  walk
                  (str_cat.str-cat
                    "-z "
                    next
                    " needs a hardening contract that v1 profiles do not admit"))]
              [(string.eq token "-dynamic-linker")
                (cond
                  [(= mode 0)
                    (convention! walk "-dynamic-linker (ignored by -r)")]
                  [(or (= mode 1) (= mode 2)) (set! walk.interpreter next)]
                  [else (fail! walk "a non-dynamic mode names an interpreter")])
                (+= i 2)]
              [(string.eq token "--build-id")
                (set! walk.build-id true)
                (+= i 1)]
              [(convention? token)
                (convention! walk token)
                (+= i 1)]
              [(string.eq token "--as-needed")
                (set! walk.as-needed true)
                (+= i 1)]
              [(string.eq token "--no-as-needed")
                (set! walk.as-needed false)
                (+= i 1)]
              [(string.eq token "--push-state")
                (if (>= walk.state-count 8)
                  (fail! walk "--push-state nests too deeply")
                  (begin
                    (set!
                      (array-ref walk.states walk.state-count)
                      walk.as-needed)
                    (+= walk.state-count 1)))
                (+= i 1)]
              [(string.eq token "--pop-state")
                (if (= walk.state-count 0)
                  (fail! walk "--pop-state without --push-state")
                  (begin
                    (-= walk.state-count 1)
                    (set!
                      walk.as-needed
                      (array-ref walk.states walk.state-count))))
                (+= i 1)]
              [(string.eq token "--start-group")
                (when walk.group (fail! walk "nested --start-group"))
                (set! walk.group true)
                (set! walk.group-count 0)
                (+= i 1)]
              [(string.eq token "--end-group")
                (when
                  (not walk.group)
                  (fail! walk "--end-group without a group"))
                ;; A group is rescanned until it resolves nothing new, so its
                ;; default libraries also follow its runtime archives.
                (for [k (iterator.range 0 walk.group-count)]
                  (when
                    (< walk.count 64)
                    (set! (array-ref walk.positions walk.count) 3)
                    (set!
                      (array-ref walk.roles walk.count)
                      (array-ref walk.group-defaults k))
                    (set!
                      (array-ref walk.needed walk.count)
                      (array-ref walk.group-needed k))
                    (+= walk.count 1)))
                (set! walk.group false)
                (+= i 1)]
              [(prefix? token "-L")
                (search-dir! walk (& (rest token 2)))
                (+= i 1)]
              [(and (prefix? token "-l") (> (string.string-length token) 2))
                (add-library! walk (& (rest token 2)) 0)
                (+= i 1)]
              [(prefix? token "/")
                (add-input! walk token 0)
                (+= i 1)]
              [else
                (fail!
                  walk
                  (str_cat.str-cat
                    "unadmitted linker token: "
                    (string.copy token)))]))]))
    (when
      (and (empty? (& walk.error)) walk.group)
      (fail! walk "unterminated --start-group"))))

;: One mode's translation: rows, or the reason the mode is unsupported.
(defstruct ModeTranslation
  (reason String)
  (search svec.Vec)
  (rows (__tl_dyn-array t.LinuxModeRow))
  (interpreter String)
  (build-id bool)
  (conventions String)
  (hardening (__tl_dyn-array n.HardeningRow)))

(define (unsupported [reason : String]) : ModeTranslation
  (ModeTranslation
    reason
    (svec.new)
    (__tl_make-array t.LinuxModeRow 0)
    ""
    false
    ""
    (hardening-rows false false false)))

(define (position-name [position : i64]) : String
  (cond
    [(= position 0) "startup"]
    [(= position 1) "end"]
    [(= position 2) "default"]
    [else "runtime"]))

;; The deduplicated ordered roles of one position, compared with the
;; importer's exact schedule for this mode.
(define (schedule-error [walk : (& Walk)] [mode : i64]) : String
  (for [position (iterator.range 0 4)]
    (let
      [expected : (Array i64 3)
        (import_core.expected-roles mode walk.musl position)]
      [actual : (Array i64 64) (make-array i64 64)]
      [count : i64 0]
      [wanted : i64 0]
      [names : String ""]
      (for [i (iterator.range 0 walk.count)]
        (let
          [role : i64 (array-ref walk.roles i)]
          (when
            (and
              (= (array-ref walk.positions i) position)
              ;; Driver runtime libraries sit outside the fixed schedule.
              (< role runtime-roles)
              (not
                (any? [k (iterator.range 0 count)]
                  (= (array-ref actual k) role))))
            (set! (array-ref actual count) role)
            (+= count 1)
            (set!
              names
              (str_cat.str-cat names " " (import_core.role-leaf role walk.musl))))))
      (for [k (iterator.range 0 3)]
        (when (>= (array-ref expected k) 0) (+= wanted 1)))
      (when
        (or
          (!= count wanted)
          (any? [k (iterator.range 0 wanted)]
            (!= (array-ref actual k) (array-ref expected k))))
        (return
          (str_cat.str-cat
            "plan "
            (position-name position)
            " rows are not the importer schedule:"
            names)))))
  "")

(define (translate-mode
  [selected : (&mut svec.Vec)]
  [musl : bool]
  [link : (& d.DiscoveredLinkPlan)]
  [mode : i64]) : ModeTranslation
  (when
    (not link.supported)
    (return (unsupported (string.copy (& link.reason)))))
  (let
    [copy : svec.Vec (svec.new)]
    (for [i (iterator.range 0 (svec.len selected))]
      (svec.push-ref! (&mut copy) (svec.get selected i "")))
    (let
      [walk : Walk
        (Walk
          musl
          (or (= mode 3) (= mode 4))
          (svec.new)
          copy
          (make-array i64 64)
          (make-array i64 64)
          (make-array bool 64)
          0
          false
          (make-array i64 8)
          (make-array bool 8)
          0
          false
          false
          0
          ""
          false
          false
          false
          false
          false
          (make-array bool 8)
          0
          (svec.new)
          "")]
      (walk-args! (&mut walk) (& link.args) mode)
      (when
        (and
          (empty? (& walk.error))
          (or (= mode 1) (= mode 2))
          (not
            (same-identity?
              (& walk.interpreter)
              (& (svec.get (& walk.selected) 16 "")))))
        (fail!
          (&mut walk)
          "the interpreter is not the loader the libc link script selects"))
      (when
        (empty? (& walk.error))
        (set! walk.error (schedule-error (& walk) mode)))
      (when
        (and (empty? (& walk.error)) walk.now (not walk.relro))
        (fail! (&mut walk) "-z now without -z relro has no v1 hardening row"))
      ;; One row per position and file, so its occurrences must agree.
      (when
        (and
          (empty? (& walk.error))
          (any? [i (iterator.range 0 walk.count)]
            (any? [k (iterator.range 0 i)]
              (and
                (= (array-ref walk.positions k) (array-ref walk.positions i))
                (= (array-ref walk.roles k) (array-ref walk.roles i))
                (!= (array-ref walk.needed k) (array-ref walk.needed i))))))
        (fail!
          (&mut walk)
          "a file is both as-needed and needed in one position"))
      (if (empty? (& walk.error))
        (let
          [rows : (__tl_dyn-array t.LinuxModeRow)
            (__tl_make-array t.LinuxModeRow walk.count)]
          [count : i64 0]
          [conventions : String ""]
          (for [position (iterator.range 0 4)]
            (for [i (iterator.range 0 walk.count)]
              (let
                [role : i64 (array-ref walk.roles i)]
                (when
                  (and
                    (= (array-ref walk.positions i) position)
                    (not
                      (any? [k (iterator.range 0 i)]
                        (and
                          (= (array-ref walk.positions k) position)
                          (= (array-ref walk.roles k) role)))))
                  (set!
                    (array-ref rows count)
                    (t.LinuxModeRow
                      (position-value position)
                      (slot-id (& walk.selected) role)
                      (array-ref walk.needed i)))
                  (+= count 1)))))
          (for [i (iterator.range 0 (svec.len (& walk.conventions)))]
            (set!
              conventions
              (str_cat.str-cat
                conventions
                (if (= i 0)
                  ""
                  " ")
                (svec.get (& walk.conventions) i ""))))
          (for [i (iterator.range 0 (svec.len (& walk.selected)))]
            (if (< i (svec.len selected))
              (svec.set-ref! selected i (svec.get (& walk.selected) i ""))
              (svec.push-ref! selected (svec.get (& walk.selected) i ""))))
          (ModeTranslation
            ""
            (copy-vec (& walk.search))
            (slice-rows rows count)
            (string.copy (& walk.interpreter))
            walk.build-id
            conventions
            (hardening-rows walk.relro walk.now walk.noexecstack)))
        (unsupported (string.copy (& walk.error)))))))

(define (slice-rows [rows : (__tl_dyn-array t.LinuxModeRow)] [count : i64]) : (__tl_dyn-array
    t.LinuxModeRow)
  (let
    [out : (__tl_dyn-array t.LinuxModeRow)
      (__tl_make-array t.LinuxModeRow count)]
    (for [i (iterator.range 0 count)]
      (set!
        (array-ref out i)
        (replace! (array-ref rows i) (t.LinuxModeRow (n.StartupInput) "" false))))
    out))

;; ---- the import plan -------------------------------------------------------
;: One selected file and the identity observed when the plan was made.
(defstruct PlannedFile
  (id String)
  (root-host String)
  (relative String)
  (kind t.LinuxObservedKind)
  (size u64)
  (content n.ContentIdentity))

;: A translated request ready for `import-plan`, with each mode's reason
;: (empty when supported) and recorded linker conventions.
(defstruct ImportPlan
  (request t.LinuxImportRequest)
  (roots (__tl_dyn-array n.NativeRootBinding))
  (files (__tl_dyn-array PlannedFile))
  (reasons (__tl_dyn-array String))
  (conventions (__tl_dyn-array String)))

;: A plan or the reason the request cannot be imported.
(defenum ResultImportPlan
  (:must-use)
  (OkImportPlan ImportPlan)
  (ErrImportPlan String))

;: The measured identity of one rooted file, or why it has none.
(defstruct Measured
  (error String)
  (kind t.LinuxObservedKind)
  (size u64)
  (content n.ContentIdentity))

(define (observed-kind
  [kind : i64]
  [observed : (& o rv.ToolchainFileObservation)]) : t.LinuxObservedKind
  (cond
    [(= kind 1)
      (if (rv.shape-ok? (& (rv.ArchiveFile)) observed)
        (t.ObservedArchive)
        (t.ObservedOther))]
    [(not (rv.shape-ok? (& (rv.ElfFile)) observed)) (t.ObservedOther)]
    [(= kind 0) (t.ObservedObject)]
    [(= kind 2) (t.ObservedSharedObject)]
    [else (t.ObservedExecutable)]))

;: Hash one file beneath `root` through the rooted no-follow revalidation,
;: which also rejects a file replaced or resized while it is read. `kind` is
;: the expected file kind: 0 object, 1 archive, 2 shared object, 3 executable.
(define (measure [root : (& str)] [relative : (& str)] [kind : i64]) : Measured
  (match (observe-one root relative true)
    [(rv.InventoryRejected why)
      (Measured
        (rv.reason-name (& why.reason))
        (t.ObservedOther)
        (cast 0 : u64)
        (n.ContentIdentity (cast 1 : u32) (make-array u8 32)))]
    [(rv.InventoryAdmitted rows)
      (let
        [row : (& rows rv.ToolchainFileObservation) (& (array-ref rows 0))]
        (Measured
          ""
          (observed-kind kind row)
          (cast row.size : u64)
          (n.ContentIdentity (cast 1 : u32) row.sha256)))]))

(define (hex [bytes : (& (Array u8 32))]) : String
  (let
    [digits : String "0123456789abcdef"]
    [out : String ""]
    (for [i (iterator.range 0 32)]
      (let
        [value : i64 (cast (array-ref bytes i) : i64)]
        (set!
          out
          (str_cat.str-cat
            out
            (string.substring (& digits) (/ value 16) 1)
            (string.substring (& digits) (% value 16) 1)))))
    out))

(define (canonical-triple [triple : (& str)] [musl : bool]) : String
  (let
    [suffix : String
      (if musl
        "-linux-musl"
        "-linux-gnu")]
    [n : i64 (string.string-length triple)]
    [m : i64 (string.string-length (& suffix))]
    (if (and
      (prefix? triple "x86_64-")
      (>= n m)
      (string.eq (& (string.substring triple (- n m) m)) (& suffix)))
      (if musl
        "x86_64-unknown-linux-musl"
        "x86_64-unknown-linux-gnu")
      "")))

(define (tool-path [tool : (& d.DiscoveredTool)]) : String
  (match tool
    [(ToolResolved file) (string.copy (& file.path))]
    [(ToolUnsupported _) ""]))

;; Why a discovered tool cannot be imported, or empty.
(define (tool-error [tool : (& d.DiscoveredTool)] [name : (& str)]) : String
  (match tool
    [(ToolUnsupported reason)
      (str_cat.str-cat
        (string.copy name)
        " is unsupported: "
        (string.copy reason))]
    [_ ""]))

;; The first unusable fact of a request, or empty.
(define (request-error [request : (& d.LinuxDiscoveredImportRequest)]) : String
  (let
    [assembler : String (tool-error (& request.assembler) "assembler")]
    [archiver : String (tool-error (& request.archiver) "archiver")]
    [linker : String (tool-error (& request.linker) "linker")]
    (cond
      [(not (empty? (& assembler))) assembler]
      [(not (empty? (& archiver))) archiver]
      [(not (empty? (& linker))) linker]
      [(!= (array-length (& request.plans)) 6)
        "discovered request does not hold six plans"]
      [else
        (match (& request.runtime)
          [(RuntimeUnknown why)
            (str_cat.str-cat "runtime family is unknown: " (string.copy why))]
          [_ ""])])))

(define (tool-digest [tool : (& d.DiscoveredTool)]) : String
  (match tool
    [(ToolResolved file) (string.copy (& file.digest))]
    [(ToolUnsupported _) ""]))

;: Translate a discovered request into an importer request. `floor` is the
;: caller-declared runtime floor; it is never discovered.
(define (plan-import
  [request : (& d.LinuxDiscoveredImportRequest)]
  [floor : n.RuntimeVersion]
  [profile-id : (& str)]) : ResultImportPlan
  (let
    [musl : bool
      (match request.runtime
        [(RuntimeMusl) true]
        [_ false])]
    [error : String (request-error request)]
    [triple : String (canonical-triple (& request.target-triple) musl)]
    [tools : (Array String 4)
      (array
        (tool-path (& request.assembler))
        (tool-path (& request.archiver))
        (tool-path (& request.linker))
        (string.copy (& request.driver.path)))]
    [digests : (Array String 4)
      (array
        (tool-digest (& request.assembler))
        (tool-digest (& request.archiver))
        (tool-digest (& request.linker))
        (string.copy (& request.driver.digest)))]
    (when (not (empty? (& error))) (return (ErrImportPlan error)))
    (when
      (empty? (& triple))
      (return
        (ErrImportPlan "target triple is not an x86-64 Linux libc triple")))
    (let
      [selected : svec.Vec (svec.new)]
      [translations : (__tl_dyn-array ModeTranslation)
        (__tl_make-array ModeTranslation 6)]
      (for [role (iterator.range 0 runtime-roles)]
        (svec.push-ref! (&mut selected) ""))
      (for [mode (iterator.range 0 6)]
        (set!
          (array-ref translations mode)
          (translate-mode
            (&mut selected)
            musl
            (& (array-ref request.plans mode))
            mode)))
      (finish-plan
        request
        floor
        profile-id
        musl
        triple
        (& selected)
        translations
        (& tools)
        (& digests)))))

;; The build-id policy follows the first supported final-link mode; a final
;; link that disagrees is unsupported. Relocatable links carry no build ID.
(define (build-id-policy!
  [translations : (&mut (__tl_dyn-array ModeTranslation))]) : bool
  (let
    [policy : i64 -1]
    (for [mode (iterator.range 1 6)]
      (let
        [has : i64
          (if (array-ref translations mode).build-id
            1
            0)]
        (when
          (empty? (& (array-ref translations mode).reason))
          (cond
            [(< policy 0) (set! policy has)]
            [(!= policy has)
              (set!
                (array-ref translations mode).reason
                "build-id disagrees with the other final links")]
            [else unit]))))
    (= policy 1)))

;; The default search directories follow the first supported final-link
;; mode; a final link searching other directories is unsupported. The
;; relocatable link searches nothing.
(define (search-policy!
  [translations : (&mut (__tl_dyn-array ModeTranslation))]) : svec.Vec
  (let
    [policy : i64 -1]
    (for [mode (iterator.range 1 6)]
      (when
        (empty? (& (array-ref translations mode).reason))
        (cond
          [(< policy 0) (set! policy mode)]
          [(not
              (svec-eq?
                (& (array-ref translations policy).search)
                (& (array-ref translations mode).search)))
            (set!
              (array-ref translations mode).reason
              "-L directories disagree with the other final links")]
          [else unit])))
    (if (< policy 0)
      (svec.new)
      (copy-vec (& (array-ref translations policy).search)))))

(define (copy-vec [v : (& svec.Vec)]) : svec.Vec
  (let
    [out : svec.Vec (svec.new)]
    (for [i (iterator.range 0 (svec.len v))]
      (svec.push-ref! (&mut out) (svec.get v i "")))
    out))

(define (svec-eq? [a : (& svec.Vec)] [b : (& svec.Vec)]) : bool
  (and
    (= (svec.len a) (svec.len b))
    (all? [i (iterator.range 0 (svec.len a))]
      (string.eq (& (svec.get a i "")) (& (svec.get b i ""))))))

;; One row per hardening feature, all off except what the plan's `-z` rows
;; require: RELRO (full with `-z now`) and a non-executable stack, each
;; attested by its ELF linker contract.
(define (hardening-rows [relro : bool] [now : bool] [noexecstack : bool]) : (__tl_dyn-array
    n.HardeningRow)
  (let
    [features : (Array n.HardeningFeature 9)
      (array
        (n.PositionIndependent)
        (n.AddressRandomization)
        (n.NoExecute)
        (n.NonExecutableStack)
        (n.Relro)
        (n.ControlFlowGuard)
        (n.Cet)
        (n.EhContinuation)
        (n.StackProtector))]
    [out : (__tl_dyn-array n.HardeningRow) (__tl_make-array n.HardeningRow 9)]
    (for [i (iterator.range 0 9)]
      (let
        [required : bool (or (and (= i 3) noexecstack) (and (= i 4) relro))]
        (set!
          (array-ref out i)
          (n.HardeningRow
            (replace! (array-ref features i) (n.Cet))
            (if required
              (n.Required)
              (n.Off))
            "typelisp.native-link.hardening.v1"
            (cond
              [(not required) ""]
              [(and (= i 4) now) (string.copy (& n.elf-full-relro-contract))]
              [else (string.copy (& n.elf-hardening-contract))])))))
    out))

(define (import-modes [translations : (&mut (__tl_dyn-array ModeTranslation))]) : (__tl_dyn-array
    t.LinuxImportMode)
  (let
    [modes : (__tl_dyn-array t.LinuxImportMode)
      (__tl_make-array t.LinuxImportMode 6)]
    (for [mode (iterator.range 0 6)]
      (set!
        (array-ref modes mode)
        (t.LinuxImportMode
          (import_core.mode-kind mode)
          (if (empty? (& (array-ref translations mode).reason))
            (t.ModeSupported
              (t.LinuxModeSupport
                (replace!
                  (array-ref translations mode).rows
                  (__tl_make-array t.LinuxModeRow 0))
                ;; PT_INTERP is the driver's own -dynamic-linker spelling;
                ;; the loader file stays sealed by its resolved path.
                (if (or (= mode 1) (= mode 2))
                  (t.LoaderFile
                    "loader"
                    (string.copy (& (array-ref translations mode).interpreter)))
                  (t.NoLinuxInterpreter))
                (if (import_core.executable-mode? mode)
                  (n.RuntimeEntry "_start")
                  (n.NoEntry))
                (replace!
                  (array-ref translations mode).hardening
                  (__tl_make-array n.HardeningRow 0))))
            (t.ModeUnsupported (n.NotImplemented))))))
    modes))

;; The relative spelling of `host` beneath `root`, or empty.
(define (beneath [host : (& str)] [root : (& str)]) : String
  (cond
    [(string.eq root "/") (rest host 1)]
    [(prefix? host (& (str_cat.str-cat (string.copy root) "/")))
      (rest host (+ (string.string-length root) 1))]
    [else ""]))

(define (finish-plan
  [request : (& d.LinuxDiscoveredImportRequest)]
  [floor : n.RuntimeVersion]
  [profile-id : (& str)]
  [musl : bool]
  [triple : String]
  [selected : (& svec.Vec)]
  [translations : (__tl_dyn-array ModeTranslation)]
  [tools : (& (Array String 4))]
  [digests : (& (Array String 4))]) : ResultImportPlan
  (let
    [build-id : bool (build-id-policy! (&mut translations))]
    [search : svec.Vec (search-policy! (&mut translations))]
    [tool-hosts : svec.Vec (svec.new)]
    [system : svec.Vec (svec.new)]
    [compiler : String ""]
    [count : i64 0]
    (for [k (iterator.range 0 4)]
      (let
        [host : String (resolve (& (array-ref (deref tools) k)) false)]
        (when
          (empty? (& host))
          (return
            (ErrImportPlan
              (str_cat.str-cat
                "tool has no admitted symlink-free spelling: "
                (role-id (+ first-tool-role k))))))
        (svec.push-ref! (&mut tool-hosts) host)))
    (for [role (iterator.range 0 runtime-roles)]
      (let
        [host : String (svec.get selected role "")]
        (when
          (not (empty? (& host)))
          (+= count 1)
          (cond
            [(= (import_core.role-root role) 0)
              (svec.push-ref! (&mut system) host)]
            [(empty? (& compiler)) (set! compiler (fs.dirname (& host)))]
            [else unit]))))
    ;; A driver runtime library belongs to the compiler-runtime root when it
    ;; lies beneath it (libatomic.a beside libgcc.a), else to the sysroot.
    (for [slot (iterator.range runtime-roles (svec.len selected))]
      (let
        [host : String (svec.get selected slot "")]
        (+= count 1)
        (when
          (or
            (empty? (& compiler))
            (empty? (& (beneath (& host) (& compiler)))))
          (svec.push-ref! (&mut system) host))))
    ;; Each root is the deepest directory holding its files, so the rooted
    ;; observation never has to cross a mount point above them. A declared
    ;; GCC sysroot is the sysroot root itself. A root no selected file needs
    ;; is bound to the tools directory.
    (let
      [tools-root : String (common-dir (& tool-hosts))]
      [sysroot : String
        (cond
          [(not (empty? (& request.sysroot)))
            (resolve (& request.sysroot) true)]
          [(> (svec.len (& system)) 0) (common-dir (& system))]
          [else (string.copy (& tools-root))])]
      (when
        (empty? (& sysroot))
        (return (ErrImportPlan "sysroot has no symlink-free spelling")))
      (when (empty? (& compiler)) (set! compiler (string.copy (& tools-root))))
      (finish-roots
        floor
        profile-id
        musl
        triple
        selected
        translations
        build-id
        count
        (array sysroot compiler tools-root)
        (& tool-hosts)
        (& search)
        digests))))

;; The deepest directory that holds every path of `paths`.
(define (common-dir [paths : (& svec.Vec)]) : String
  (let
    [dir : String (fs.dirname (& (svec.get paths 0 "/")))]
    (for [i (iterator.range 1 (svec.len paths))]
      (let
        [path : String (svec.get paths i "")]
        (while (and
          (> (string.string-length (& dir)) 1)
          (not
            (prefix? (& path) (& (str_cat.str-cat (string.copy (& dir)) "/")))))
          (set! dir (parent-of (& dir)))
          (when (empty? (& dir)) (set! dir "/")))))
    dir))

(define (finish-roots
  [floor : n.RuntimeVersion]
  [profile-id : (& str)]
  [musl : bool]
  [triple : String]
  [selected : (& svec.Vec)]
  [translations : (__tl_dyn-array ModeTranslation)]
  [build-id : bool]
  [count : i64]
  [hosts : (Array String 3)]
  [tool-hosts : (& svec.Vec)]
  [search : (& svec.Vec)]
  [digests : (& (Array String 4))]) : ResultImportPlan
  (let
    [extra : svec.Vec (svec.new)]
    [search-roots : (__tl_dyn-array n.ProfileSearchRoot)
      (__tl_make-array n.ProfileSearchRoot (svec.len search))]
    [ids : (Array String 3) (array "sysroot" "compiler-runtime" "tools")]
    (for [i (iterator.range 0 (svec.len search))]
      (let
        [dir : String (svec.get search i "")]
        [best : i64 -1]
        (for [k (iterator.range 0 3)]
          (let
            [root : (& hosts str) (& (array-ref hosts k))]
            (when
              (and
                (or
                  (string.eq (& dir) root)
                  (not (empty? (& (beneath (& dir) root)))))
                (or
                  (< best 0)
                  (>
                    (string.string-length root)
                    (string.string-length (& (array-ref hosts best))))))
              (set! best k))))
        (if (>= best 0)
          (set!
            (array-ref search-roots i)
            (n.ProfileSearchRoot
              (string.copy (& (array-ref ids best)))
              (beneath (& dir) (& (array-ref hosts best)))))
          (begin
            (when
              (>= (svec.len (& extra)) max-search-roots)
              (return
                (ErrImportPlan
                  "too many -L directories lie outside the profile roots")))
            (svec.push-ref! (&mut extra) dir)
            (set!
              (array-ref search-roots i)
              (n.ProfileSearchRoot
                (str_cat.str-cat
                  "search-"
                  (string.int->string (svec.len (& extra))))
                ""))))))
    (finish-files
      floor
      profile-id
      musl
      triple
      selected
      translations
      build-id
      count
      hosts
      tool-hosts
      (& extra)
      search-roots
      digests)))

(define (finish-files
  [floor : n.RuntimeVersion]
  [profile-id : (& str)]
  [musl : bool]
  [triple : String]
  [selected : (& svec.Vec)]
  [translations : (__tl_dyn-array ModeTranslation)]
  [build-id : bool]
  [count : i64]
  [hosts : (Array String 3)]
  [tool-hosts : (& svec.Vec)]
  [extra : (& svec.Vec)]
  [search-roots : (__tl_dyn-array n.ProfileSearchRoot)]
  [digests : (& (Array String 4))]) : ResultImportPlan
  (let
    [roots : (__tl_dyn-array t.LinuxImportRoot)
      (__tl_make-array t.LinuxImportRoot (+ 3 (svec.len extra)))]
    [bindings : (__tl_dyn-array n.NativeRootBinding)
      (__tl_make-array n.NativeRootBinding (+ 3 (svec.len extra)))]
    [files : (__tl_dyn-array t.LinuxImportFile)
      (__tl_make-array t.LinuxImportFile (+ count 4))]
    [planned : (__tl_dyn-array PlannedFile)
      (__tl_make-array PlannedFile (+ count 4))]
    [ids : (Array String 3) (array "sysroot" "compiler-runtime" "tools")]
    [next : i64 0]
    (set! (array-ref roots 0) (t.LinuxImportRoot "sysroot" (t.SysrootRoot)))
    (set!
      (array-ref roots 1)
      (t.LinuxImportRoot "compiler-runtime" (t.CompilerRuntimeRoot)))
    (set! (array-ref roots 2) (t.LinuxImportRoot "tools" (t.ToolsRoot)))
    (for [k (iterator.range 0 3)]
      (set!
        (array-ref bindings k)
        (n.NativeRootBinding
          (string.copy (& (array-ref ids k)))
          (string.copy (& (array-ref hosts k))))))
    ;; A pinned library search root is bound to the directory itself.
    (for [k (iterator.range 0 (svec.len extra))]
      (let
        [id : String (str_cat.str-cat "search-" (string.int->string (+ k 1)))]
        (set!
          (array-ref roots (+ 3 k))
          (t.LinuxImportRoot (string.copy (& id)) (t.LibrarySearchRoot)))
        (set!
          (array-ref bindings (+ 3 k))
          (n.NativeRootBinding id (svec.get extra k "")))))
    (for [i (iterator.range 0 (+ (svec.len selected) 4))]
      (let
        [slots : i64 (svec.len selected)]
        [tool : bool (>= i slots)]
        [role : i64
          (if tool
            (+ first-tool-role (- i slots))
            (slot-role i))]
        [host : String
          (if tool
            (svec.get tool-hosts (- i slots) "")
            (svec.get selected i ""))]
        [id : String
          (if tool
            (role-id role)
            (slot-id selected i))]
        [kind : i64
          (if tool
            3
            (slot-kind selected i))]
        (when
          (not (empty? (& host)))
          (let
            [root : i64
              (cond
                [(!= role import_core.runtime-library-role)
                  (import_core.role-root role)]
                [(empty? (& (beneath (& host) (& (array-ref hosts 1))))) 0]
                [else 1])]
            [relative : String (beneath (& host) (& (array-ref hosts root)))]
            (when
              (empty? (& relative))
              (return
                (ErrImportPlan
                  (str_cat.str-cat "file is outside its root: " id))))
            (let
              [seen : Measured
                (measure (& (array-ref hosts root)) (& relative) kind)]
              (when
                (not (empty? (& seen.error)))
                (return
                  (ErrImportPlan
                    (str_cat.str-cat (string.copy (& id)) ": " seen.error))))
              (when
                (and
                  tool
                  (not
                    (string.eq
                      (& (hex (& seen.content.sha256)))
                      (& (array-ref (deref digests) (- i slots))))))
                (return
                  (ErrImportPlan
                    (str_cat.str-cat "tool changed since discovery: " id))))
              (set!
                (array-ref files next)
                (t.LinuxImportFile
                  (string.copy (& id))
                  (role-value role)
                  (string.copy (& (array-ref ids root)))
                  (string.copy (& relative))))
              (set!
                (array-ref planned next)
                (PlannedFile
                  id
                  (string.copy (& (array-ref hosts root)))
                  relative
                  seen.kind
                  seen.size
                  seen.content))
              (+= next 1))))))
    (let
      [reasons : (__tl_dyn-array String) (__tl_make-array String 6)]
      [conventions : (__tl_dyn-array String) (__tl_make-array String 6)]
      [evidence : (__tl_dyn-array t.LinuxEvidenceRow)
        (__tl_make-array t.LinuxEvidenceRow 4)]
      [kinds : (Array t.LinuxEvidenceKind 4)
        (array
          (t.TlsEvidence)
          (t.IfuncEvidence)
          (t.ConstructorEvidence)
          (t.UnwindEvidence))]
      (for [mode (iterator.range 0 6)]
        (set!
          (array-ref reasons mode)
          (string.copy (& (array-ref translations mode).reason)))
        (set!
          (array-ref conventions mode)
          (string.copy (& (array-ref translations mode).conventions))))
      ;; Discovery runs no feature probe, so no TLS/IFUNC/constructor/unwind
      ;; capability is claimed.
      (for [k (iterator.range 0 4)]
        (set!
          (array-ref evidence k)
          (t.LinuxEvidenceRow
            (replace! (array-ref kinds k) (t.TlsEvidence))
            (n.Unsupported (n.NotImplemented))
            (__tl_make-array t.LinuxModeKind 0)
            (__tl_make-array String 0))))
      (OkImportPlan
        (ImportPlan
          (t.LinuxImportRequest
            t.linux-import-schema-version
            (string.copy profile-id)
            (cast 1 : u32)
            (n.LinuxX86_64)
            triple
            (n.SysVAMD64)
            (if musl
              (t.LinuxMusl)
              (t.LinuxGlibc))
            floor
            roots
            files
            (import-modes (&mut translations))
            evidence
            ;; Every link input is a sealed file row; the plan's ordered -L
            ;; directories are the default search roots.
            search-roots
            (n.DebugPolicy
              (n.DwarfDebug)
              (if build-id
                (n.ContentBuildId)
                (n.NoBuildId))
              (n.NoPdb)
              true))
          bindings
          planned
          reasons
          conventions)))))

;; ---- import ------------------------------------------------------------------
;: The importer outcome plus what the final observation hashed.
(defstruct ImportRun
  (outcome t.LinuxImportOutcome)
  (files-hashed i64)
  (bytes-hashed u64))

;: An import run, or the file that changed after the plan was made.
(defenum ResultImportRun
  (:must-use)
  (OkImportRun ImportRun)
  (ErrImportRun String))

(define (same-content? [a : (& n.ContentIdentity)] [b : (& n.ContentIdentity)]) : bool
  (and
    (= a.algorithm-version b.algorithm-version)
    (all? [i (iterator.range 0 32)]
      (= (array-ref a.sha256 i) (array-ref b.sha256 i)))))

;: Re-observe every planned file through the rooted no-follow open, require
;: the identity the plan recorded, then run the explicit importer.
(define (import-plan [planned : (& p ImportPlan)]) : ResultImportRun
  (let
    [count : i64 (array-length (& planned.files))]
    [bytes : u64 (cast 0 : u64)]
    (match (linux_import.observe-linux-files
      (& planned.request)
      (& planned.roots))
      [(LinuxObserveRejected why)
        (ErrImportRun
          (str_cat.str-cat
            "file changed between discovery and import: "
            (rv.rejection-text (& why))))]
      [(LinuxObserved binding)
        (for [i (iterator.range 0 count)]
          (let
            [file : (& p PlannedFile) (& (array-ref planned.files i))]
            [seen : (& binding t.LinuxFileObservation)
              (& (array-ref binding.observations i))]
            (when
              (or
                (!= seen.size file.size)
                (not (same-content? (& seen.content) (& file.content))))
              (return
                (ErrImportRun
                  (str_cat.str-cat
                    "file changed between discovery and import: "
                    (string.copy (& file.id))))))
            (set! bytes (+ bytes seen.size))))
        (OkImportRun
          (ImportRun
            (linux_import.import-linux-profiles (& planned.request) (& binding))
            count
            bytes))])))

;; ---- caller facts and report -------------------------------------------------
;: A caller-declared runtime floor or the reason it is malformed.
(defenum ResultRuntimeFloor
  (OkRuntimeFloor n.RuntimeVersion)
  (ErrRuntimeFloor String))

;: Parse `MAJOR.MINOR[.PATCH]`, each part one to six decimal digits.
(define (parse-runtime-floor [text : (& str)]) : ResultRuntimeFloor
  (let
    [parts : (Array u32 3) (make-array u32 3)]
    [count : i64 0]
    [digits : i64 0]
    [value : i64 0]
    (for [i (iterator.range 0 (+ (string.string-length text) 1))]
      (let
        [c : i64
          (if (< i (string.string-length text))
            (byte text i)
            46)]
        (cond
          [(and (>= c 48) (<= c 57) (< digits 6))
            (set! value (+ (* value 10) (- c 48)))
            (+= digits 1)]
          [(and (= c 46) (> digits 0) (< count 3))
            (set! (array-ref parts count) (cast value : u32))
            (+= count 1)
            (set! digits 0)
            (set! value 0)]
          [else
            (return
              (ErrRuntimeFloor
                "runtime floor must be MAJOR.MINOR[.PATCH] with 1-6 digit parts"))])))
    (if (< count 2)
      (ErrRuntimeFloor
        "runtime floor must be MAJOR.MINOR[.PATCH] with 1-6 digit parts")
      (OkRuntimeFloor
        (n.RuntimeVersion
          (array-ref parts 0)
          (array-ref parts 1)
          (array-ref parts 2))))))

(define (floor-text [floor : (& n.RuntimeVersion)]) : String
  (str_cat.str-cat
    (string.int->string (cast floor.major : i64))
    "."
    (string.int->string (cast floor.minor : i64))
    "."
    (string.int->string (cast floor.patch : i64))))

(define (mode-status-text [reason : (& str)] [status : (& t.LinuxModeStatus)]) : String
  (if (not (empty? reason))
    (str_cat.str-cat "unsupported " (host.quoted reason))
    (match status
      [(ModeProfile _ frame identity)
        (str_cat.str-cat
          "profile sha256 "
          (hex (& identity.sha256))
          " frame-bytes "
          (string.int->string (array-length frame)))]
      [(ModeNotSupported (DeclaredUnsupported _))
        (string.copy "unsupported \"declared unsupported\"")])))

;: Canonical text of an import: the selected files with their rooted
;: identities, then one line per mode with its profile fingerprint or the
;: reason it is unsupported, and its recorded linker conventions.
(define (render-import
  [planned : (& p ImportPlan)]
  [result : (& t.LinuxImportResult)]) : String
  (let
    [out : text_buf.TextBuf (text_buf.empty)]
    (text_buf.append!
      out
      (str_cat.str-cat
        "import translation "
        (string.int->string (cast translation-version : i64))
        " profile "
        (host.quoted (& planned.request.profile-id))
        " runtime-floor "
        (floor-text (& planned.request.runtime-floor))
        "\n"))
    ;; Machine-local root bindings: where each logical root lies on this host
    ;; (never in profile bytes), so a later use can revalidate the profile.
    (for [root (& planned.roots)]
      (text_buf.append!
        out
        (str_cat.str-cat
          "root "
          (string.copy (& root.root-id))
          " "
          (host.quoted (& root.host-path))
          "\n")))
    (for [i (iterator.range 0 (array-length (& planned.files)))]
      (let
        [file : (& p PlannedFile) (& (array-ref planned.files i))]
        (text_buf.append!
          out
          (str_cat.str-cat
            "file "
            (string.copy (& file.id))
            " "
            (string.copy (& (array-ref planned.request.files i).root-id))
            " "
            (host.quoted (& file.relative))
            " size "
            (string.int->string (cast file.size : i64))
            " sha256 "
            (hex (& file.content.sha256))
            "\n"))))
    (for [row (& planned.request.search-roots)]
      (text_buf.append!
        out
        (str_cat.str-cat
          "search "
          (string.copy (& row.root-id))
          " "
          (host.quoted (& row.relative))
          "\n")))
    (for [i (iterator.range 0 (array-length (& result.modes)))]
      (text_buf.append!
        out
        (str_cat.str-cat
          "mode "
          (import_core.mode-key i)
          " "
          (mode-status-text
            (& (array-ref planned.reasons i))
            (& (array-ref result.modes i).status))
          "\n"))
      (when
        (not (empty? (& (array-ref planned.conventions i))))
        (text_buf.append!
          out
          (str_cat.str-cat
            "  conventions "
            (host.quoted (& (array-ref planned.conventions i)))
            "\n"))))
    (text_buf.render out)))

;: The per-mode translation reasons of a plan, for a rejected import.
(define (render-reasons [planned : (& ImportPlan)]) : String
  (let
    [out : text_buf.TextBuf (text_buf.empty)]
    (for [i (iterator.range 0 (array-length (& planned.reasons)))]
      (when
        (not (empty? (& (array-ref planned.reasons i))))
        (text_buf.append!
          out
          (str_cat.str-cat
            "mode "
            (import_core.mode-key i)
            " unsupported "
            (host.quoted (& (array-ref planned.reasons i)))
            "\n"))))
    (text_buf.render out)))

;: Whether any final-link mode translated. A profile seals the runtime files
;: its final links select, so without one there is nothing to import.
(define (importable? [planned : (& ImportPlan)]) : bool
  (any? [mode (iterator.range 1 (array-length (& planned.reasons)))]
    (empty? (& (array-ref planned.reasons mode)))))