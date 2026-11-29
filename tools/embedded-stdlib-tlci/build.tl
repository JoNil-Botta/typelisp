;; Build the host-native stdlib comptime image catalog from the exact embedded
;; source manifest. Macro bodies the native producer cannot lower stay on the
;; interpreted path.
(import compiler_parse_core)
(import compiler_tlci_native_producer)
(import compiler_embedded_stdlib_tlci_frames_encoder as frames_encoder)
(import tlci_core)
(import compiler_ast_types as ast)
(import compiler_intern as ci)
(import prelude_surface_producer)
(import stdlib.byte_buf)
(import stdlib.clone)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.vector)
(import (vector.vector String) as svec)

;; Serial fixture/tool boundary: freeze the parsed source owners before the
;; pure producer call. Production package builds pass their driver owners.
(define (embedded-stdlib-tlci-source-context) : compiler_tlci_native_producer.TlciNativeSourceContext
  (compiler_tlci_native_producer.tlci-native-source-context-new
    (ast.ast-node-pool-context-capture-active)
    (ci.intern-compat-state-capture-active)))

(define embedded-stdlib-tlci-build-error : String
  "")
(define embedded-stdlib-tlci-source-hash : i64
  7)

(define (embedded-stdlib-tlci-build-host) : String
  (cfg windows "windows" "linux"))

(define (embedded-stdlib-tlci-build-error-shared-view) : String
  (unsafe
    (ptr-read (ptr-addr-of embedded-stdlib-tlci-build-error))))

(define (embedded-stdlib-tlci-hash-text! [text : (& text str)]) : unit
  (let
    [index : i64 0]
    [length : i64 (string.string-length text)]
    (while (< index length)
      (set!
        embedded-stdlib-tlci-source-hash
        (%
          (+
            (* embedded-stdlib-tlci-source-hash 131)
            (cast (string.string-ref text index) : i64))
          2147483647))
      (set! index (+ index 1)))))

(define (embedded-stdlib-tlci-line-end [text : (& text str)] [start : i64]) : i64
  (let
    [index : i64 start]
    [length : i64 (string.string-length text)]
    (while (and (< index length) (!= (string.string-ref text index) '\n'))
      (set! index (+ index 1)))
    index))

(define (embedded-stdlib-tlci-trim-cr [line : String]) : String
  (let
    [length : i64 (string.string-length line)]
    (if (and (> length 0) (= (string.string-ref line (- length 1)) '\r'))
      (string.substring line 0 (- length 1))
      line)))

(define (embedded-stdlib-tlci-module-name [suffix : (& suffix str)]) : String
  (let
    [length : i64 (string.string-length suffix)]
    (if (and
      (> length 3)
      (= (string.string-ref suffix (- length 3)) '.')
      (= (string.string-ref suffix (- length 2)) 't')
      (= (string.string-ref suffix (- length 1)) 'l'))
      (str_cat.str-cat "stdlib." (string.substring suffix 0 (- length 3)))
      "")))

(define (embedded-stdlib-tlci-push-name!
  [names : (&mut names svec.Vec)]
  [module : (& module str)]
  [name-id : i64]) : unit
  (let
    [name : String
      (if (= (string.string-length module) 0)
        (ci.intern-str name-id)
        (str_cat.str-cat (string.copy module) "/" (ci.intern-str name-id)))]
    [index : i64 0]
    [duplicate : bool false]
    (while (and (not duplicate) (< index (svec.len names)))
      (if (string.eq (svec.get names index "") name)
        (set! duplicate true)
        (set! index (+ index 1))))
    (if duplicate
      (set!
        embedded-stdlib-tlci-build-error
        (str_cat.str-cat "duplicate stdlib macro identity: " name))
      (svec.push-ref! names name))))

