;; inspect_cli_core.tl - Public tlci inspection command.
(import stdlib.iterator)
(import compiler_owned_view as owned_view)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(cfg embedded-stdlib-tlci (import compiler_embedded_stdlib_tlci))
(import tlci_core)
(import compiler_tli_types as tli)
(import tli_cli_core as tli_cli)
(import stdlib.byte_le)
(import stdlib.fs)
(import stdlib.vector)
(import (vector.vector String) as svec)
(import cli_event_core as events)
(import cli_option_core as cli_option)

;; The option table, shared with the dispatcher's `--message-format` scan.
(define (tlci-inspect-cli-options)
  (:cold) : String
  (str_cat.str-cat "--target <target> " (tli_cli.tli-sysroot-cli-options)))

(define (tlci-inspect-classification-name
  [image : (& image tlci_core.TlciImage)])
  (:cold) : String
  (match (tlci_core.tlci-image-classify image)
    [(MetadataOnly) "metadata-only"]
    [(CodeBearing) "code-bearing"]))

;; A header-described region of the image: a byte section, or a table of
;; `records` fixed-size records (-1 for a byte section).
(defstruct TlciInspectSection
  (name String)
  (offset i64)
  (bytes i64)
  (records i64))

(define tlci-inspect-section-count : i64
  8)

;; Section `index` of the image header, in file order.
(define (tlci-inspect-section
  [bytes : (& bytes (__tl_dyn-array u8))]
  [image : (& image tlci_core.TlciImage)]
  [index : i64])
  (:cold) : TlciInspectSection
  (let
    [table : i64 (+ 104 (* 16 (- index 4)))]
    [section : i64 (+ 40 (* 16 index))]
    (cond
      [(= index 0)
        (TlciInspectSection
          "compiler-build-hash"
          (tlci_core.tlci-read-u64 bytes 32)
          (tlci_core.tlci-read-u64 bytes 40)
          -1)]
      [(< index 4)
        (TlciInspectSection
          (cond [(= index 1) "metadata"] [(= index 2) "rodata"] [else "code"])
          (tlci_core.tlci-read-u64 bytes section)
          (tlci_core.tlci-read-u64 bytes (+ section 8))
          -1)]
      [(< index 7)
        (let
          [count : i64 (tlci_core.tlci-read-u64 bytes (+ table 8))]
          (TlciInspectSection
            (cond
              [(= index 4) "fixups"]
              [(= index 5) "entries"]
              [else "symbols"])
            (tlci_core.tlci-read-u64 bytes table)
            (*
              count
              (cond
                [(= index 4) tlci_core.tlci-section-fixup-record-size]
                [(= index 5) tlci_core.tlci-section-entry-record-size]
                [else tlci_core.tlci-section-symbol-record-size]))
            count))]
      [else
        (TlciInspectSection
          "imports"
          (tlci_core.tlci-read-u64
            bytes
            tlci_core.tlci-import-section-field-offset)
          (array-length image.imports)
          (tlci_core.tlci-read-u64
            bytes
            tlci_core.tlci-import-count-field-offset))])))

(define (tlci-inspect-section-line [section : TlciInspectSection])
  (:cold) : String
  (str_cat.str-cat
    "  "
    section.name
    ": offset="
    (string.int->string section.offset)
    (if (< section.records 0)
      ""
      (str_cat.str-cat " records=" (string.int->string section.records)))
    " bytes="
    (string.int->string section.bytes)
    "\n"))

(define (tlci-inspect-spmd-specializations
  [items : tlci_core.TlciSpmdSpecializations])
  (:cold) : String
  (let
    [count : i64 (tlci_core.tlci-spmd-specializations-len items)]
    [out : String ""]
    (for [index (iterator.range 0 count)]
      (let
        [item : tlci_core.TlciSpmdSpecialization
          (tlci_core.tlci-spmd-specializations-ref items index)]
        (set!
          out
          (str_cat.str-cat
            out
            "    specialization: abi="
            item.abi
            " backend="
            item.backend
            " lanes="
            (string.int->string item.lanes)
            " args="
            item.args
            " result="
            item.result
            " index-param="
            (string.int->string item.index-param)
            " symbol="
            item.symbol
            "\n"))))
    out))

