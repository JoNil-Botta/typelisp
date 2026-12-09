;; Standalone GNU-compatible static ELF linker driver for linker benchmarks.
;; Wraps src/linker_elf_static* with zero overhead in normal mode and optional
;; per-phase monotonic timing via --phase-profile. `--link-explain <file>` and
;; `--link-trace <file>` write the link's decision ledger as text and as a
;; `link-trace-v1` NDJSON trace.
(import linker_elf_object_reader as elf)
(import linker_elf_static as linker)
(import linker_elf_partial as partial)
(import native_link_manifest_types as native)
(import linker_elf_static_build_id as build_id)
(import linker_elf_static_image as image)
(import linker_elf_static_input as input)
(import linker_elf_static_layout as layout)
(import linker_elf_static_tables as tables)
(import linker_elf_static_verify as verify)
(import linker_explain as explain)
(import linker_explain_render as explain_render)
(import linker_explain_trace as explain_trace)
(import linker_static_graph as graph)
(import linker_gc_core as gc)
(import native_link_manifest_builder as builder)
(import native_link_manifest_core as manifest)
(import stdlib.arena)
(import stdlib.byte_buf)
(import stdlib.byte_buf_core as buf)
(import stdlib.fs)
(import stdlib.hashmap)
(import (hashmap.hashmap String i64) as names)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.profile)
(import stdlib.str_cat_runtime as cat)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String core) as strings)

(defstruct LinkConfig
  (out-path String)
  (has-out bool)
  (phase-profile bool)
  (strip-debug bool)
  ;; `-r`: write an ET_REL partial link of the ordered objects instead.
  (relocatable bool)
  ;; Where to write the explanation and the trace, or "".
  (explain-path String)
  (trace-path String)
  (inputs strings.Vec))

(defenum ResultConfig
  (OkConfig LinkConfig)
  (ErrConfig String))

(defenum ParseStatus
  (ParseOk)
  (ParseErr String))

(define (whitespace-byte? [b : i64]) : bool
  (or (= b 32) (= b 9) (= b 10) (= b 13) (= b 11) (= b 12)))

(define (has-prefix? [text : (& str)] [prefix : (& str)]) : bool
  (let
    [n : i64 (string.string-length text)]
    [m : i64 (string.string-length prefix)]
    (when (< n m) (return false))
    (for [i (iterator.range 0 m)]
      (unless
        (=
          (cast (string.char-at text i) : i64)
          (cast (string.char-at prefix i) : i64))
        (return false)))
    true))

(define (has-suffix? [text : (& str)] [suffix : (& str)]) : bool
  (let
    [n : i64 (string.string-length text)]
    [m : i64 (string.string-length suffix)]
    (when (< n m) (return false))
    (let
      [start : i64 (- n m)]
      (for [i (iterator.range 0 m)]
        (unless
          (=
            (cast (string.char-at text (+ start i)) : i64)
            (cast (string.char-at suffix i) : i64))
          (return false)))
      true)))

(define (slice-from [text : (& str)] [start : i64]) : String
  (let
    [n : i64 (string.string-length text)]
    (string.copy (string.substring-view text start (- n start)))))