(define (embedded-stdlib-tlci-collect-decl!
  [decl : ast.AstDecl]
  [module : (& module str)]
  [names : (&mut names svec.Vec)]
  [captures
    : (&mut captures compiler_tlci_native_producer.TlciNativeMacroCaptures)]) : unit
  (match decl
    [(DefMacro decl-meta name params ret body)
      (embedded-stdlib-tlci-push-name! names module name)
      (compiler_tlci_native_producer.tlci-native-macro-captures-push!
        captures
        (compiler_tlci_native_producer.TlciNativeMacroCapture
          (compiler_tlci_native_producer.embedded-stdlib-tlci-identity
            (& (embedded-stdlib-tlci-source-context))
            (string.copy module)
            name)
          params
          (compiler_tlci_native_producer.embedded-native-macro-result-kind
            (& (embedded-stdlib-tlci-source-context))
            ret)
          body))]
    [(Unsafe inner)
      (embedded-stdlib-tlci-collect-decl!
        (ast.ast-decl-box-shared-view inner)
        module
        names
        captures)]
    [(ModuleBody nested body)
      (embedded-stdlib-tlci-collect-decls!
        (ast.ast-decl-list-box-shared-view body)
        (ci.intern-str nested)
        names
        captures)]
    [_ unit]))

(define (embedded-stdlib-tlci-collect-decls!
  [decls : ast.AstDeclList]
  [module : String]
  [names : (&mut names svec.Vec)]
  [captures
    : (&mut captures compiler_tlci_native_producer.TlciNativeMacroCaptures)]) : unit
  (match (ast.ast-decl-list-step decls)
    [(Nil) unit]
    [(Cons decl rest)
      (match (ast.ast-place-shared-view decl)
        [(Module next-module)
          (embedded-stdlib-tlci-collect-decls!
            rest
            (ci.intern-str next-module)
            names
            captures)]
        [_
          (embedded-stdlib-tlci-collect-decl! decl (& module) names captures)
          (embedded-stdlib-tlci-collect-decls! rest module names captures)])]))

(define (embedded-stdlib-tlci-collect-file!
  [root : (& root str)]
  [suffix : String]
  [names : (&mut names svec.Vec)]
  [captures
    : (&mut captures compiler_tlci_native_producer.TlciNativeMacroCaptures)]) : unit
  (let
    [module : String (embedded-stdlib-tlci-module-name (& suffix))]
    [path : String
      (str_cat.str-cat (string.copy root) "/" (string.copy (& suffix)))]
    [source : String (byte_buf.to-string (io.read-file (string.copy (& path))))]
    (if (= (string.string-length module) 0)
      (set!
        embedded-stdlib-tlci-build-error
        (str_cat.str-cat "invalid embedded stdlib module suffix: " suffix))
      (begin
        (embedded-stdlib-tlci-hash-text! (& suffix))
        (embedded-stdlib-tlci-hash-text! (& source))
        (match (compiler_parse_core.parse-ast-source (& source))
          [(Err message)
            (set!
              embedded-stdlib-tlci-build-error
              (str_cat.str-cat "cannot parse " path ": " message))]
          [(Ok program)
            (match program
              [(Program decls)
                (embedded-stdlib-tlci-collect-decls!
                  (ast.ast-decl-list-box-shared-view decls)
                  module
                  names
                  captures)])])))))

(define (embedded-stdlib-tlci-collect-manifest!
  [manifest : String]
  [root : String]
  [start : i64]
  [names : (&mut names svec.Vec)]
  [captures
    : (&mut captures compiler_tlci_native_producer.TlciNativeMacroCaptures)]) : unit
  (when
    (and
      (=
        (string.string-length (embedded-stdlib-tlci-build-error-shared-view))
        0)
      (< start (string.string-length manifest)))
    (let
      [end : i64 (embedded-stdlib-tlci-line-end (& manifest) start)]
      [line : String
        (embedded-stdlib-tlci-trim-cr
          (string.substring manifest start (- end start)))]
      [next : i64
        (if (< end (string.string-length manifest))
          (+ end 1)
          end)]
      (when
        (> (string.string-length line) 0)
        (embedded-stdlib-tlci-collect-file! (& root) line names captures))
      (embedded-stdlib-tlci-collect-manifest! manifest root next names captures))))

(define (embedded-stdlib-tlci-params-variadic?
  [params : (& params ast.AstMacroParamList)]) : bool
  (let
    [index : i64 0]
    [found : bool false]
    (while (and (not found) (< index params.len))
      (match (array-ref params.slots index)
        [(Param _ _ variadic _)
          (if variadic
            (set! found true)
            (set! index (+ index 1)))]))
    found))