(define (tlci-inspect-spmd-callables
  [items : (& items tlci_core.TlciSpmdCallables)])
  (:cold) : String
  (let
    [count : i64 (tlci_core.tlci-spmd-callables-len items)]
    [out : String ""]
    (for [index (iterator.range 0 count)]
      (let
        [item : tlci_core.TlciSpmdCallable
          (tlci_core.tlci-spmd-callables-ref items index)]
        (set!
          out
          (str_cat.str-cat
            out
            "  helper: name="
            item.name
            " signature="
            item.signature
            "\n"
            (tlci-inspect-spmd-specializations item.specializations)))))
    out))

(define (tlci-inspect-spmd-section
  [metadata : (& metadata tlci_core.TlciMetadata)])
  (:cold) : String
  (if (string.eq metadata.version (tlci_core.tlci-metadata-version-v2-current))
    (str_cat.str-cat
      "spmd-callables:\n"
      (tlci-inspect-spmd-callables metadata.spmd-callables))
    ""))

(define (tlci-inspect-source-binding [rodata : (__tl_dyn-array u8)])
  (:cold) : String
  (match (tlci_core.tlci-package-source-binding-read rodata)
    [(Bound digest)
      (str_cat.str-cat
        "source-set-binding-schema: "
        (string.int->string
          tlci_core.tlci-package-source-binding-schema-version)
        "\n"
        "source-set-digest: "
        (string.int->string digest)
        "\n")]
    [(MissingOrLegacy)
      "source-set-binding-schema: missing-or-legacy\nsource-set-digest: unavailable\n"]
    [(UnsupportedSchema schema)
      (str_cat.str-cat
        "source-set-binding-schema: unsupported ("
        (string.int->string schema)
        ")\n"
        "source-set-digest: unavailable\n")]
    [(Malformed message)
      (str_cat.str-cat
        "source-set-binding-schema: malformed\n"
        "source-set-digest: unavailable\n"
        "source-set-binding-error: "
        message
        "\n")]))

(define (tlci-inspect-surface-section
  [name : String]
  [rodata : (& rodata (__tl_dyn-array u8))]
  [kind : i64])
  (:cold) : String
  (match (tlci_core.tlci-aux-find rodata kind)
    [(Missing) (str_cat.str-cat name ": missing\n")]
    [(Err message)
      (str_cat.str-cat
        (owned_view.compiler-owned-shared-view name)
        ": malformed\n"
        name
        "-error: "
        message
        "\n")]
    [(Ok schema payload)
      (str_cat.str-cat
        name
        ": present schema-version="
        (string.int->string schema)
        " bytes="
        (string.int->string (array-length payload))
        "\n")]))

(define (tlci-inspect-surface
  [rodata : (__tl_dyn-array u8)]
  [producer-identity : String])
  (:cold) : String
  (str_cat.str-cat
    (tlci-inspect-surface-section
      "surface-package-identity"
      rodata
      tlci_core.tlci-aux-kind-package-identity)
    (tlci-inspect-surface-section
      "surface-frontend-ast"
      rodata
      tlci_core.tlci-aux-kind-frontend-ast)
    (tlci-inspect-surface-section
      "surface-frontend-facts"
      rodata
      tlci_core.tlci-aux-kind-frontend-facts)
    "surface-trust-producer-identity: "
    producer-identity
    "\n"
    "surface-trust-policy: exact-producer-and-source-binding-required\n"))

(define (tlci-inspect-render
  [bytes : (__tl_dyn-array u8)]
  [image : tlci_core.TlciImage])
  (:cold) : String
  (let
    [metadata : tlci_core.TlciMetadata
      (owned_view.compiler-owned-shared-view image.metadata)]
    [host-platform : i64 image.host-platform]
    [sections : String (tlci-inspect-section-lines (& bytes) (& image))]
    (str_cat.str-cat
      "tlci image\n"
      "format-version: "
      (string.int->string
        (tlci_core.tlci-read-u64
          bytes
          tlci_core.tlci-format-version-field-offset))
      "\n"
      "host-platform: "
      (tlci_core.tlci-host-platform-name host-platform)
      " ("
      (string.int->string host-platform)
      ")\n"
      "image-classification: "
      (tlci-inspect-classification-name image)
      "\n"
      "callback-abi-version: "
      (string.int->string image.callback-abi-version)
      "\n"
      "producer-compiler-identity: "
      (owned_view.compiler-owned-shared-view image.compiler-build-hash)
      "\n"
      (tlci-inspect-source-binding
        (owned_view.compiler-owned-shared-view image.rodata))
      (tlci-inspect-surface image.rodata image.compiler-build-hash)
      "content-hash: "
      (string.int->string
        (tlci_core.tlci-read-u64 bytes tlci_core.tlci-hash-field-offset))
      "\n"
      "file-size: "
      (string.int->string
        (tlci_core.tlci-read-u64 bytes tlci_core.tlci-file-size-field-offset))
      "\n"
      "metadata-version: "
      (owned_view.compiler-owned-shared-view metadata.version)
      "\n"
      "package-name: "
      (owned_view.compiler-owned-shared-view metadata.package-name)
      "\n"
      "package-version: "
      (owned_view.compiler-owned-shared-view metadata.package-version)
      "\n"
      (tlci-inspect-spmd-section metadata)
      "sections:\n"
      sections)))