(define (parse-rsp-bytes!
  [raw : (& bytes)]
  [out : (&mut strings.Vec)]
  [depth : i64]) : ParseStatus
  (let
    [n : i64 (byte_buf.bytes-length raw)]
    [i : i64 0]
    (while (< i n)
      (while (and
        (< i n)
        (whitespace-byte? (cast (byte_buf.bytes-ref raw i) : i64)))
        (+= i 1))
      (when (>= i n) (break))
      (let
        [tok : buf.ByteBufBuilder (buf.byte-buf-builder-new)]
        [in-single : bool false]
        [in-double : bool false]
        (while (< i n)
          (let
            [b : i64 (cast (byte_buf.bytes-ref raw i) : i64)]
            (cond
              [in-single
                (if (= b 39)
                  (set! in-single false)
                  (buf.byte-buf-builder-push (&mut tok) (cast b : u8)))
                (+= i 1)]
              [in-double
                (cond
                  [(= b 34)
                    (set! in-double false)
                    (+= i 1)]
                  [(= b 92)
                    (+= i 1)
                    (when
                      (>= i n)
                      (return (ParseErr "unterminated escape in response file")))
                    (buf.byte-buf-builder-push
                      (&mut tok)
                      (byte_buf.bytes-ref raw i))
                    (+= i 1)]
                  [else
                    (buf.byte-buf-builder-push (&mut tok) (cast b : u8))
                    (+= i 1)])]
              [(whitespace-byte? b) (break)]
              [(= b 39)
                (set! in-single true)
                (+= i 1)]
              [(= b 34)
                (set! in-double true)
                (+= i 1)]
              [(= b 92)
                (+= i 1)
                (when
                  (>= i n)
                  (return (ParseErr "unterminated escape in response file")))
                (buf.byte-buf-builder-push
                  (&mut tok)
                  (byte_buf.bytes-ref raw i))
                (+= i 1)]
              [else
                (buf.byte-buf-builder-push (&mut tok) (cast b : u8))
                (+= i 1)])))
        (when
          (or in-single in-double)
          (return (ParseErr "unterminated quote in response file")))
        (let
          [item : String (buf.byte-buf-builder-finish-string (& tok))]
          (match (expand-token! item out depth)
            [(ParseOk) unit]
            [(ParseErr reason) (return (ParseErr reason))]))))
    (ParseOk)))

(define (expand-token!
  [token : String]
  [out : (&mut strings.Vec)]
  [depth : i64]) : ParseStatus
  (if (and
    (> (string.string-length (& token)) 1)
    (= (cast (string.char-at (& token) 0) : i64) 64))
    (begin
      (when
        (>= depth 16)
        (return (ParseErr "response file nesting exceeds limit")))
      (let
        [path : String (slice-from (& token) 1)]
        (match (io.try-read-file (& path))
          [(ErrIoBytes e) (ParseErr (io.error-message e))]
          [(OkIoBytes contents)
            (parse-rsp-bytes! (byte_buf.as-bytes (& contents)) out (+ depth 1))])))
    (begin
      (strings.push-ref! out token)
      (ParseOk))))

(define (check-entry [sym : (& str)]) : ParseStatus
  (if (string.eq sym "_tl_start")
    (ParseOk)
    (ParseErr
      (cat.str-cat
        "unsupported entry symbol (only _tl_start is supported): "
        (string.copy sym)))))

(define (check-z-option [opt : (& str)]) : ParseStatus
  (if (or (string.eq opt "start-stop-gc") (string.eq opt "noexecstack"))
    (ParseOk)
    (ParseErr (cat.str-cat "unsupported -z option: " (string.copy opt)))))

(define (set-output! [cfg : (&mut LinkConfig)] [path : String]) : ParseStatus
  (when cfg.has-out (return (ParseErr "duplicate -o output path")))
  (when
    (= (string.string-length (& path)) 0)
    (return (ParseErr "empty -o output path")))
  (set! cfg.out-path path)
  (set! cfg.has-out true)
  (ParseOk))

