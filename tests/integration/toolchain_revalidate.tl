;; Use-time revalidation of sealed toolchain files beneath logical root
;; bindings on Linux (#7508): escapes, symlinks, nonregular nodes, wrong
;; size, kind and digest are rejected by row; two safe roots holding the same
;; bytes validate to the same inventory; the Linux importer's observations
;; come from the same walk. No installed toolchain is needed.
(import native_link_manifest_types as n)
(import toolchain_profile_linux_import as linux_import)
(import toolchain_profile_linux_import_types as t)
(import toolchain_profile_revalidate as rv)
(import stdlib.byte_buf)
(import stdlib.crypto_sha256 as sha)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.process)
(import stdlib.string)
(import stdlib.str_cat)

(define failures : i64
  0)

(define (check! [ok : bool] [message : String]) : unit
  (unless ok (io.eprintln "{}" message) (set! failures (+ failures 1))))

;; A fake ELF object: 7f 'E' 'L' 'F' and `text`.
(define (elf [text : String]) : byte_buf.ByteBuf
  (byte_buf.append-string
    (byte_buf.push (byte_buf.new) (cast 127 : u8))
    (str_cat.str-cat "ELF" text)))

(define (crt1) : byte_buf.ByteBuf
  (elf " crt1 startup object"))

(define (libc) : byte_buf.ByteBuf
  (byte_buf.from-string "!<arch>\nlibc archive members"))

;; Run one /bin/sh script; the fixture needs symlinks and a FIFO.
(define (sh! [script : String]) : unit
  (check!
    (match (process.output
      (process.command
        "/bin/sh"
        (process.args-cons "-c" (process.args-single (string.copy (& script))))))
      [(process.OkProcessOutput out) (= out.status 0)]
      [_ false])
    (str_cat.str-cat "fixture script failed: " script)))

(define (write! [path : String] [data : byte_buf.ByteBuf]) : unit
  (check!
    (io.result-unit-ok?
      (io.try-write-file (& path) (byte_buf.as-bytes (& data))))
    (str_cat.str-cat "cannot write " path)))

(define (seal
  [relative : (& str)]
  [shape : rv.FileShape]
  [data : byte_buf.ByteBuf]) : rv.ToolchainFileSeal
  (rv.ToolchainFileSeal
    "sysroot"
    (string.copy relative)
    shape
    (byte_buf.len (& data))
    (n.ExactContent
      (match (sha.digest (byte_buf.as-bytes (& data)))
        [(sha.Sha256FinalizeOk value)
          (n.ContentIdentity (cast 1 : u32) (sha.digest-bytes (& value)))]
        [_ (n.ContentIdentity (cast 1 : u32) (make-array u8 32))]))))

(define (one [row : rv.ToolchainFileSeal]) : (__tl_dyn-array
    rv.ToolchainFileSeal)
  (__tl_make-array row))

(define (profile-rows) : (__tl_dyn-array rv.ToolchainFileSeal)
  (__tl_make-array
    (seal "usr/lib/crt1.o" (rv.ElfFile) (crt1))
    (seal "usr/lib/libc.a" (rv.ArchiveFile) (libc))))

(define (bindings [root : (& str)]) : rv.ToolchainRootBindings
  (let
    [roots : (__tl_dyn-array n.NativeRootBinding)
      (__tl_make-array n.NativeRootBinding 1)]
    (set!
      (array-ref roots 0)
      (n.NativeRootBinding "sysroot" (string.copy root)))
    (rv.ToolchainRootBindings rv.bindings-version roots)))

(define (outcome [inventory : (& rv.ToolchainInventory)]) : String
  (match inventory
    [(rv.InventoryAdmitted _) "admitted"]
    [(rv.InventoryRejected why) (rv.reason-name (& why.reason))]))

(define (expect!
  [name : (& str)]
  [inventory : rv.ToolchainInventory]
  [want : (& str)]) : unit
  (let
    [got : String (outcome (& inventory))]
    (check!
      (string.eq (& got) want)
      (str_cat.str-cat
        (string.copy name)
        ": expected "
        (string.copy want)
        ", got "
        got))))

(define (expect-row!
  [name : (& str)]
  [root : (& str)]
  [row : rv.ToolchainFileSeal]
  [want : (& str)]) : unit
  (expect!
    name
    (rv.revalidate (& (bindings root)) (& (one row)) false rv.max-total-bytes)
    want))

