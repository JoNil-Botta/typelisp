;# Plain data produced by Linux GCC/Clang discovery.
;#
;# A discovered request carries only facts read from bounded driver probes
;# and the pinned identities of the files they named. It is the input to the
;# explicit Linux importer (#7510): every field maps onto one request field
;# there (target/ABI, runtime family, tool identities, ordered per-mode link
;# rows or an unsupported reason). Paths are the absolute spellings the
;# driver reported; assigning them to logical roots and revalidating them is
;# the importer's job.
;: The declared driver command-line dialect.
(defenum LinuxDriverDialect
  (DialectGcc)
  (DialectClang))

;: The C runtime family, decided only from consistent evidence.
(defenum LinuxRuntimeFamily
  (RuntimeGlibc)
  (RuntimeMusl)
  (RuntimeUnknown String))

;: The six independently probed output modes.
(defenum LinuxOutputMode
  (ModeRelocatable)
  (ModeNonPie)
  (ModePie)
  (ModeStatic)
  (ModeStaticPie)
  (ModeShared))

;: One pinned file: absolute path, exact length and SHA-256.
(defstruct DiscoveredFile
  (path String)
  (size i64)
  (digest String))

;: A resolved auxiliary tool or the stable reason it is unsupported.
(defenum DiscoveredTool
  (ToolResolved DiscoveredFile)
  (ToolUnsupported String))

;: One ordered linker argument. The fixed probe object and output operands
;: become typed caller insertion roles.
(defenum LinkArg
  (LinkLiteral String)
  (LinkCallerObjects)
  (LinkCallerOutput))

;: The direct-linker argv (after `argv[0]`, which is the resolved linker)
;: for one output mode, or the reason that mode is unsupported.
(defstruct DiscoveredLinkPlan
  (mode LinuxOutputMode)
  (supported bool)
  (reason String)
  (args (__tl_dyn-array LinkArg)))

;: Probe-runner measurements of one discovery run: probe count, retained
;: output bytes and wall time. They vary between runs, so `render` omits them.
(defstruct DiscoveryMetrics
  (probes i64)
  (output-bytes i64)
  (elapsed-ms i64))

;: The discovered explicit Linux import request.
(defstruct LinuxDiscoveredImportRequest
  (schema u32)
  (dialect LinuxDriverDialect)
  (driver DiscoveredFile)
  (target-triple String)
  (driver-version String)
  (sysroot String)
  (runtime LinuxRuntimeFamily)
  (loader String)
  (program-dirs (__tl_dyn-array String))
  (library-dirs (__tl_dyn-array String))
  (assembler DiscoveredTool)
  (linker DiscoveredTool)
  (archiver DiscoveredTool)
  (plans (__tl_dyn-array DiscoveredLinkPlan))
  (metrics DiscoveryMetrics))

;: Schema version of `LinuxDiscoveredImportRequest`.
(define discovered-request-schema : u32
  1)

;: Every output mode in canonical order.
(define (output-modes) : (Array LinuxOutputMode 6)
  (array
    (ModeRelocatable)
    (ModeNonPie)
    (ModePie)
    (ModeStatic)
    (ModeStaticPie)
    (ModeShared)))

;: Stable name of an output mode.
(define (mode-name [mode : (& LinuxOutputMode)]) : String
  (match mode
    [(ModeRelocatable) "relocatable"]
    [(ModeNonPie) "non-pie"]
    [(ModePie) "pie"]
    [(ModeStatic) "static"]
    [(ModeStaticPie) "static-pie"]
    [(ModeShared) "shared"]))

;: The driver flag selecting an output mode.
(define (mode-flag [mode : (& LinuxOutputMode)]) : String
  (match mode
    [(ModeRelocatable) "-r"]
    [(ModeNonPie) "-no-pie"]
    [(ModePie) "-pie"]
    [(ModeStatic) "-static"]
    [(ModeStaticPie) "-static-pie"]
    [(ModeShared) "-shared"]))

;: Stable name of a dialect.
(define (dialect-name [dialect : (& LinuxDriverDialect)]) : String
  (match dialect
    [(DialectGcc) "gcc"]
    [(DialectClang) "clang"]))