(define (parse-args) : ResultConfig
  (let
    [argc : i64 (io.arg-count)]
    [expanded : strings.Vec (strings.new)]
    [cfg : LinkConfig
      (LinkConfig "" false false false false "" "" (strings.new))]
    [i : i64 1]
    (while (< i argc)
      (match (expand-token! (io.arg i) (&mut expanded) 0)
        [(ParseOk) unit]
        [(ParseErr reason) (return (ErrConfig reason))])
      (+= i 1))
    (set! i 0)
    (while (< i expanded.len)
      (let
        [tok : String (string.copy (& (array-ref expanded.slots i)))]
        (cond
          [(or
              (string.eq (& tok) "-static")
              (string.eq (& tok) "--gc-sections")
              (string.eq (& tok) "--build-id=sha256"))
            (+= i 1)]
          [(or (string.eq (& tok) "-S") (string.eq (& tok) "--strip-debug"))
            (set! cfg.strip-debug true)
            (+= i 1)]
          [(or (string.eq (& tok) "-r") (string.eq (& tok) "--relocatable"))
            (set! cfg.relocatable true)
            (+= i 1)]
          [(string.eq (& tok) "--phase-profile")
            (set! cfg.phase-profile true)
            (+= i 1)]
          [(or
            (string.eq (& tok) "--link-explain")
            (string.eq (& tok) "--link-trace"))
            (+= i 1)
            (when
              (>= i expanded.len)
              (return (ErrConfig (cat.str-cat "missing value for " tok))))
            (if (string.eq (& tok) "--link-explain")
              (set!
                cfg.explain-path
                (string.copy (& (array-ref expanded.slots i))))
              (set!
                cfg.trace-path
                (string.copy (& (array-ref expanded.slots i)))))
            (+= i 1)]
          [(has-prefix? (& tok) "--link-explain=")
            (set! cfg.explain-path (slice-from (& tok) 15))
            (+= i 1)]
          [(has-prefix? (& tok) "--link-trace=")
            (set! cfg.trace-path (slice-from (& tok) 13))
            (+= i 1)]
          [(or (string.eq (& tok) "-e") (string.eq (& tok) "--entry"))
            (+= i 1)
            (when
              (>= i expanded.len)
              (return (ErrConfig "missing value for -e/--entry")))
            (match (check-entry (& (array-ref expanded.slots i)))
              [(ParseOk) unit]
              [(ParseErr reason) (return (ErrConfig reason))])
            (+= i 1)]
          [(has-prefix? (& tok) "-e=")
            (let
              [val : String (slice-from (& tok) 3)]
              (match (check-entry (& val))
                [(ParseOk) unit]
                [(ParseErr reason) (return (ErrConfig reason))]))
            (+= i 1)]
          [(has-prefix? (& tok) "--entry=")
            (let
              [val : String (slice-from (& tok) 8)]
              (match (check-entry (& val))
                [(ParseOk) unit]
                [(ParseErr reason) (return (ErrConfig reason))]))
            (+= i 1)]
          [(string.eq (& tok) "-z")
            (+= i 1)
            (when
              (>= i expanded.len)
              (return (ErrConfig "missing value for -z")))
            (match (check-z-option (& (array-ref expanded.slots i)))
              [(ParseOk) unit]
              [(ParseErr reason) (return (ErrConfig reason))])
            (+= i 1)]
          [(and (has-prefix? (& tok) "-z") (> (string.string-length (& tok)) 2))
            (let
              [val : String (slice-from (& tok) 2)]
              (match (check-z-option (& val))
                [(ParseOk) unit]
                [(ParseErr reason) (return (ErrConfig reason))]))
            (+= i 1)]
          [(or (string.eq (& tok) "-o") (string.eq (& tok) "--output"))
            (+= i 1)
            (when
              (>= i expanded.len)
              (return (ErrConfig "missing value for -o/--output")))
            (match (set-output!
              (&mut cfg)
              (string.copy (& (array-ref expanded.slots i))))
              [(ParseOk) unit]
              [(ParseErr reason) (return (ErrConfig reason))])
            (+= i 1)]
          [(has-prefix? (& tok) "--output=")
            (match (set-output! (&mut cfg) (slice-from (& tok) 9))
              [(ParseOk) unit]
              [(ParseErr reason) (return (ErrConfig reason))])
            (+= i 1)]
          [(and (has-prefix? (& tok) "-o") (> (string.string-length (& tok)) 2))
            (match (set-output! (&mut cfg) (slice-from (& tok) 2))
              [(ParseOk) unit]
              [(ParseErr reason) (return (ErrConfig reason))])
            (+= i 1)]
          [(has-prefix? (& tok) "-")
            (return (ErrConfig (cat.str-cat "unknown linker flag: " tok)))]
          [else
            (strings.push-ref! (&mut cfg.inputs) tok)
            (+= i 1)])))
    (unless cfg.has-out (return (ErrConfig "missing required -o <output>")))
    (when (= cfg.inputs.len 0) (return (ErrConfig "no input files")))
    (when
      (and cfg.relocatable (or cfg.strip-debug cfg.phase-profile))
      (return (ErrConfig "-r takes no -S or --phase-profile")))
    (when
      (and (explaining? (& cfg)) (or cfg.relocatable cfg.phase-profile))
      (return
        (ErrConfig
          "--link-explain and --link-trace take no -r or --phase-profile")))
    (OkConfig cfg)))