(define (same-inventory?
  [left : (& rv.ToolchainInventory)]
  [right : (& rv.ToolchainInventory)]) : bool
  (match left
    [(rv.InventoryAdmitted a)
      (match right
        [(rv.InventoryAdmitted b)
          (and
            (= (array-length a) (array-length b))
            (all? [i (iterator.range 0 (array-length a))]
              (and
                (= (array-ref a i).size (array-ref b i).size)
                (array-ref a i).hashed
                (all? [j (iterator.range 0 32)]
                  (=
                    (array-ref (array-ref a i).sha256 j)
                    (array-ref (array-ref b i).sha256 j))))))]
        [_ false])]
    [_ false]))

(define (admitted-cases [dir : (& str)]) : unit
  (let
    [sys : String (str_cat.str-cat (string.copy dir) "/sys")]
    [copy : String (str_cat.str-cat (string.copy dir) "/copy")]
    [first : rv.ToolchainInventory
      (rv.revalidate
        (& (bindings (& sys)))
        (& (profile-rows))
        false
        rv.max-total-bytes)]
    [second : rv.ToolchainInventory
      (rv.revalidate
        (& (bindings (& copy)))
        (& (profile-rows))
        false
        rv.max-total-bytes)]
    (check! (string.eq (& (outcome (& first))) "admitted") "sealed rows admit")
    (check!
      (same-inventory? (& first) (& second))
      "one profile bound to two roots holding the same bytes validates alike")
    (expect-row!
      "head-only row"
      (& sys)
      (rv.ToolchainFileSeal
        "sysroot"
        "usr/lib/libc.a"
        (rv.ArchiveFile)
        -1
        (n.UnspecifiedContent))
      "admitted")))

(define (binding-cases [dir : (& str)]) : unit
  (let
    [sys : String (str_cat.str-cat (string.copy dir) "/sys")]
    [twice : (__tl_dyn-array n.NativeRootBinding)
      (__tl_make-array n.NativeRootBinding 2)]
    [unbound : rv.ToolchainFileSeal (seal "usr/lib/crt1.o" (rv.ElfFile) (crt1))]
    (set!
      (array-ref twice 0)
      (n.NativeRootBinding "sysroot" (string.copy (& sys))))
    (set!
      (array-ref twice 1)
      (n.NativeRootBinding "sysroot" (string.copy (& sys))))
    (expect!
      "duplicate binding"
      (rv.revalidate
        (& (rv.ToolchainRootBindings rv.bindings-version twice))
        (& (profile-rows))
        false
        rv.max-total-bytes)
      "duplicate-binding")
    (expect!
      "relative binding root"
      (rv.revalidate
        (& (bindings "sys"))
        (& (profile-rows))
        false
        rv.max-total-bytes)
      "invalid-binding")
    (expect!
      "unknown bindings version"
      (rv.revalidate
        (&
          (rv.ToolchainRootBindings
            (cast 2 : u32)
            (__tl_make-array n.NativeRootBinding 0)))
        (& (profile-rows))
        false
        rv.max-total-bytes)
      "unsupported-bindings-version")
    (set! unbound.root-id "compiler-rt")
    (expect-row! "missing binding" (& sys) unbound "missing-binding")))

(define (path-cases [dir : (& str)]) : unit
  (let
    [sys : String (str_cat.str-cat (string.copy dir) "/sys")]
    (expect-row!
      "parent traversal"
      (& sys)
      (seal "usr/../usr/lib/crt1.o" (rv.ElfFile) (crt1))
      "invalid-path")
    (expect-row!
      "rooted path"
      (& sys)
      (seal "/usr/lib/crt1.o" (rv.ElfFile) (crt1))
      "invalid-path")
    (expect-row!
      "leaf symlink out of the root"
      (& sys)
      (seal "usr/lib/escape.o" (rv.ElfFile) (crt1))
      "escapes-root")
    (expect-row!
      "leaf symlink inside the root"
      (& sys)
      (seal "usr/lib/alias.o" (rv.ElfFile) (crt1))
      "escapes-root")
    ;; The no-follow walk sees a symlinked directory as a non-directory node.
    (expect-row!
      "directory symlink out of the root"
      (& sys)
      (seal "usr/outside/crt1.o" (rv.ElfFile) (crt1))
      "unexpected-node")
    (expect-row!
      "fifo"
      (& sys)
      (seal "usr/lib/fifo.o" (rv.ElfFile) (crt1))
      "unexpected-node")
    (expect-row!
      "directory"
      (& sys)
      (seal "usr/lib/dir.o" (rv.ElfFile) (crt1))
      "unexpected-node")
    (expect-row!
      "missing"
      (& sys)
      (seal "usr/lib/crtn.o" (rv.ElfFile) (crt1))
      "missing-file")))