(define (tlci-inspect-section-lines
  [bytes : (& bytes (__tl_dyn-array u8))]
  [image : (& image tlci_core.TlciImage)])
  (:cold) : String
  (let
    [out : String ""]
    (for [index (iterator.range 0 tlci-inspect-section-count)]
      (set!
        out
        (str_cat.str-cat
          out
          (tlci-inspect-section-line (tlci-inspect-section bytes image index)))))
    out))

;; --- machine output ----------------------------------------------------------
(define (tlci-inspect-json-source-binding
  [out : (&mut out events.EventRecord)]
  [rodata : (& rodata (__tl_dyn-array u8))])
  (:cold) : unit
  (events.field out "source_set_binding")
  (match (tlci_core.tlci-package-source-binding-read rodata)
    [(Bound digest)
      (events.append out "{\"state\":\"bound\",\"schema_version\":")
      (events.append
        out
        (string.int->string
          tlci_core.tlci-package-source-binding-schema-version))
      (events.string-field out "digest" (& (string.int->string digest)))]
    [(MissingOrLegacy)
      (events.append
        out
        "{\"state\":\"missing-or-legacy\",\"schema_version\":null,\"digest\":null")]
    [(UnsupportedSchema schema)
      (events.append out "{\"state\":\"unsupported\",\"schema_version\":")
      (events.append out (string.int->string schema))
      (events.append out ",\"digest\":null")]
    [(Malformed message)
      (events.append
        out
        "{\"state\":\"malformed\",\"schema_version\":null,\"digest\":null")
      (events.string-field out "error" (& message))])
  (events.append out "}"))

(define (tlci-inspect-json-surface-section
  [out : (&mut out events.EventRecord)]
  [name : (& name str)]
  [rodata : (& rodata (__tl_dyn-array u8))]
  [kind : i64])
  (:cold) : unit
  (events.append out "{\"name\":")
  (events.json-quote out name)
  (match (tlci_core.tlci-aux-find rodata kind)
    [(Missing) (events.append out ",\"state\":\"missing\"")]
    [(Err message)
      (events.append out ",\"state\":\"malformed\"")
      (events.string-field out "error" (& message))]
    [(Ok schema payload)
      (events.append out ",\"state\":\"present\"")
      (events.int-field out "schema_version" schema)
      (events.int-field out "bytes" (array-length payload))])
  (events.append out "}"))

(define (tlci-inspect-json-surface
  [out : (&mut out events.EventRecord)]
  [rodata : (& rodata (__tl_dyn-array u8))])
  (:cold) : unit
  (events.field out "surface_sections")
  (events.append out "[")
  (tlci-inspect-json-surface-section
    out
    "package-identity"
    rodata
    tlci_core.tlci-aux-kind-package-identity)
  (events.append out ",")
  (tlci-inspect-json-surface-section
    out
    "frontend-ast"
    rodata
    tlci_core.tlci-aux-kind-frontend-ast)
  (events.append out ",")
  (tlci-inspect-json-surface-section
    out
    "frontend-facts"
    rodata
    tlci_core.tlci-aux-kind-frontend-facts)
  (events.append out "]")
  (events.string-field
    out
    "surface_trust_policy"
    "exact-producer-and-source-binding-required"))

(define (tlci-inspect-json-specializations
  [out : (&mut out events.EventRecord)]
  [items : (& items tlci_core.TlciSpmdSpecializations)])
  (:cold) : unit
  (events.append out "[")
  (for [index
    (iterator.range 0 (tlci_core.tlci-spmd-specializations-len items))]
    (let
      [item : tlci_core.TlciSpmdSpecialization
        (tlci_core.tlci-spmd-specializations-ref items index)]
      (when (> index 0) (events.append out ","))
      (events.append out "{\"abi\":")
      (events.json-quote out (& item.abi))
      (events.string-field out "backend" (& item.backend))
      (events.int-field out "lanes" item.lanes)
      (events.string-field out "args" (& item.args))
      (events.string-field out "result" (& item.result))
      (events.int-field out "index_param" item.index-param)
      (events.string-field out "symbol" (& item.symbol))
      (events.append out "}")))
  (events.append out "]"))