(define (explaining? [cfg : (& LinkConfig)]) : bool
  (or
    (not (string.eq (& cfg.explain-path) ""))
    (not (string.eq (& cfg.trace-path) ""))))

(define (bytes-is-archive? [raw : (& bytes)]) : bool
  (and
    (>= (byte_buf.bytes-length raw) 8)
    (= (cast (byte_buf.bytes-ref raw 0) : i64) 33)
    (= (cast (byte_buf.bytes-ref raw 1) : i64) 60)
    (= (cast (byte_buf.bytes-ref raw 2) : i64) 97)
    (= (cast (byte_buf.bytes-ref raw 3) : i64) 114)
    (= (cast (byte_buf.bytes-ref raw 4) : i64) 99)
    (= (cast (byte_buf.bytes-ref raw 5) : i64) 104)
    (= (cast (byte_buf.bytes-ref raw 6) : i64) 62)
    (= (cast (byte_buf.bytes-ref raw 7) : i64) 10)))

(define (bytes-is-elf? [raw : (& bytes)]) : bool
  (and
    (>= (byte_buf.bytes-length raw) 4)
    (= (cast (byte_buf.bytes-ref raw 0) : i64) 127)
    (= (cast (byte_buf.bytes-ref raw 1) : i64) 69)
    (= (cast (byte_buf.bytes-ref raw 2) : i64) 76)
    (= (cast (byte_buf.bytes-ref raw 3) : i64) 70)))

(define (benchmark-input-origin [index : i64] [archive? : bool]) : native.NativeLinkProvenance
  (native.ArtifactOrigin
    "linker-bench"
    (if archive?
      "archive-input"
      "object-input")
    (cast index : u64)))

(define (benchmark-input-origins) : linker.LinkInputOrigins
  (linker.LinkInputOrigins
    (benchmark-input-origin 0 false)
    (benchmark-input-origin 1 true)))

(define (record-input!
  [events : (&mut builder.NativeEventBuilder)]
  [index : i64]
  [archive? : bool]) : unit
  ;; Preserve the closed link's logical identities for the first object
  ;; and optional archive. Additional inputs use their invocation ordinal.
  (if archive?
    (linker.append-closed-input!
      events
      (benchmark-input-origin index true)
      (if (= index 1)
        "archive.a"
        (cat.str-cat "archive-" (string.int->string index)))
      (native.StaticArchiveFile))
    (linker.append-closed-input!
      events
      (benchmark-input-origin index false)
      (if (= index 0)
        "program.o"
        (cat.str-cat "object-" (string.int->string index)))
      (native.ObjectFile))))

(defstruct BenchmarkImageInput
  (entry String)
  (id linker.BuildIdInput))

(defenum BenchmarkImageInputResult
  (Ok BenchmarkImageInput)
  (Err String))