(define (embedded-stdlib-tlci-result-kind [result-kind : i64]) : String
  (cond [(= result-kind 1) "module"] [(= result-kind 2) "decls"] [else "expr"]))

;; Machine-readable, source-derived census used by the checked exhaustive
;; differential. The image catalog remains the authority for ordering and the
;; captured declarations provide the reviewed arity/result contract. Refs
;; #6609.
(define (embedded-stdlib-tlci-identity-manifest
  [names : (& names (__tl_dyn-array String))]
  [captures
    : (& captures compiler_tlci_native_producer.TlciNativeMacroCaptures)]) : String
  (let
    [out : String ""]
    [index : i64 0]
    (while (< index (array-length names))
      (let
        [identity : String (string.copy (& (array-ref names index)))]
        [slot : i64
          (compiler_tlci_native_producer.tlci-native-macro-capture-slot
            captures
            (ast.ast-place-shared-view identity))]
        (if (< slot 0)
          (set!
            embedded-stdlib-tlci-build-error
            (str_cat.str-cat
              "missing source capture for stdlib macro identity: "
              identity))
          (let
            [params : (& captures ast.AstMacroParamList)
              (& (__tl-project-field (array-ref captures.slots slot) params))]
            [result-kind-code : i64
              (__tl-project-field (array-ref captures.slots slot) result-kind)]
            [result-kind : String
              (embedded-stdlib-tlci-result-kind result-kind-code)]
            [owned-result-kind : String (string.copy (& result-kind))]
            (set!
              out
              (str_cat.str-cat
                out
                identity
                "\t"
                (string.int->string params.len)
                "\t"
                (if (embedded-stdlib-tlci-params-variadic? params)
                  "variadic"
                  "fixed")
                "\t"
                owned-result-kind
                "\n")))))
      (set! index (+ index 1)))
    out))

(define (embedded-native-write
  [output : String]
  [build-hash : String]
  [windows-target : bool]
  [rodata : (__tl_dyn-array u8)]
  [names : (__tl_dyn-array String)]
  [full-blockers : bool]
  [identity-manifest : bool]
  [captures
    : (& captures compiler_tlci_native_producer.TlciNativeMacroCaptures)]) : i64
  (match (compiler_tlci_native_producer.embedded-native-emit-package
    (& (embedded-stdlib-tlci-source-context))
    (tlci_core.tlci-metadata-emit
      (& (tlci_core.tlci-make-metadata "v1" "stdlib" "0.1.0")))
    (string.copy (& build-hash))
    windows-target
    (clone.deep rodata)
    (ast.ast-place-shared-view names)
    captures)
    [(Err message)
      (io.print-error (str_cat.str-cat "embedded stdlib tlci: " message "\n"))
      1]
    [(Ok _bytes)
      (let
        [native-count : i64
          (array-ref
            compiler_tlci_native_producer.embedded-stdlib-tlci-native-report-count
            0)]
        ;; The native entry count is an upper bound on coverage: a native entry
        ;; may still route single arms back to the interpreter. Report the arm
        ;; sites separately so #5596's zero-fallback goal is measurable.
        ;; Per-shell reasons on stderr, one `identity<TAB>reason` line each, so
        ;; a family's real blocker is read out of the producer instead of
        ;; inferred from an AST histogram, which mis-predicts it. stdout keeps
        ;; exactly the two lines the gates match on. Refs #5596.
        (io.print-error
          (if full-blockers
            (string.copy
              (&
                (array-ref
                  compiler_tlci_native_producer.embedded-stdlib-tlci-native-report-full-reasons
                  0)))
            (if identity-manifest
              (embedded-stdlib-tlci-identity-manifest (& names) captures)
              (string.copy
                (&
                  (array-ref
                    compiler_tlci_native_producer.embedded-stdlib-tlci-native-report-reasons
                    0))))))
        (io.print-format
          "{}"
          (str_cat.str-cat
            "embedded stdlib tlci: coverage native-entries="
            (string.int->string
              (array-ref
                compiler_tlci_native_producer.embedded-stdlib-tlci-native-report-count
                0))
            " shell-entries="
            (string.int->string
              (-
                (array-length names)
                (array-ref
                  compiler_tlci_native_producer.embedded-stdlib-tlci-native-report-count
                  0)))
            " partial-entries="
            (string.int->string
              (array-ref
                compiler_tlci_native_producer.embedded-stdlib-tlci-native-report-partial-count
                0))
            " interpreted-arms="
            (string.int->string
              (array-ref
                compiler_tlci_native_producer.embedded-stdlib-tlci-native-report-interpreted-arms
                0))
            "\n"))
        (match (frames_encoder.compiler-embedded-stdlib-tlci-frames-build
          (& (embedded-stdlib-tlci-source-context))
          (tlci_core.tlci-metadata-emit
            (& (tlci_core.tlci-make-metadata "v1" "stdlib" "0.1.0")))
          build-hash
          windows-target
          rodata
          (& names)
          captures)
          [(Err message)
            (io.print-error (str_cat.str-cat message "\n"))
            1]
          [(Ok ordinary payload)
            (let
              [raw : byte_buf.ByteBuf (byte_buf.from-array ordinary)]
              [packed : byte_buf.ByteBuf (byte_buf.from-array payload)]
              (io.write-file
                (string.copy (& output))
                (byte_buf.as-bytes (& raw)))
              (io.write-file
                (str_cat.str-cat output ".tlch")
                (byte_buf.as-bytes (& packed)))
              (io.print-format
                "{}"
                (str_cat.str-cat
                  "embedded stdlib tlci: wrote "
                  (string.int->string (byte_buf.len (& raw)))
                  " bytes for "
                  (string.int->string (array-length names))
                  " macro entries ("
                  (string.int->string native-count)
                  " native)\n"))
              0)]))]))