(define (content-cases [dir : (& str)]) : unit
  (let
    [sys : String (str_cat.str-cat (string.copy dir) "/sys")]
    [longer : rv.ToolchainFileSeal (seal "usr/lib/crt1.o" (rv.ElfFile) (crt1))]
    [shorter : rv.ToolchainFileSeal (seal "usr/lib/crt1.o" (rv.ElfFile) (crt1))]
    (set! longer.size (+ longer.size 1))
    (set! shorter.size (- shorter.size 1))
    (expect-row! "declared size too large" (& sys) longer "wrong-size")
    (expect-row! "declared size too small" (& sys) shorter "wrong-size")
    (expect-row!
      "archive sealed as an ELF object"
      (& sys)
      (seal "usr/lib/libc.a" (rv.ElfFile) (libc))
      "wrong-kind")
    ;; Same length, different bytes, after the row was sealed.
    (write!
      (str_cat.str-cat (string.copy (& sys)) "/usr/lib/crt1.o")
      (elf " crt1 startup OBJECT"))
    (expect-row!
      "same-length content change"
      (& sys)
      (seal "usr/lib/crt1.o" (rv.ElfFile) (crt1))
      "wrong-digest")
    ;; Growth after sealing.
    (write!
      (str_cat.str-cat (string.copy (& sys)) "/usr/lib/libc.a")
      (byte_buf.from-string "!<arch>\nlibc archive members plus"))
    (expect-row!
      "grown file"
      (& sys)
      (seal "usr/lib/libc.a" (rv.ArchiveFile) (libc))
      "wrong-size")))

;; An ELF header prefix with e_type `kind` (1 REL, 3 DYN), then `text`.
(define (elf-typed [kind : i64] [text : String]) : byte_buf.ByteBuf
  (let
    [out : byte_buf.ByteBuf (elf "")]
    (for [_ (iterator.range 4 16)]
      (set! out (byte_buf.push out (cast 0 : u8))))
    (set! out (byte_buf.push out (cast kind : u8)))
    (set! out (byte_buf.push out (cast 0 : u8)))
    (byte_buf.append-string out text)))

(define (import-request [linker : String]) : t.LinuxImportRequest
  (let
    [roots : (__tl_dyn-array t.LinuxImportRoot)
      (__tl_make-array t.LinuxImportRoot 2)]
    [files : (__tl_dyn-array t.LinuxImportFile)
      (__tl_make-array t.LinuxImportFile 3)]
    (set! (array-ref roots 0) (t.LinuxImportRoot "sysroot" (t.SysrootRoot)))
    (set! (array-ref roots 1) (t.LinuxImportRoot "tools" (t.ToolsRoot)))
    (set!
      (array-ref files 0)
      (t.LinuxImportFile "crt1" (t.Crt1) "sysroot" "usr/lib/rel.o"))
    (set!
      (array-ref files 1)
      (t.LinuxImportFile "libc-a" (t.LibcArchive) "sysroot" "usr/lib/libc.a"))
    (set!
      (array-ref files 2)
      (t.LinuxImportFile "ld" (t.Linker) "tools" linker))
    (t.LinuxImportRequest
      t.linux-import-schema-version
      "observe"
      (cast 1 : u32)
      (n.LinuxX86_64)
      "x86_64-unknown-linux-gnu"
      (n.SysVAMD64)
      (t.LinuxGlibc)
      (n.RuntimeVersion (cast 2 : u32) (cast 17 : u32) (cast 0 : u32))
      roots
      files
      (__tl_make-array t.LinuxImportMode 0)
      (__tl_make-array t.LinuxEvidenceRow 0)
      (__tl_make-array n.ProfileSearchRoot 0)
      (n.DebugPolicy (n.DwarfDebug) (n.NoBuildId) (n.NoPdb) true))))

(define (kind-name [kind : (& t.LinuxObservedKind)]) : String
  (match kind
    [(t.ObservedObject) "object"]
    [(t.ObservedArchive) "archive"]
    [(t.ObservedSharedObject) "shared"]
    [(t.ObservedExecutable) "executable"]
    [_ "other"]))