(define (prepare-image-input
  [events : builder.NativeEventBuilder]
  [dwarf? : bool]) : BenchmarkImageInputResult
  (let
    [limits (manifest.default-limits)]
    [profile (linker.closed-profile dwarf?)]
    [entry
      (match (& profile.entry)
        [(native.CompilerEntry name) (string.copy (& name))]
        [_ (return (Err "static ELF benchmark requires a compiler entry"))])]
    [plan (try (linker.finish-closed-plan events (& profile) (& limits)))]
    ;; These rows use fixed controls and unique logical input identities
    ;; assigned from the reader's input order. The builder bounds the record.
    [semantic (native.NativeLinkSemanticInput plan profile)]
    [manifest-frame
      (try (linker.encode-build-id-manifest (& semantic.manifest) (& limits)))]
    [profile-frame (byte_buf.new)]
    [validation (manifest.new-validation (& limits))]
    (manifest.profile-identity!
      (&mut validation)
      (& semantic.manifest)
      (& semantic.profile)
      (& limits)
      (&mut profile-frame))
    (unless
      validation.ok
      (return
        (Err (string.copy (& (array-ref validation.diagnostics 0).detail)))))
    (Ok
      (BenchmarkImageInput
        entry
        (linker.build-id-input (& semantic) manifest-frame profile-frame)))))

(define (link-normal [cfg : (& c LinkConfig)]) : graph.Status
  ;; Fast path for the canonical single-object (+ optional archive) row.
  (when
    (and
      (= cfg.inputs.len 1)
      (has-suffix? (& (array-ref cfg.inputs.slots 0)) ".o"))
    (return
      (match (linker.link
        (& (array-ref cfg.inputs.slots 0))
        ""
        (& cfg.out-path)
        (benchmark-input-origins)
        cfg.strip-debug)
        [(Linked) (Ok)]
        [(Failed failure) (Err failure.message)])))
  (when
    (and
      (= cfg.inputs.len 2)
      (has-suffix? (& (array-ref cfg.inputs.slots 0)) ".o")
      (has-suffix? (& (array-ref cfg.inputs.slots 1)) ".a"))
    (return
      (match (linker.link
        (& (array-ref cfg.inputs.slots 0))
        (& (array-ref cfg.inputs.slots 1))
        (& cfg.out-path)
        (benchmark-input-origins)
        cfg.strip-debug)
        [(Linked) (Ok)]
        [(Failed failure) (Err failure.message)])))
  (let
    [g : graph.Graph (graph.new)]
    [out : byte_buf.ByteBuf (byte_buf.from-array (__tl_make-array u8 0))]
    (try (link-graph! (&mut g) cfg (&mut out)))
    (linker.publish (& cfg.out-path) (byte_buf.as-bytes (& out)))))

;; Read, resolve and render the inputs into `out`; the caller publishes it.
(define (link-graph!
  [g : (&mut graph.Graph)]
  [cfg : (& c LinkConfig)]
  [out : (&mut byte_buf.ByteBuf)]) : graph.Status
  (let
    [groups : names.Map (names.with-capacity 64)]
    [events (builder.event-builder (+ cfg.inputs.len 16))]
    (for [i (iterator.range 0 cfg.inputs.len)]
      (let
        [path : (& c str) (& (array-ref cfg.inputs.slots i))]
        (when
          (> (fs.file-size-status path) input.max-input)
          (return
            (Err (graph.capacity! g "static ELF input exceeds reader capacity"))))
        (with
          ([scratch (arena.make) arena.destroy-safe!])
          (match (in-arena scratch (io.try-read-file path))
            [(ErrIoBytes _) (return (Err (input.read-failure path)))]
            [(OkIoBytes contents)
              (cond
                [(bytes-is-archive? (byte_buf.as-bytes (& contents)))
                  (record-input! (&mut events) i true)
                  (let
                    ;; `text` aliases `contents`; both die with `scratch`.
                    [text
                      (in-arena
                        scratch
                        (unsafe
                          (input.file-text (& contents))))]
                    (try
                      (input.extract!
                        g
                        (&mut groups)
                        path
                        (& text)
                        cfg.strip-debug)))]
                [(bytes-is-elf? (byte_buf.as-bytes (& contents)))
                  (record-input! (&mut events) i false)
                  (let
                    [_ (in-arena scratch (input.whole-file! (&mut contents)))]
                    (try
                      (input.add-object!
                        g
                        (&mut groups)
                        (& contents.slots)
                        cfg.strip-debug)))]
                [else
                  (return
                    (Err
                      (cat.str-cat
                        "unsupported input file (not ELF object or GNU archive): "
                        (string.copy path))))])]))))
    (let
      [settings
        (try
          (prepare-image-input
            events
            (and (not cfg.strip-debug) (input.has-dwarf-cu? g))))]
      (set!
        (deref out)
        (byte_buf.from-array
          (try
            (image.render!
              g
              (& settings.entry)
              settings.id.policy
              (byte_buf.as-bytes (& settings.id.manifest))
              (byte_buf.as-bytes (& settings.id.profile))))))
      (Ok))))