(define (build-image) : i64
  (if (and (!= (io.arg-count) 8) (!= (io.arg-count) 9))
    (begin
      (io.print-error
        "usage: build image <module-manifest> <stdlib-root> <output.tlci> <linux|windows> <build-hash> <surface-rodata> [--full-blockers|--identity-manifest]\n")
      2)
    (let
      [manifest-path : String (io.arg 2)]
      [root : String (io.arg 3)]
      [output : String (io.arg 4)]
      [target : String (io.arg 5)]
      [build-hash : String (io.arg 6)]
      [rodata-path : String (io.arg 7)]
      [diagnostics-mode : bool (= (io.arg-count) 9)]
      [full-blockers : bool
        (and diagnostics-mode (string.eq (io.arg 8) "--full-blockers"))]
      [identity-manifest : bool
        (and diagnostics-mode (string.eq (io.arg 8) "--identity-manifest"))]
      [_report-mode : unit
        (compiler_tlci_native_producer.embedded-native-full-blocker-report-set!
          full-blockers)]
      [names : svec.Vec (svec.new)]
      [captures : compiler_tlci_native_producer.TlciNativeMacroCaptures
        (compiler_tlci_native_producer.tlci-native-macro-captures-new)]
      (cond
        [(and diagnostics-mode (not (or full-blockers identity-manifest)))
          (io.print-error
            (str_cat.str-cat
              "embedded stdlib tlci: invalid diagnostics mode: "
              (io.arg 8)
              "\n"))
          2]
        [(not (or (string.eq target "linux") (string.eq target "windows")))
          (io.print-error
            (str_cat.str-cat
              "embedded stdlib tlci: invalid host target: "
              target
              "\n"))
          1]
        [(not (string.eq target (embedded-stdlib-tlci-build-host)))
          (io.print-error
            (str_cat.str-cat
              "embedded stdlib tlci: requested host target `"
              target
              "` does not match build host `"
              (embedded-stdlib-tlci-build-host)
              "`\n"))
          1]
        [else
          (let
            [rodata : (__tl_dyn-array u8)
              (byte_buf.to-array (io.read-file rodata-path))]
            (embedded-stdlib-tlci-collect-manifest!
              (byte_buf.to-string (io.read-file manifest-path))
              root
              0
              (&mut names)
              (&mut captures))
            (if (>
              (string.string-length
                (embedded-stdlib-tlci-build-error-shared-view))
              0)
              (begin
                (io.print-error
                  (str_cat.str-cat
                    "embedded stdlib tlci: "
                    (embedded-stdlib-tlci-build-error-shared-view)
                    "\n"))
                1)
              (let
                [name-count : i64 (svec.len (& names))]
                [name-array (__tl_make-array String name-count)]
                [name-index : i64 0]
                (while (< name-index name-count)
                  (set!
                    (array-ref name-array name-index)
                    (svec.get (& names) name-index ""))
                  (set! name-index (+ name-index 1)))
                (embedded-native-write
                  output
                  build-hash
                  (string.eq target "windows")
                  rodata
                  name-array
                  full-blockers
                  identity-manifest
                  (& captures)))))]))))