(define (observe-cases [dir : (& str)]) : unit
  (let
    [roots : (__tl_dyn-array n.NativeRootBinding)
      (__tl_make-array n.NativeRootBinding 2)]
    (set!
      (array-ref roots 0)
      (n.NativeRootBinding "sysroot" (str_cat.str-cat (string.copy dir) "/sys")))
    (set!
      (array-ref roots 1)
      (n.NativeRootBinding "tools" (str_cat.str-cat (string.copy dir) "/tools")))
    (match (linux_import.observe-linux-files
      (& (import-request "bin/ld"))
      (& roots))
      [(linux_import.LinuxObserved binding)
        (let
          [kinds : String ""]
          (for [i (iterator.range 0 (array-length (& binding.observations)))]
            (set!
              kinds
              (str_cat.str-cat
                kinds
                (kind-name (& (array-ref binding.observations i).kind))
                " ")))
          (check!
            (string.eq (& kinds) "object archive executable ")
            (str_cat.str-cat "observed kinds: " kinds))
          (check!
            (=
              (cast (array-ref binding.observations 2).size : i64)
              (byte_buf.len (& (elf-typed 3 " pie linker"))))
            "observed tool size"))]
      [(linux_import.LinuxObserveRejected why)
        (check! false (str_cat.str-cat "observe: " (rv.rejection-text (& why))))])
    (check!
      (match (linux_import.observe-linux-files
        (& (import-request "bin/ld.link"))
        (& roots))
        [(linux_import.LinuxObserveRejected why)
          (string.eq (& (rv.reason-name (& why.reason))) "escapes-root")]
        [_ false])
      "a symlinked tool is never observed")))

;; Rows hashed for import declare no size or digest. Once the earlier rows
;; spend the byte budget, a later row is over the limit, never admitted
;; unhashed.
(define (budget-cases [dir : (& str)]) : unit
  (let
    [copy : String (str_cat.str-cat (string.copy dir) "/copy")]
    [rows : (__tl_dyn-array rv.ToolchainFileSeal) (profile-rows)]
    [budget : i64 (+ (array-ref rows 0).size 1)]
    (for [i (iterator.range 0 2)]
      (set! (array-ref rows i).size -1)
      (set! (array-ref rows i).shape (rv.AnyFile))
      (set! (array-ref rows i).content (n.UnspecifiedContent)))
    (expect!
      "unsized rows within the budget"
      (rv.revalidate (& (bindings (& copy))) (& rows) true rv.max-total-bytes)
      "admitted")
    (match (rv.revalidate (& (bindings (& copy))) (& rows) true budget)
      [(rv.InventoryRejected why)
        (check!
          (and
            (= why.row 1)
            (string.eq (& (rv.reason-name (& why.reason))) "limit-exceeded"))
          (str_cat.str-cat
            "unsized row past the budget: "
            (rv.rejection-text (& why))))]
      [_ (check! false "an unsized row past the budget must not be admitted")])))

(define (main) : i64
  (match (fs.try-create-temp-dir "typelisp-toolchain-revalidate")
    [(OkIoString dir)
      (sh!
        (str_cat.str-cat
          "set -e; cd '"
          (string.copy (& dir))
          "'; mkdir -p sys/usr/lib copy/usr/lib other sys/usr/lib/dir.o;"
          " ln -s ../../../other/secret.o sys/usr/lib/escape.o;"
          " ln -s crt1.o sys/usr/lib/alias.o;"
          " ln -s ../../other sys/usr/outside;"
          " mkfifo sys/usr/lib/fifo.o; mkdir -p tools/bin;"
          " ln -s ld tools/bin/ld.link"))
      (write!
        (str_cat.str-cat (string.copy (& dir)) "/sys/usr/lib/rel.o")
        (elf-typed 1 " relocatable"))
      (write!
        (str_cat.str-cat (string.copy (& dir)) "/tools/bin/ld")
        (elf-typed 3 " pie linker"))
      (write! (str_cat.str-cat (string.copy (& dir)) "/other/secret.o") (crt1))
      (write! (str_cat.str-cat (string.copy (& dir)) "/other/crt1.o") (crt1))
      (for [i (iterator.range 0 2)]
        (let
          [root : String
            (str_cat.str-cat
              (string.copy (& dir))
              (if (= i 0)
                "/sys"
                "/copy"))]
          (write!
            (str_cat.str-cat (string.copy (& root)) "/usr/lib/crt1.o")
            (crt1))
          (write!
            (str_cat.str-cat (string.copy (& root)) "/usr/lib/libc.a")
            (libc))))
      (admitted-cases (& dir))
      (binding-cases (& dir))
      (path-cases (& dir))
      (observe-cases (& dir))
      (budget-cases (& dir))
      (content-cases (& dir))
      (sh! (str_cat.str-cat "rm -rf '" (string.copy (& dir)) "'"))]
    [(ErrIoString _) (check! false "temporary directory")])
  (if (= failures 0)
    42
    1))