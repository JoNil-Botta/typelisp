;# Public no-execution Linux glibc/musl toolchain import boundary (#7510).
;# Callers supply the typed request plus root bindings and file observations;
;# producing those observations securely belongs to #7508. No filesystem,
;# environment, process or discovery service is reachable from here.
(import toolchain_profile_linux_import_types as t)
(import toolchain_profile_linux_import_core as import_core)

;: One validated, fingerprinted profile per supported mode, a stable
;: per-mode Unsupported otherwise, and the tool identities as a separate list.
(define (import-linux-profiles
  [request : (& r t.LinuxImportRequest)]
  [binding : (& b t.LinuxImportBinding)]) : t.LinuxImportOutcome
  (import_core.import-request request binding))