;; Write `text` to a sibling and move it over `path`, so `path` only ever
;; holds a whole file.
(define (write-whole [path : (& str)] [text : (& str)]) : graph.Status
  (let
    [staged : String (cat.str-cat (string.copy path) ".partial")]
    (match (io.try-write-file (& staged) (byte_buf.str-as-bytes text))
      [(ErrIoUnit error) (return (Err (io.error-message error)))]
      [(OkIoUnit) unit])
    (match (fs.try-atomic-replace (& staged) path)
      [(ErrIoUnit error) (Err (io.error-message error))]
      [(OkIoUnit) (Ok)])))

;; `--link-explain`/`--link-trace`: link through the graph with the ledger
;; on and write what was asked for, on success or failure. The output is
;; published only when the trace is complete; a trace limit fails the link.
(define (link-explained [cfg : (& c LinkConfig)]) : graph.Status
  (let
    [g : graph.Graph (graph.new)]
    [out : byte_buf.ByteBuf (byte_buf.from-array (__tl_make-array u8 0))]
    [_ (explain.set-enabled! (&mut g.explain) true)]
    [status : graph.Status (link-graph! (&mut g) cfg (&mut out))]
    [tracing? : bool (not (string.eq (& cfg.trace-path) ""))]
    [trace : explain_trace.Trace
      (explain_trace.encode
        (& g)
        "elf-x86_64"
        (match status
          [(Ok) true]
          [(Err _) false])
        (explain_trace.default-limits))]
    (when
      (and
        tracing?
        (> trace.omitted 0)
        (match status
          [(Ok) true]
          [(Err _) false]))
      (set!
        status
        (Err
          (graph.capacity!
            (&mut g)
            (cat.str-cat
              "link trace limit: "
              (string.int->string trace.omitted)
              " records omitted"))))
      (set!
        trace
        (explain_trace.encode
          (& g)
          "elf-x86_64"
          false
          (explain_trace.default-limits))))
    (when
      (match status
        [(Ok) true]
        [(Err _) false])
      (match (linker.publish (& cfg.out-path) (byte_buf.as-bytes (& out)))
        [(Ok) unit]
        [(Err why)
          (set! g.failure (graph.FailureKind.OutputWrite))
          (set! status (Err why))
          (set!
            trace
            (explain_trace.encode
              (& g)
              "elf-x86_64"
              false
              (explain_trace.default-limits)))]))
    (unless
      (string.eq (& cfg.explain-path) "")
      (try
        (write-whole
          (& cfg.explain-path)
          (& (explain_render.render (& g) explain_render.default-max-rows)))))
    (when tracing? (try (write-whole (& cfg.trace-path) (& trace.text))))
    status))

(define (ticks->ms-text [ticks : i64] [tps : i64]) : String
  (let
    [clamped : i64
      (if (< ticks 0)
        0
        ticks)]
    [secs : i64 (/ clamped tps)]
    [rem : i64 (% clamped tps)]
    [us : i64 (+ (* secs 1000000) (/ (* rem 1000000) tps))]
    [whole : i64 (/ us 1000)]
    [frac : i64 (% us 1000)]
    [pad : String (cond [(< frac 10) ".00"] [(< frac 100) ".0"] [else "."])]
    (cat.str-cat
      (cat.str-cat (string.int->string whole) pad)
      (string.int->string frac))))

