;# Public no-execution Linux glibc/musl toolchain import boundary (#7510).
;# Callers supply the typed request plus root bindings and file observations.
;# `observe-linux-files` produces those observations through rooted
;# revalidation (#7508); the import itself reads nothing, and no environment,
;# process or discovery service is reachable from here.
(import native_link_manifest_types as n)
(import toolchain_profile_linux_import_types as t)
(import toolchain_profile_linux_import_core as import_core)
(import toolchain_profile_revalidate as rv)
(import stdlib.iterator)
(import stdlib.string)

(defenum LinuxObserveOutcome
  (LinuxObserved t.LinuxImportBinding)
  (LinuxObserveRejected rv.RevalidateRejection))

;; ELF DYN is both a shared object and a PIE executable: the role names which.
(define (observed-kind
  [role : (& t.LinuxFileRole)]
  [row : (& rv.ToolchainFileObservation)]) : t.LinuxObservedKind
  (cond
    [(rv.shape-ok? (& (rv.ArchiveFile)) row) (t.ObservedArchive)]
    [(or (not (rv.shape-ok? (& (rv.ElfFile)) row)) (< row.head-length 18))
      (t.ObservedOther)]
    [else
      (match (+
        (cast (array-ref row.head 16) : i64)
        (* 256 (cast (array-ref row.head 17) : i64)))
        [1 (t.ObservedObject)]
        [2 (t.ObservedExecutable)]
        [3
          (match role
            [(or (t.Assembler) (t.Archiver) (t.Linker) (t.Driver))
              (t.ObservedExecutable)]
            [_ (t.ObservedSharedObject)])]
        [_ (t.ObservedOther)])]))

;: Observe every request file beneath its bound root: no symlink or `..`
;: escape, the acquired file's size and full SHA-256, and its kind from its
;: leading bytes. Every default search root must also still be a real
;: directory beneath its root. The first failing row rejects the whole
;: binding.
(define (observe-linux-files
  [request : (& r t.LinuxImportRequest)]
  [roots : (& b (__tl_dyn-array n.NativeRootBinding))]) : LinuxObserveOutcome
  (let
    [count : i64 (array-length (& request.files))]
    [seals : (__tl_dyn-array rv.ToolchainFileSeal)
      (__tl_make-array
        rv.ToolchainFileSeal
        (+ count (array-length (& request.search-roots))))]
    (for [i (iterator.range 0 count)]
      (let
        [file : (& r t.LinuxImportFile) (& (array-ref request.files i))]
        (set!
          (array-ref seals i)
          (rv.ToolchainFileSeal
            (string.copy (& file.root-id))
            (string.copy (& file.relative))
            (rv.AnyFile)
            -1
            (n.UnspecifiedContent)))))
    (for [i (iterator.range 0 (array-length (& request.search-roots)))]
      (set!
        (array-ref seals (+ count i))
        (rv.directory-seal (& (array-ref request.search-roots i)))))
    (match (rv.revalidate
      (& (rv.ToolchainRootBindings rv.bindings-version (rv.copy-roots roots)))
      (& seals)
      true
      rv.max-total-bytes)
      [(rv.InventoryRejected why) (LinuxObserveRejected why)]
      [(rv.InventoryAdmitted rows)
        (let
          [observations : (__tl_dyn-array t.LinuxFileObservation)
            (__tl_make-array t.LinuxFileObservation count)]
          (for [i (iterator.range 0 count)]
            (let
              [file : (& r t.LinuxImportFile) (& (array-ref request.files i))]
              [row : (& rows rv.ToolchainFileObservation)
                (& (array-ref rows i))]
              (set!
                (array-ref observations i)
                (t.LinuxFileObservation
                  (string.copy (& file.root-id))
                  (string.copy (& file.relative))
                  (observed-kind (& file.role) row)
                  (cast row.size : u64)
                  (n.ContentIdentity (cast 1 : u32) row.sha256)))))
          (LinuxObserved
            (t.LinuxImportBinding (rv.copy-roots roots) observations)))])))

;: One validated, fingerprinted profile per supported mode, a stable
;: per-mode Unsupported otherwise, and the tool identities as a separate list.
(define (import-linux-profiles
  [request : (& r t.LinuxImportRequest)]
  [binding : (& b t.LinuxImportBinding)]) : t.LinuxImportOutcome
  (import_core.import-request request binding))