;; The SPMD helper catalog of a current-version image, or null.
(define (tlci-inspect-json-spmd
  [out : (&mut out events.EventRecord)]
  [metadata : (& metadata tlci_core.TlciMetadata)])
  (:cold) : unit
  (events.field out "spmd_callables")
  (if (string.eq
    (& metadata.version)
    (tlci_core.tlci-metadata-version-v2-current))
    (let
      [items : (& metadata tlci_core.TlciSpmdCallables)
        (& metadata.spmd-callables)]
      (events.append out "[")
      (for [index (iterator.range 0 (tlci_core.tlci-spmd-callables-len items))]
        (let
          [item : tlci_core.TlciSpmdCallable
            (tlci_core.tlci-spmd-callables-ref items index)]
          (when (> index 0) (events.append out ","))
          (events.append out "{\"name\":")
          (events.json-quote out (& item.name))
          (events.string-field out "signature" (& item.signature))
          (events.field out "specializations")
          (tlci-inspect-json-specializations out (& item.specializations))
          (events.append out "}")))
      (events.append out "]"))
    (events.append out "null")))

(define (tlci-inspect-json-sections
  [out : (&mut out events.EventRecord)]
  [bytes : (& bytes (__tl_dyn-array u8))]
  [image : (& image tlci_core.TlciImage)])
  (:cold) : unit
  (events.field out "sections")
  (events.append out "[")
  (for [index (iterator.range 0 tlci-inspect-section-count)]
    (let
      [section : TlciInspectSection (tlci-inspect-section bytes image index)]
      (when (> index 0) (events.append out ","))
      (events.append out "{\"name\":")
      (events.json-quote out (& section.name))
      (events.int-field out "offset" section.offset)
      (events.int-field out "bytes" section.bytes)
      (when
        (>= section.records 0)
        (events.int-field out "records" section.records))
      (events.append out "}")))
  (events.append out "]"))

;: The `tlci-image` record: the facts of the readable report. Hashes and
;: digests are decimal strings, since they use all 64 bits.
(define (tlci-inspect-record
  [path : (& path str)]
  [bytes : (& bytes (__tl_dyn-array u8))]
  [image : (& image tlci_core.TlciImage)]
  [loader-macros : i64])
  (:cold) : events.EventRecord
  (let
    [out : events.EventRecord (events.begin-record "tlci-image")]
    (events.string-field (&mut out) "path" path)
    (events.int-field
      (&mut out)
      "format_version"
      (tlci_core.tlci-read-u64 bytes tlci_core.tlci-format-version-field-offset))
    (events.string-field
      (&mut out)
      "host_platform"
      (& (tlci_core.tlci-host-platform-name image.host-platform)))
    (events.int-field (&mut out) "host_platform_id" image.host-platform)
    (events.string-field
      (&mut out)
      "image_classification"
      (& (tlci-inspect-classification-name image)))
    (events.int-field
      (&mut out)
      "callback_abi_version"
      image.callback-abi-version)
    (events.string-field
      (&mut out)
      "producer_compiler_identity"
      (& image.compiler-build-hash))
    (tlci-inspect-json-source-binding (&mut out) (& image.rodata))
    (tlci-inspect-json-surface (&mut out) (& image.rodata))
    (events.string-field
      (&mut out)
      "content_hash"
      (&
        (string.int->string
          (tlci_core.tlci-read-u64 bytes tlci_core.tlci-hash-field-offset))))
    (events.int-field
      (&mut out)
      "file_size"
      (tlci_core.tlci-read-u64 bytes tlci_core.tlci-file-size-field-offset))
    (events.string-field
      (&mut out)
      "metadata_version"
      (& image.metadata.version))
    (events.string-field
      (&mut out)
      "package_name"
      (& image.metadata.package-name))
    (events.string-field
      (&mut out)
      "package_version"
      (& image.metadata.package-version))
    (tlci-inspect-json-spmd (&mut out) (& image.metadata))
    (tlci-inspect-json-sections (&mut out) bytes image)
    (events.field (&mut out) "embedded_loader_macro_count")
    (events.append
      (&mut out)
      (if (< loader-macros 0)
        "null"
        (string.int->string loader-macros)))
    out))