;; Surface and image production run in separate processes and exchange
;; relocatable bytes, so their compiler-internal state stays independent.
(define (generate-prelude-surface) : i64
  (when
    (!= (io.arg-count) 7)
    (io.print-error
      "usage: build surface <stdlib-root> <output> <linux|windows> <build-hash> <source-hash>\n")
    (return 2))
  (let
    [root : String (io.arg 2)]
    [output : String (io.arg 3)]
    [target : String (io.arg 4)]
    [build-hash : String (io.arg 5)]
    [source-hash : String (io.arg 6)]
    (unless
      (or (string.eq target "linux") (string.eq target "windows"))
      (io.print-error (str_cat.str-cat "invalid host target: " target "\n"))
      (return 2))
    (match (prelude_surface_producer.prelude-surface-build
      root
      source-hash
      build-hash
      (string.eq target "windows"))
      [(Err message)
        (io.print-error (str_cat.str-cat "prelude surface: " message "\n"))
        1]
      [(Ok bytes)
        (let
          [contents : byte_buf.ByteBuf (byte_buf.from-array bytes)]
          (io.write-file output (byte_buf.as-bytes (& contents)))
          0)])))

(define (write-source-hash-preimage) : i64
  (when
    (!= (io.arg-count) 5)
    (io.print-error
      "usage: build image --source-hash-preimage <module-manifest> <stdlib-root>\n")
    (return 2))
  (let
    [manifest : String (byte_buf.to-string (io.read-file (io.arg 3)))]
    [root : String (io.arg 4)]
    [nul : byte_buf.ByteBuf (byte_buf.push (byte_buf.new) 0)]
    [start : i64 0]
    [length : i64 (string.string-length manifest)]
    (while (< start length)
      (let
        [end : i64 (embedded-stdlib-tlci-line-end (& manifest) start)]
        ;; The shell manifest reader consumed LF-terminated paths verbatim.
        (when (= end length) (break))
        (let
          [suffix : String (string.substring manifest start (- end start))]
          [path : String
            (str_cat.str-cat
              (string.copy (& root))
              "/"
              (string.copy (& suffix)))]
          [regular : bool
            (match (fs.try-file-kind (& path))
              [(OkFsFileKind kind) (fs.file-kind-regular? kind)]
              [_ false])]
          (unless
            regular
            (io.print-error
              (str_cat.str-cat "embedded stdlib module is missing: " path "\n"))
            (return 1))
          (let
            [source : byte_buf.ByteBuf (io.read-file path)]
            [size : String (string.int->string (byte_buf.len (& source)))]
            (io.stdout-write (byte_buf.str-as-bytes (& suffix)))
            (io.stdout-write (byte_buf.as-bytes (& nul)))
            (io.stdout-write (byte_buf.str-as-bytes (& size)))
            (io.stdout-write (byte_buf.as-bytes (& nul)))
            (io.stdout-write (byte_buf.as-bytes (& source)))))
        (set! start (+ end 1))))
    0))

(define (main) : i64
  (cond
    [(and (> (io.arg-count) 1) (string.eq (io.arg 1) "surface"))
      (generate-prelude-surface)]
    [(and (> (io.arg-count) 1) (string.eq (io.arg 1) "image"))
      (if (and
        (> (io.arg-count) 2)
        (string.eq (io.arg 2) "--source-hash-preimage"))
        (write-source-hash-preimage)
        (build-image))]
    [else
      (io.print-error "usage: build <surface|image> ...\n")
      2]))