(define (emit-phase [name : String] [ticks : i64] [tps : i64]) : unit
  (io.eprint "{}\t{}\n" name (ticks->ms-text ticks tps)))

(define (link-profiled [cfg : (& c LinkConfig)]) : graph.Status
  (let
    [tps : i64 (profile.ticks-per-second)]
    [t-total-start : i64 (profile.now-ticks)]
    [ns-io-read-objs : i64 0]
    [ns-elf-parse-objs : i64 0]
    [ns-graph-consume-objs : i64 0]
    [ns-io-read-archives : i64 0]
    [ns-extract-archives : i64 0]
    [g : graph.Graph (graph.new)]
    [groups : names.Map (names.with-capacity 64)]
    [events (builder.event-builder (+ cfg.inputs.len 16))]
    (for [i (iterator.range 0 cfg.inputs.len)]
      (let
        [path : (& c str) (& (array-ref cfg.inputs.slots i))]
        (when
          (> (fs.file-size-status path) input.max-input)
          (return
            (Err
              (graph.capacity!
                (&mut g)
                "static ELF input exceeds reader capacity"))))
        (let
          [t0 : i64 (profile.now-ticks)]
          (with
            ([scratch (arena.make) arena.destroy-safe!])
            (match (in-arena scratch (io.try-read-file path))
              [(ErrIoBytes _) (return (Err (input.read-failure path)))]
              [(OkIoBytes contents)
                (let
                  [t1 : i64 (profile.now-ticks)]
                  (cond
                    [(bytes-is-archive? (byte_buf.as-bytes (& contents)))
                      (+= ns-io-read-archives (- t1 t0))
                      (record-input! (&mut events) i true)
                      (let
                        [t2 : i64 (profile.now-ticks)]
                        (let
                          [text
                            ;; `text` aliases `contents`; both die with `scratch`.
                            (in-arena
                              scratch
                              (unsafe
                                (input.file-text (& contents))))]
                          (try
                            (input.extract!
                              (&mut g)
                              (&mut groups)
                              path
                              (& text)
                              cfg.strip-debug)))
                        (+= ns-extract-archives (- (profile.now-ticks) t2)))]
                    [(bytes-is-elf? (byte_buf.as-bytes (& contents)))
                      (+= ns-io-read-objs (- t1 t0))
                      (record-input! (&mut events) i false)
                      (let
                        [_
                          (in-arena scratch (input.whole-file! (&mut contents)))]
                        [t2 : i64 (profile.now-ticks)]
                        [parsed
                          (in-arena
                            scratch
                            (elf.read-object
                              (& contents.slots)
                              (& (input.compiler-request g.sections.len))))]
                        [t3 : i64 (profile.now-ticks)]
                        (+= ns-elf-parse-objs (- t3 t2))
                        (match parsed
                          [(ReadFailed error)
                            (return
                              (input.read-error (&mut g) (& error) path -1 0))]
                          [(ReadObject obj)
                            (let
                              [t4 : i64 (profile.now-ticks)]
                              (try
                                (input.consume!
                                  (&mut g)
                                  (&mut groups)
                                  (& obj)
                                  cfg.strip-debug))
                              (+=
                                ns-graph-consume-objs
                                (- (profile.now-ticks) t4)))]))]
                    [else
                      (return
                        (Err
                          (cat.str-cat
                            "unsupported input file (not ELF object or GNU archive): "
                            (string.copy path))))]))])))))
    (let
      [t-prepare-start : i64 (profile.now-ticks)]
      [settings
        (try
          (prepare-image-input
            events
            (and (not cfg.strip-debug) (input.has-dwarf-cu? (& g)))))]
      [manifest-bytes (byte_buf.as-bytes (& settings.id.manifest))]
      [profile-bytes (byte_buf.as-bytes (& settings.id.profile))]
      [t-render-start : i64 (profile.now-ticks)]
      [entry : i64 (graph.global (& g) (& settings.entry))]
      (when (< entry 0) (return (Err "missing ELF entry _tl_start")))
      (let
        [section : i64 (array-ref g.symbols.slots entry).section]
        (unless (>= section 0) (return (Err "invalid ELF entry symbol")))
        (graph.root! (&mut g) section (gc.Entry))
        (try (graph.mark! (&mut g))))
      (let
        [t-after-gc : i64 (profile.now-ticks)]
        [ns-gc-select : i64 (- t-after-gc t-render-start)]
        [p : layout.Plan (try (image.plan-selected! (&mut g) entry))]
        [t-after-plan : i64 (profile.now-ticks)]
        [ns-layout-plan : i64 (- t-after-plan t-after-gc)]
        [metadata : tables.Tables (try (tables.build (&mut g) (& p)))]
        [t-after-tables : i64 (profile.now-ticks)]
        [ns-tables-build : i64 (- t-after-tables t-after-plan)]
        [out : (__tl_dyn-array u8) (try (image.emit (& g) (& p) (& metadata)))]
        [t-after-emit : i64 (profile.now-ticks)]
        [ns-emit-and-patch : i64 (- t-after-emit t-after-tables)]
        (try (verify.structure (& out) (& p)))
        (let
          [t-after-verify : i64 (profile.now-ticks)]
          [ns-verify-structure : i64 (- t-after-verify t-after-emit)]
          (try
            (build_id.seal-semantic!
              (&mut out)
              settings.id.policy
              manifest-bytes
              profile-bytes))
          (let
            [t-after-bid-write : i64 (profile.now-ticks)]
            [ns-build-id-write : i64 (- t-after-bid-write t-after-verify)]
            [ns-render-total : i64 (- t-after-bid-write t-render-start)]
            [out-buf : byte_buf.ByteBuf (byte_buf.from-array out)]
            (try
              (linker.publish (& cfg.out-path) (byte_buf.as-bytes (& out-buf))))
            (let
              [t-after-publish : i64 (profile.now-ticks)]
              [ns-publish-write : i64 (- t-after-publish t-after-bid-write)]
              [ns-total : i64 (- t-after-publish t-total-start)]
              (io.eprint "phase\tms\n")
              (emit-phase "io_read_objs" ns-io-read-objs tps)
              (emit-phase "elf_parse_objs" ns-elf-parse-objs tps)
              (emit-phase "graph_consume_objs" ns-graph-consume-objs tps)
              (emit-phase "io_read_archives" ns-io-read-archives tps)
              (emit-phase "extract_archives" ns-extract-archives tps)
              (emit-phase
                "build_id_prepare"
                (- t-render-start t-prepare-start)
                tps)
              (emit-phase "gc_select" ns-gc-select tps)
              (emit-phase "layout_plan" ns-layout-plan tps)
              (emit-phase "tables_build" ns-tables-build tps)
              (emit-phase "emit_and_patch" ns-emit-and-patch tps)
              (emit-phase "verify_structure" ns-verify-structure tps)
              (emit-phase "build_id_write" ns-build-id-write tps)
              (emit-phase "render_total" ns-render-total tps)
              (emit-phase "publish_write" ns-publish-write tps)
              (emit-phase "total" ns-total tps)
              (Ok))))))))

(define (main) : i64
  (match (parse-args)
    [(ErrConfig reason)
      (io.eprint "linker-bench-driver: {}\n" reason)
      2]
    [(OkConfig cfg)
      (let
        [status : graph.Status
          (cond
            [cfg.relocatable
              (partial.link-relocatable (& cfg.inputs) (& cfg.out-path))]
            [cfg.phase-profile (link-profiled (& cfg))]
            [(explaining? (& cfg)) (link-explained (& cfg))]
            [else (link-normal (& cfg))])]
        (match status
          [(Ok) 0]
          [(Err reason)
            (io.eprint "linker-bench-driver: {}\n" reason)
            1]))]))