(define (tlci-inspect-error [path : String] [message : String])
  (:cold) : String
  (str_cat.str-cat "inspect: " path ": " message "\n"))

;; `path` as reported: the embedded image by name, a file relative to the
;; working directory (through `..` steps when outside it).
(define (tlci-inspect-portable-path [path : (& path str)])
  (:cold) : String
  (if (string.eq path "embedded:stdlib.tlci")
    (string.copy path)
    (cli_option.cli-portable-path path (& (fs.current-dir)) (& (svec.new)))))

;; Render one image; `loader-macros` is the embedded image's loader macro
;; count, or -1 for an image file.
(define (tlci-inspect-render-bytes
  [path : String]
  [bytes : (__tl_dyn-array u8)]
  [loader-macros : i64])
  (:cold) : i64
  (when
    (and (>= loader-macros 0) (not (events.machine?)))
    (io.print-format
      "{}"
      (str_cat.str-cat
        "embedded-loader-macro-count: "
        (string.int->string loader-macros)
        "\n")))
  (match (tlci_core.tlci-parse-image (& bytes))
    [(Err message)
      (events.report-error (& (tlci-inspect-error path message)))
      1]
    [(Ok image)
      (if (events.machine?)
        (when
          (events.enabled?)
          (events.finish-record!
            (tlci-inspect-record
              (& (tlci-inspect-portable-path (& path)))
              (& bytes)
              (& image)
              loader-macros)))
        (io.print-format "{}" (tlci-inspect-render bytes image)))
      0]))

(cfg
  (not embedded-stdlib-tlci)
  (define (tlci-inspect-embedded-stdlib)
    (:cold) : i64
    (events.report-error
      (&
        (tlci-inspect-error
          "embedded:stdlib.tlci"
          "embedded stdlib tlci is unavailable in this compiler build")))
    1))

(cfg
  embedded-stdlib-tlci
  (define (tlci-inspect-embedded-stdlib)
    (:cold) : i64
    (match (compiler_embedded_stdlib_tlci.compiler-embedded-stdlib-tlci-validate)
      [(Err message)
        (events.report-error
          (& (tlci-inspect-error "embedded:stdlib.tlci" message)))
        1]
      [(Ok count)
        (tlci-inspect-render-bytes
          "embedded:stdlib.tlci"
          (compiler_embedded_stdlib_tlci.compiler-embedded-stdlib-tlci-copy)
          count)])))

;; Module interfaces and sysroot directories have a readable report only.
(define (tlci-inspect-human-only)
  (:cold) : i64
  (events.report-error
    "inspect: --message-format json supports .tlci images; .tli and sysroot inspection are human-only\n")
  1)

(define (tlci-inspect-run-from [idx : i64] [count : i64])
  (:cold) : i64
  (cond
    [(and (< idx count) (string.eq (cli_option.cli-argv idx) "sysroot"))
      (if (events.machine?)
        (tlci-inspect-human-only)
        (tli_cli.tli-inspect-sysroot (+ idx 1) count))]
    [(and
        (< idx count)
        (tli_cli.tli-inspect-sysroot-flag? (& (cli_option.cli-argv idx))))
      (if (events.machine?)
        (tlci-inspect-human-only)
        (tli_cli.tli-inspect-sysroot idx count))]
    [(!= count (+ idx 1))
      (events.report-error "inspect: expected one .tlci path\n")
      1]
    [else
      (let
        [path : String (cli_option.cli-argv idx)]
        (if (string.eq path "embedded:stdlib.tlci")
          (tlci-inspect-embedded-stdlib)
          (match (io.try-read-file (& path))
            [(ErrIoBytes error)
              (events.report-error
                (& (tlci-inspect-error path (io.error-message error))))
              1]
            [(OkIoBytes contents)
              (let
                [bytes : (__tl_dyn-array u8) (byte_buf.to-array contents)]
                (cond
                  [(not
                      (and
                        (>= (array-length bytes) 4)
                        (= (byte_le.read-u32 (& bytes) 0) tli.tli-magic)))
                    (tlci-inspect-render-bytes path bytes -1)]
                  [(events.machine?) (tlci-inspect-human-only)]
                  [else (tli_cli.tli-inspect-render-bytes (& path) (& bytes))]))])))]))