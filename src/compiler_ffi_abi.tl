;; compiler_ffi_abi.tl - Canonical C ABI export records (#7396 record half).
;;
;; One immutable, validated `FfiAbiTable` per checked entry module is the only
;; semantic input of the C header renderer (`ffi_header_core.tl`), and later of
;; static artifact manifests and DLL export policy. It holds, per export: the
;; public C name, the internal link identity, the FFI-safe signature, and the
;; declaration's source span; per aggregate it names, the checked C layout.
;;
;; Export selection is deliberately one isolated function,
;; `ffi-abi-select-exports`: until `(:c-export "name")` metadata exists, a
;; function enters the table only when it carries `(:export-symbol "name")` AND
;; the caller names it explicitly. A raw `:export-symbol` never enters alone.
;;
;; The admitted type vocabulary is closed: fixed-width integers, f32/f64,
;; bool (result and field only), unit as a result or `void` pointee, raw
;; pointers, `(:repr c)` structs (behind pointers and as fields), and
;; `(:opaque)` aggregates behind pointers. Everything else is rejected with a
;; diagnostic spanning the exporting declaration. By-value aggregate parameters
;; and results and `bool` parameters are rejected on every target: the
;; `:export-symbol` entry does not yet lower them per the platform C ABI.
;;
;; Layout facts come from the typechecker's inline aggregate layout
;; (`tc-inline-aggregate-layout-for-id`); this module never computes layout.
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.text_buf)
(import stdlib.sort)
(import stdlib.vector)
(import (vector.vector String) as ffi_svec)
(import (vector.vector i64 core) as ffi_ivec)
(import (sort.vec String) as ffi_name_sort)
(import compiler_abi)
(import compiler_ast_types as ast)
(import compiler_builtin_ids as cbi)
(import compiler_diagnostic as cdiag)
(import compiler_intern as ci)
(import compiler_symbols as csym)
(import compiler_parse_core as parse_core)
(import compiler_typecheck_core as tc)

;; Bump when the serialized grammar or the meaning of a record changes.
(define ffi-abi-schema-version : i64
  1)

(define (ffi-abi-schema-tag) : String
  "typelisp-ffi-abi")

;; --- records ---------------------------------------------------------------
(defenum FfiAbiType
  (Int i64 bool)
  (F32)
  (F64)
  (Bool)
  (Void)
  (Ptr bool (Box FfiAbiType))
  (Struct String)
  (Opaque String))

(defstruct FfiAbiSpan
  (start-line i64)
  (start-col i64)
  (end-line i64)
  (end-col i64))

;; `count` is 0 for a plain field and N for a `(Array T N)` field.
(defstruct FfiAbiField
  (name String)
  (ty FfiAbiType)
  (offset i64)
  (count i64))

(import (vector.vector FfiAbiField core) as ffi_field_vec)
(import (vector.vector FfiAbiType core) as ffi_type_vec)

(defstruct FfiAbiStruct
  (name String)
  (size i64)
  (align i64)
  (fields ffi_field_vec.Vec))

(defstruct FfiAbiExport
  (name String)
  (link String)
  (ret FfiAbiType)
  (params ffi_type_vec.Vec)
  (path String)
  (span FfiAbiSpan))

(import (vector.vector FfiAbiStruct core) as ffi_struct_vec)
(import (vector.vector FfiAbiExport core) as ffi_export_vec)

;; Canonical order: opaque names ascending, structs in by-value dependency
;; order (ties by name), exports ascending by public name.
(defstruct FfiAbiTable
  (schema i64)
  (target compiler_abi.CompilerRegTargetAbi)
  (module String)
  (opaques ffi_svec.Vec)
  (structs ffi_struct_vec.Vec)
  (exports ffi_export_vec.Vec))

(defenum ResultFfiAbiTable
  (Ok FfiAbiTable)
  (Err cdiag.CompilerDiagnosticList))

(defenum ResultFfiAbiType
  (Ok FfiAbiType)
  (Err String))

(define (ffi-abi-type-clone [ty : (& FfiAbiType)]) : FfiAbiType
  (match ty
    [(Int bits signed?) (Int bits signed?)]
    [(F32) F32]
    [(F64) F64]
    [(Bool) Bool]
    [(Void) Void]
    [(Ptr mut? inner) (Ptr mut? (box (ffi-abi-type-clone (& (deref inner)))))]
    [(Struct name) (Struct (string.copy (& name)))]
    [(Opaque name) (Opaque (string.copy (& name)))]))

(define (ffi-abi-span-none) : FfiAbiSpan
  (FfiAbiSpan 1 1 1 1))

(define (ffi-abi-span-from-ast [span : ast.AstSourceSpan]) : FfiAbiSpan
  (FfiAbiSpan
    (cast span.start-line : i64)
    (cast span.start-col : i64)
    (cast span.end-line : i64)
    (cast span.end-col : i64)))

(define (ffi-abi-span-ast [span : (& FfiAbiSpan)]) : ast.AstSourceSpan
  (ast.ast-source-span
    span.start-line
    span.start-col
    span.end-line
    span.end-col))

(define (ffi-abi-diagnostic
  [path : (& str)]
  [span : (& FfiAbiSpan)]
  [message : String])
  (:cold) : cdiag.CompilerDiagnostic
  (cdiag.compiler-diagnostic-from-ast-span
    (string.copy path)
    (ffi-abi-span-ast span)
    message))

(define (ffi-abi-table-empty
  [target : compiler_abi.CompilerRegTargetAbi]
  [module : String]) : FfiAbiTable
  (FfiAbiTable
    ffi-abi-schema-version
    target
    module
    (ffi_svec.new)
    (ffi_struct_vec.new)
    (ffi_export_vec.new)))

;; --- target ----------------------------------------------------------------
(define (ffi-abi-target-name [target : (& compiler_abi.CompilerRegTargetAbi)]) : String
  (match target
    [(Linux) "linux-x86_64"]
    [(Windows) "windows-x86_64"]))

;; The one human-readable target ABI line; the only header text that differs
;; between targets.
(define (ffi-abi-target-abi-line
  [target : (& compiler_abi.CompilerRegTargetAbi)]) : String
  (match target
    [(Linux) "linux-x86_64 (System V AMD64 psABI, LP64)"]
    [(Windows) "windows-x86_64 (Microsoft x64, LLP64)"]))

(define (ffi-abi-link-identity
  [target : compiler_abi.CompilerRegTargetAbi]
  [public-name : String]) : String
  (compiler_abi.compiler-abi-internal-link-symbol
    target
    (compiler_abi.compiler-abi-c-export-body-symbol public-name)))

;; --- C identifiers ---------------------------------------------------------
(define (ffi-abi-ident-start? [c : char]) : bool
  (or (and (>= c 'a') (<= c 'z')) (and (>= c 'A') (<= c 'Z')) (= c '_')))

(define (ffi-abi-ident-char? [c : char]) : bool
  (or (ffi-abi-ident-start? c) (and (>= c '0') (<= c '9'))))

(define (ffi-abi-c-identifier-shape? [name : (& str)]) : bool
  (let
    [n : i64 (string.string-length name)]
    [i : i64 1]
    (if (or (= n 0) (not (ffi-abi-ident-start? (string.char-at name 0))))
      false
      (begin
        (while (< i n)
          (unless (ffi-abi-ident-char? (string.char-at name i)) (return false))
          (+= i 1))
        true))))

;; C11/C23 and C++ keywords, plus the names the header's standard includes
;; define. A public name equal to one of them cannot be declared portably.
(define (ffi-abi-reserved-words) : String
  " auto break case char const continue default do double else enum extern float for goto if inline int long register restrict return short signed sizeof static struct switch typedef union unsigned void volatile while _Alignas _Alignof _Atomic _Bool _Complex _Generic _Imaginary _Noreturn _Static_assert _Thread_local alignas alignof bool constexpr false nullptr static_assert thread_local true typeof typeof_unqual and and_eq asm bitand bitor catch char8_t char16_t char32_t class compl concept consteval constinit const_cast co_await co_return co_yield decltype delete dynamic_cast explicit export friend mutable namespace new noexcept not not_eq operator or or_eq private protected public reinterpret_cast requires static_cast template this throw try typeid typename using virtual wchar_t xor xor_eq NULL offsetof size_t ptrdiff_t max_align_t int8_t int16_t int32_t int64_t uint8_t uint16_t uint32_t uint64_t intptr_t uintptr_t intmax_t uintmax_t main ")

;; Why NAME cannot be a C identifier in the header, or "" when it can.
(define (ffi-abi-c-identifier-problem [name : (& str)]) : String
  (cond
    [(not (ffi-abi-c-identifier-shape? name))
      "is not a C identifier ([A-Za-z_][A-Za-z0-9_]*)"]
    [(= (string.char-at name 0) '_') "starts with '_', which C reserves"]
    [(string.contains name "__") "contains '__', which C reserves"]
    [(string.contains
        (& (ffi-abi-reserved-words))
        (& (str_cat.str-cat " " name " ")))
      "is a C/C++ keyword or a name the header's standard includes define"]
    [else ""]))

;; TypeLisp spells aggregate and field names in kebab case. Their C spelling
;; maps each '-' to '_' and nothing else; the result must then pass the
;; identifier checks and must not collide.
(define (ffi-abi-c-spelling [name : (& str)]) : String
  (let
    [buf : text_buf.TextBuf (text_buf.empty)]
    [i : i64 0]
    (while (< i (string.string-length name))
      (set!
        buf
        (text_buf.append
          buf
          (if (= (string.char-at name i) '-')
            "_"
            (string.substring name i 1))))
      (+= i 1))
    (text_buf.render buf)))

;; --- table canonicalization --------------------------------------------------
(define (ffi-abi-string-index [names : (& ffi_svec.Vec)] [name : (& str)]) : i64
  (let
    [i : i64 0]
    (while (< i names.len)
      (when (string.eq (& (array-ref names.slots i)) name) (return i))
      (+= i 1))
    -1))

(define (ffi-abi-struct-index
  [structs : (& ffi_struct_vec.Vec)]
  [name : (& str)]) : i64
  (let
    [i : i64 0]
    (while (< i structs.len)
      (when (string.eq (& (array-ref structs.slots i).name) name) (return i))
      (+= i 1))
    -1))

(define (ffi-abi-export-index
  [exports : (& ffi_export_vec.Vec)]
  [name : (& str)]) : i64
  (let
    [i : i64 0]
    (while (< i exports.len)
      (when (string.eq (& (array-ref exports.slots i).name) name) (return i))
      (+= i 1))
    -1))

;; Whether every by-value struct field of S names a struct already in DONE.
(define (ffi-abi-struct-ready? [s : (& FfiAbiStruct)] [done : (& ffi_svec.Vec)]) : bool
  (let
    [i : i64 0]
    (while (< i s.fields.len)
      (match (& (array-ref s.fields.slots i).ty)
        [(Struct dep)
          (when
            (and
              (not (string.eq (& dep) (& s.name)))
              (< (ffi-abi-string-index done (& dep)) 0))
            (return false))]
        [_ unit])
      (+= i 1))
    true))

(define (ffi-abi-struct-clone [s : (& FfiAbiStruct)]) : FfiAbiStruct
  (let
    [fields : ffi_field_vec.Vec (ffi_field_vec.new)]
    [i : i64 0]
    (while (< i s.fields.len)
      (ffi_field_vec.push-ref!
        (&mut fields)
        (FfiAbiField
          (string.copy (& (array-ref s.fields.slots i).name))
          (ffi-abi-type-clone (& (array-ref s.fields.slots i).ty))
          (array-ref s.fields.slots i).offset
          (array-ref s.fields.slots i).count))
      (+= i 1))
    (FfiAbiStruct (string.copy (& s.name)) s.size s.align fields)))

(define (ffi-abi-export-clone [e : (& FfiAbiExport)]) : FfiAbiExport
  (let
    [params : ffi_type_vec.Vec (ffi_type_vec.new)]
    [i : i64 0]
    (while (< i e.params.len)
      (ffi_type_vec.push-ref!
        (&mut params)
        (ffi-abi-type-clone (& (array-ref e.params.slots i))))
      (+= i 1))
    (FfiAbiExport
      (string.copy (& e.name))
      (string.copy (& e.link))
      (ffi-abi-type-clone (& e.ret))
      params
      (string.copy (& e.path))
      (FfiAbiSpan
        e.span.start-line
        e.span.start-col
        e.span.end-line
        e.span.end-col))))

(define (ffi-abi-sorted-names [names : (& ffi_svec.Vec)]) : ffi_svec.Vec
  (let
    [out : ffi_svec.Vec (ffi_svec.new)]
    [i : i64 0]
    (while (< i names.len)
      (ffi_svec.push-ref!
        (&mut out)
        (string.copy (& (array-ref names.slots i))))
      (+= i 1))
    (ffi_name_sort.sort! (&mut out) sort.string-less?)
    out))

;; Structs in by-value dependency order; among the structs ready at a step,
;; the least name goes first. Layout already rejected by-value cycles.
(define (ffi-abi-structs-in-dependency-order [structs : (& ffi_struct_vec.Vec)]) : ffi_struct_vec.Vec
  (let
    [all-names : ffi_svec.Vec (ffi_svec.new)]
    [i : i64 0]
    (while (< i structs.len)
      (ffi_svec.push-ref!
        (&mut all-names)
        (string.copy (& (array-ref structs.slots i).name)))
      (+= i 1))
    (let
      [names : ffi_svec.Vec (ffi-abi-sorted-names (& all-names))]
      [done : ffi_svec.Vec (ffi_svec.new)]
      [out : ffi_struct_vec.Vec (ffi_struct_vec.new)]
      [progress : bool true]
      (while (and progress (< done.len names.len))
        (set! progress false)
        (let
          [k : i64 0]
          (while (< k names.len)
            (let
              [name : String (string.copy (& (array-ref names.slots k)))]
              [index : i64 (ffi-abi-struct-index structs (& name))]
              (when
                (and
                  (< (ffi-abi-string-index (& done) (& name)) 0)
                  (ffi-abi-struct-ready?
                    (& (array-ref structs.slots index))
                    (& done)))
                (ffi_struct_vec.push-ref!
                  (&mut out)
                  (ffi-abi-struct-clone (& (array-ref structs.slots index))))
                (ffi_svec.push-ref! (&mut done) name)
                (set! progress true)
                (set! k names.len)))
            (+= k 1))))
      out)))

(define (ffi-abi-exports-sorted [exports : (& ffi_export_vec.Vec)]) : ffi_export_vec.Vec
  (let
    [all-names : ffi_svec.Vec (ffi_svec.new)]
    [i : i64 0]
    (while (< i exports.len)
      (ffi_svec.push-ref!
        (&mut all-names)
        (string.copy (& (array-ref exports.slots i).name)))
      (+= i 1))
    (let
      [names : ffi_svec.Vec (ffi-abi-sorted-names (& all-names))]
      [out : ffi_export_vec.Vec (ffi_export_vec.new)]
      [k : i64 0]
      (while (< k names.len)
        (ffi_export_vec.push-ref!
          (&mut out)
          (ffi-abi-export-clone
            (&
              (array-ref
                exports.slots
                (ffi-abi-export-index exports (& (array-ref names.slots k)))))))
        (+= k 1))
      out)))

;; Why export E cannot join TABLE after the exports in SEEN, or "".
(define (ffi-abi-export-problem
  [e : (& FfiAbiExport)]
  [seen : (& ffi_svec.Vec)]
  [table : (& FfiAbiTable)]) : String
  (let
    [problem : String (ffi-abi-c-identifier-problem (& e.name))]
    (cond
      [(not (string.eq (& problem) "")) problem]
      [(>= (ffi-abi-string-index seen (& e.name)) 0)
        "is exported more than once"]
      [(or
          (>= (ffi-abi-string-index (& table.opaques) (& e.name)) 0)
          (>= (ffi-abi-struct-index (& table.structs) (& e.name)) 0))
        "collides with an exported C type name"]
      [else ""])))

;; Validate the whole-table rules and put the table in canonical order:
;; public names are unique valid C identifiers, and no public function name
;; collides with an exported C type name.
(define (ffi-abi-table-finish [table : FfiAbiTable]) : ResultFfiAbiTable
  (let
    [diags : cdiag.CompilerDiagnosticList
      (cdiag.compiler-diagnostic-list-empty)]
    [seen : ffi_svec.Vec (ffi_svec.new)]
    [i : i64 0]
    (while (< i table.exports.len)
      (let
        [problem : String
          (ffi-abi-export-problem
            (& (array-ref table.exports.slots i))
            (& seen)
            (& table))]
        (unless
          (string.eq (& problem) "")
          (cdiag.compiler-diagnostic-list-push!
            (&mut diags)
            (ffi-abi-diagnostic
              (& (array-ref table.exports.slots i).path)
              (& (array-ref table.exports.slots i).span)
              (str_cat.str-cat
                "C export: public name `"
                (& (array-ref table.exports.slots i).name)
                "` "
                problem))))
        (ffi_svec.push-ref!
          (&mut seen)
          (string.copy (& (array-ref table.exports.slots i).name))))
      (+= i 1))
    (if (> (cdiag.compiler-diagnostic-list-count diags) 0)
      (Err diags)
      (Ok
        (FfiAbiTable
          table.schema
          table.target
          table.module
          (ffi-abi-sorted-names (& table.opaques))
          (ffi-abi-structs-in-dependency-order (& table.structs))
          (ffi-abi-exports-sorted (& table.exports)))))))

;; --- serialization -----------------------------------------------------------
;;
;; A line-oriented ASCII grammar, one record per block, in canonical table
;; order. Types are prefix token sequences: `i8..i64 u8..u64 f32 f64 bool void`,
;; `ptr T` (const pointee), `mutptr T`, `struct NAME`, `opaque NAME`.
;;
;;   typelisp-ffi-abi 1
;;   target linux-x86_64
;;   module NAME
;;   opaque NAME
;;   struct NAME SIZE ALIGN
;;   field NAME OFFSET COUNT TYPE...
;;   end
;;   export PUBLIC LINK
;;   at START-LINE START-COL END-LINE END-COL PATH
;;   ret TYPE...
;;   param TYPE...
;;   end
(define (ffi-abi-type-text [ty : (& FfiAbiType)]) : String
  (match ty
    [(Int bits signed?)
      (str_cat.str-cat
        (if signed?
          "i"
          "u")
        (string.int->string bits))]
    [(F32) "f32"]
    [(F64) "f64"]
    [(Bool) "bool"]
    [(Void) "void"]
    [(Ptr mut? inner)
      (str_cat.str-cat
        (if mut?
          "mutptr "
          "ptr ")
        (ffi-abi-type-text (& (deref inner))))]
    [(Struct name) (str_cat.str-cat "struct " (& name))]
    [(Opaque name) (str_cat.str-cat "opaque " (& name))]))

(define (ffi-abi-struct-text [s : (& FfiAbiStruct)]) : String
  (let
    [buf : text_buf.TextBuf
      (text_buf.append
        (text_buf.empty)
        (str_cat.str-cat
          "struct "
          (& s.name)
          " "
          (string.int->string s.size)
          " "
          (string.int->string s.align)
          "\n"))]
    [k : i64 0]
    (while (< k s.fields.len)
      (set!
        buf
        (text_buf.append
          buf
          (str_cat.str-cat
            "field "
            (& (array-ref s.fields.slots k).name)
            " "
            (string.int->string (array-ref s.fields.slots k).offset)
            " "
            (string.int->string (array-ref s.fields.slots k).count)
            " "
            (ffi-abi-type-text (& (array-ref s.fields.slots k).ty))
            "\n")))
      (+= k 1))
    (text_buf.render (text_buf.append buf "end\n"))))

(define (ffi-abi-export-text [e : (& FfiAbiExport)]) : String
  (let
    [buf : text_buf.TextBuf
      (text_buf.append
        (text_buf.empty)
        (str_cat.str-cat
          "export "
          (& e.name)
          " "
          (& e.link)
          "\nat "
          (string.int->string e.span.start-line)
          " "
          (string.int->string e.span.start-col)
          " "
          (string.int->string e.span.end-line)
          " "
          (string.int->string e.span.end-col)
          " "
          (& e.path)
          "\nret "
          (ffi-abi-type-text (& e.ret))
          "\n"))]
    [k : i64 0]
    (while (< k e.params.len)
      (set!
        buf
        (text_buf.append
          buf
          (str_cat.str-cat
            "param "
            (ffi-abi-type-text (& (array-ref e.params.slots k)))
            "\n")))
      (+= k 1))
    (text_buf.render (text_buf.append buf "end\n"))))

(define (ffi-abi-table-serialize [table : (& FfiAbiTable)]) : String
  (let
    [buf : text_buf.TextBuf
      (text_buf.append
        (text_buf.empty)
        (str_cat.str-cat
          (ffi-abi-schema-tag)
          " "
          (string.int->string table.schema)
          "\ntarget "
          (ffi-abi-target-name (& table.target))
          "\nmodule "
          (& table.module)
          "\n"))]
    [i : i64 0]
    (while (< i table.opaques.len)
      (set!
        buf
        (text_buf.append
          buf
          (str_cat.str-cat "opaque " (& (array-ref table.opaques.slots i)) "\n")))
      (+= i 1))
    (set! i 0)
    (while (< i table.structs.len)
      (set!
        buf
        (text_buf.append
          buf
          (ffi-abi-struct-text (& (array-ref table.structs.slots i)))))
      (+= i 1))
    (set! i 0)
    (while (< i table.exports.len)
      (set!
        buf
        (text_buf.append
          buf
          (ffi-abi-export-text (& (array-ref table.exports.slots i)))))
      (+= i 1))
    (text_buf.render buf)))

;; --- parsing (fail closed: unknown tags, versions and tokens are errors) -----
(defenum ResultFfiAbiParse
  (Ok FfiAbiTable)
  (Err String))

(defstruct FfiAbiTokens
  (items ffi_svec.Vec)
  (next i64))

(define (ffi-abi-split [text : (& str)] [separator : u8]) : ffi_svec.Vec
  (let
    [out : ffi_svec.Vec (ffi_svec.new)]
    [start : i64 0]
    [n : i64 (string.string-length text)]
    (while (< start n)
      (let
        [end0 : i64 (string.index-of-byte text start separator)]
        [end : i64
          (if (< end0 0)
            n
            end0)]
        (ffi_svec.push-ref!
          (&mut out)
          (string.substring text start (- end start)))
        (set! start (+ end 1))))
    out))

(define (ffi-abi-token [tokens : (&mut FfiAbiTokens)]) : String
  (if (< tokens.next tokens.items.len)
    (let
      [value : String
        (string.copy (& (array-ref tokens.items.slots tokens.next)))]
      (+= tokens.next 1)
      value)
    ""))

(define (ffi-abi-parse-int [text : (& str)]) : i64
  (match (string.parse-i64 text)
    [(OkParseI64 value)
      (if (>= value 0)
        value
        -1)]
    [(ErrParseI64 _) -1]))

(define (ffi-abi-parse-type [tokens : (&mut FfiAbiTokens)]) : ResultFfiAbiType
  (let
    [word : String (ffi-abi-token tokens)]
    (cond
      [(string.eq (& word) "i8") (Ok (Int 8 true))]
      [(string.eq (& word) "i16") (Ok (Int 16 true))]
      [(string.eq (& word) "i32") (Ok (Int 32 true))]
      [(string.eq (& word) "i64") (Ok (Int 64 true))]
      [(string.eq (& word) "u8") (Ok (Int 8 false))]
      [(string.eq (& word) "u16") (Ok (Int 16 false))]
      [(string.eq (& word) "u32") (Ok (Int 32 false))]
      [(string.eq (& word) "u64") (Ok (Int 64 false))]
      [(string.eq (& word) "f32") (Ok F32)]
      [(string.eq (& word) "f64") (Ok F64)]
      [(string.eq (& word) "bool") (Ok Bool)]
      [(string.eq (& word) "void") (Ok Void)]
      [(or (string.eq (& word) "ptr") (string.eq (& word) "mutptr"))
        (match (ffi-abi-parse-type tokens)
          [(Ok inner) (Ok (Ptr (string.eq (& word) "mutptr") (box inner)))]
          [(Err message) (Err message)])]
      [(string.eq (& word) "struct") (Ok (Struct (ffi-abi-token tokens)))]
      [(string.eq (& word) "opaque") (Ok (Opaque (ffi-abi-token tokens)))]
      [else (Err (str_cat.str-cat "unknown type token `" word "`"))])))

(define (ffi-abi-line-tokens [line : (& str)]) : FfiAbiTokens
  (FfiAbiTokens (ffi-abi-split line 32) 0))

(define (ffi-abi-parse-error [line-number : i64] [message : String]) : ResultFfiAbiParse
  (Err
    (str_cat.str-cat
      "ffi-abi: line "
      (string.int->string (+ line-number 1))
      ": "
      message)))

(define (ffi-abi-parse-target [name : (& str)] [ok : (&mut bool)]) : compiler_abi.CompilerRegTargetAbi
  (cond
    [(string.eq name "linux-x86_64") compiler_abi.CompilerRegTargetAbi.Linux]
    [(string.eq name "windows-x86_64")
      compiler_abi.CompilerRegTargetAbi.Windows]
    [else
      (set! (deref ok) false)
      compiler_abi.CompilerRegTargetAbi.Linux]))

;; Parse a serialized table. The result re-serializes byte for byte.
(define (ffi-abi-table-parse [text : (& str)]) : ResultFfiAbiParse
  (let
    [lines : ffi_svec.Vec (ffi-abi-split text 10)]
    [header : FfiAbiTokens
      (ffi-abi-line-tokens (& (ffi_svec.get (& lines) 0 "")))]
    [tag : String (ffi-abi-token (&mut header))]
    [version : i64 (ffi-abi-parse-int (& (ffi-abi-token (&mut header))))]
    (cond
      [(not (string.eq (& tag) (& (ffi-abi-schema-tag))))
        (ffi-abi-parse-error 0 "not a typelisp-ffi-abi table")]
      [(not (= version ffi-abi-schema-version))
        (ffi-abi-parse-error 0 "unsupported schema version")]
      [else
        (let
          [target-line : FfiAbiTokens
            (ffi-abi-line-tokens (& (ffi_svec.get (& lines) 1 "")))]
          [module-line : FfiAbiTokens
            (ffi-abi-line-tokens (& (ffi_svec.get (& lines) 2 "")))]
          [target-ok : bool true]
          [target : compiler_abi.CompilerRegTargetAbi
            (begin
              (unless
                (string.eq (& (ffi-abi-token (&mut target-line))) "target")
                (set! target-ok false))
              (ffi-abi-parse-target
                (& (ffi-abi-token (&mut target-line)))
                (&mut target-ok)))]
          [_module-tag : String (ffi-abi-token (&mut module-line))]
          [table : FfiAbiTable
            (ffi-abi-table-empty target (ffi-abi-token (&mut module-line)))]
          [index : i64 3]
          (unless target-ok (return (ffi-abi-parse-error 1 "bad target line")))
          (while (< index lines.len)
            (let
              [tokens : FfiAbiTokens
                (ffi-abi-line-tokens (& (array-ref lines.slots index)))]
              [kind : String (ffi-abi-token (&mut tokens))]
              (cond
                [(string.eq (& kind) "")
                  (unless
                    (= index (- lines.len 1))
                    (return (ffi-abi-parse-error index "empty line")))]
                [(string.eq (& kind) "opaque")
                  (ffi_svec.push-ref!
                    (&mut table.opaques)
                    (ffi-abi-token (&mut tokens)))]
                [(string.eq (& kind) "struct")
                  (let
                    [name : String (ffi-abi-token (&mut tokens))]
                    [size : i64
                      (ffi-abi-parse-int (& (ffi-abi-token (&mut tokens))))]
                    [align : i64
                      (ffi-abi-parse-int (& (ffi-abi-token (&mut tokens))))]
                    [fields : ffi_field_vec.Vec (ffi_field_vec.new)]
                    (+= index 1)
                    (while (and
                      (< index lines.len)
                      (not (string.eq (& (array-ref lines.slots index)) "end")))
                      (let
                        [ft : FfiAbiTokens
                          (ffi-abi-line-tokens
                            (& (array-ref lines.slots index)))]
                        [field-kind : String (ffi-abi-token (&mut ft))]
                        [field-name : String (ffi-abi-token (&mut ft))]
                        [offset : i64
                          (ffi-abi-parse-int (& (ffi-abi-token (&mut ft))))]
                        [count : i64
                          (ffi-abi-parse-int (& (ffi-abi-token (&mut ft))))]
                        (unless
                          (and
                            (string.eq (& field-kind) "field")
                            (>= offset 0)
                            (>= count 0))
                          (return (ffi-abi-parse-error index "bad field line")))
                        (match (ffi-abi-parse-type (&mut ft))
                          [(Ok ty)
                            (ffi_field_vec.push-ref!
                              (&mut fields)
                              (FfiAbiField field-name ty offset count))]
                          [(Err message)
                            (return (ffi-abi-parse-error index message))]))
                      (+= index 1))
                    (when
                      (or (>= index lines.len) (< size 0) (< align 1))
                      (return (ffi-abi-parse-error index "bad struct block")))
                    (ffi_struct_vec.push-ref!
                      (&mut table.structs)
                      (FfiAbiStruct name size align fields)))]
                [(string.eq (& kind) "export")
                  (let
                    [name : String (ffi-abi-token (&mut tokens))]
                    [link : String (ffi-abi-token (&mut tokens))]
                    [at-line : String
                      (string.copy (& (ffi_svec.get (& lines) (+ index 1) "")))]
                    [at : FfiAbiTokens (ffi-abi-line-tokens (& at-line))]
                    [at-tag : String (ffi-abi-token (&mut at))]
                    [l0 : i64 (ffi-abi-parse-int (& (ffi-abi-token (&mut at))))]
                    [c0 : i64 (ffi-abi-parse-int (& (ffi-abi-token (&mut at))))]
                    [l1 : i64 (ffi-abi-parse-int (& (ffi-abi-token (&mut at))))]
                    [c1 : i64 (ffi-abi-parse-int (& (ffi-abi-token (&mut at))))]
                    [path-start : i64
                      (+
                        (string.string-length (& at-tag))
                        (string.string-length (& (string.int->string l0)))
                        (string.string-length (& (string.int->string c0)))
                        (string.string-length (& (string.int->string l1)))
                        (string.string-length (& (string.int->string c1)))
                        5)]
                    [ret-line : FfiAbiTokens
                      (ffi-abi-line-tokens
                        (& (ffi_svec.get (& lines) (+ index 2) "")))]
                    [ret-tag : String (ffi-abi-token (&mut ret-line))]
                    [params : ffi_type_vec.Vec (ffi_type_vec.new)]
                    (unless
                      (and
                        (string.eq (& at-tag) "at")
                        (string.eq (& ret-tag) "ret")
                        (>= l0 0)
                        (>= c0 0)
                        (>= l1 0)
                        (>= c1 0)
                        (<= path-start (string.string-length (& at-line))))
                      (return (ffi-abi-parse-error index "bad export block")))
                    (match (ffi-abi-parse-type (&mut ret-line))
                      [(Ok ret)
                        (begin
                          (set! index (+ index 3))
                          (while (and
                            (< index lines.len)
                            (not
                              (string.eq
                                (& (array-ref lines.slots index))
                                "end")))
                            (let
                              [pt : FfiAbiTokens
                                (ffi-abi-line-tokens
                                  (& (array-ref lines.slots index)))]
                              (unless
                                (string.eq
                                  (& (ffi-abi-token (&mut pt)))
                                  "param")
                                (return
                                  (ffi-abi-parse-error index "bad param line")))
                              (match (ffi-abi-parse-type (&mut pt))
                                [(Ok ty)
                                  (ffi_type_vec.push-ref! (&mut params) ty)]
                                [(Err message)
                                  (return (ffi-abi-parse-error index message))]))
                            (+= index 1))
                          (when
                            (>= index lines.len)
                            (return
                              (ffi-abi-parse-error index "unterminated export")))
                          (ffi_export_vec.push-ref!
                            (&mut table.exports)
                            (FfiAbiExport
                              name
                              link
                              ret
                              params
                              (string.substring
                                (& at-line)
                                path-start
                                (-
                                  (string.string-length (& at-line))
                                  path-start))
                              (FfiAbiSpan l0 c0 l1 c1))))]
                      [(Err message)
                        (return (ffi-abi-parse-error (+ index 2) message))]))]
                [else
                  (return
                    (ffi-abi-parse-error
                      index
                      (str_cat.str-cat "unknown record `" kind "`")))]))
            (+= index 1))
          (Ok table))])))

;; --- building the table from a checked program ------------------------------
;; Admission positions: a type's legal C forms depend on where it appears.
(define ffi-abi-position-param : i64
  0)
(define ffi-abi-position-result : i64
  1)
(define ffi-abi-position-pointee : i64
  2)
(define ffi-abi-position-field : i64
  3)

;; The aggregates reached so far. `ids` holds every nominal name id already
;; given a C name (structs, including ones still being built, then opaque
;; types); `names` the matching C names. Finished structs are in `structs`.
(defstruct FfiAbiBuild
  (ids ffi_ivec.Vec)
  (names ffi_svec.Vec)
  (opaques ffi_svec.Vec)
  (structs ffi_struct_vec.Vec))

(define (ffi-abi-build-new) : FfiAbiBuild
  (FfiAbiBuild
    (ffi_ivec.new)
    (ffi_svec.new)
    (ffi_svec.new)
    (ffi_struct_vec.new)))

(define (ffi-abi-build-id-index [build : (& FfiAbiBuild)] [name-id : i64]) : i64
  (let
    [i : i64 0]
    (while (< i build.ids.len)
      (when (= (array-ref build.ids.slots i) name-id) (return i))
      (+= i 1))
    -1))

(define (ffi-abi-unsupported [ty : ast.AstType] [why : String]) : ResultFfiAbiType
  (Err (str_cat.str-cat "type `" (tc.tc-type-render ty) "` " why)))

(define (ffi-abi-enum-message) : String
  "is an enum: enums have no C layout; export an integer + constants")

(define (ffi-abi-by-value-aggregate-message) : String
  "is an aggregate passed by value: the :export-symbol C entry does not yet lower by-value aggregates per the platform C ABI (System V 9-16 byte and float aggregates, Win64 16-byte and float aggregates); pass a pointer instead")

;; The declaration of nominal NAME-ID, when it is a struct or enum.
(define (ffi-abi-aggregate-decl [ctx : tc.TcContext] [name-id : i64]) : parse_core.ResultAstDecl
  (let
    [symbols (tc.tc-context-symbols (& ctx))]
    [handle : i64
      (csym.compiler-symbols-lookup-type-id-or
        symbols
        name-id
        (csym.compiler-symbols-missing-handle))]
    (if (and
      (csym.compiler-symbols-handle-found? handle)
      (or
        (=
          (csym.compiler-symbol-handle-kind handle)
          (csym.compiler-symbol-kind-defstruct))
        (=
          (csym.compiler-symbol-handle-kind handle)
          (csym.compiler-symbol-kind-defenum))))
      (csym.compiler-symbols-decl-at-index
        symbols
        (csym.compiler-symbol-handle-index handle))
      (Err "not a struct or enum"))))

(define (ffi-abi-decl-name-id [decl : (& ast.AstDecl)]) : i64
  (match decl
    [(or (DefStruct _ name _ _ _) (DefStructLifetimes _ name _ _ _ _)
         (DefEnum _ name _ _) (DefEnumLifetimes _ name _ _ _))
      name]
    [_ -1]))

(define (ffi-abi-decl-repr-c-struct? [decl : (& ast.AstDecl)]) : bool
  (match decl
    [(DefStruct _ _ repr _ _)
      (match repr
        [(C _ _) true]
        [(Default) false])]
    [_ false]))

(define (ffi-abi-decl-enum? [decl : (& ast.AstDecl)]) : bool
  (match decl
    [(or (DefEnum _ _ _ _) (DefEnumLifetimes _ _ _ _ _)) true]
    [_ false]))

;; Give nominal NAME-ID the C spelling of its declared name, or explain why it
;; cannot have one. Two TypeLisp types never share one C name.
(define (ffi-abi-claim-type-name!
  [build : (&mut FfiAbiBuild)]
  [name-id : i64]
  [declared : (& str)]) : String
  (let
    [c-name : String (ffi-abi-c-spelling declared)]
    [problem : String (ffi-abi-c-identifier-problem (& c-name))]
    (cond
      [(not (string.eq (& problem) ""))
        (str_cat.str-cat "type `" declared "`: C name `" c-name "` " problem)]
      [(>= (ffi-abi-string-index (& build.names) (& c-name)) 0)
        (str_cat.str-cat
          "type `"
          declared
          "`: C name `"
          c-name
          "` is already used by another exported type")]
      [else
        (ffi_ivec.push-ref! (&mut build.ids) name-id)
        (ffi_svec.push-ref! (&mut build.names) c-name)
        ""])))

(define (ffi-abi-admit
  [ctx : tc.TcContext]
  [build : (&mut FfiAbiBuild)]
  [ty : ast.AstType]
  [position : i64]) : ResultFfiAbiType
  (let
    [resolved : ast.AstType
      (tc.tc-type-without-regions
        (tc.tc-type-strip-region (tc.tc-resolve-type ctx ty)))]
    (match (& resolved)
      [(I8) (Ok (Int 8 true))]
      [(I16) (Ok (Int 16 true))]
      [(I32) (Ok (Int 32 true))]
      [(I64) (Ok (Int 64 true))]
      [(U8) (Ok (Int 8 false))]
      [(U16) (Ok (Int 16 false))]
      [(U32) (Ok (Int 32 false))]
      [(U64) (Ok (Int 64 false))]
      [(F32) (Ok F32)]
      [(F64) (Ok F64)]
      [(Bool)
        (if (= position ffi-abi-position-param)
          (ffi-abi-unsupported
            resolved
            "is a bool parameter: the :export-symbol C entry reads the whole register instead of its low byte; pass an integer instead")
          (Ok Bool))]
      [(Unit)
        (if (or
          (= position ffi-abi-position-result)
          (= position ffi-abi-position-pointee))
          (Ok Void)
          (ffi-abi-unsupported resolved "has no C value form"))]
      [(or (Ptr inner) (MutPtr inner))
        (match (ffi-abi-admit
          ctx
          build
          (tc.tc-context-type-get ctx inner)
          ffi-abi-position-pointee)
          [(Ok pointee)
            (Ok
              (Ptr
                (match (& resolved)
                  [(MutPtr _) true]
                  [_ false])
                (box pointee)))]
          [(Err message) (Err message)])]
      [(or (Struct name-id) (StructArgs name-id _) (Enum name-id)
           (EnumArgs name-id _) (Var name-id) (VarArgs name-id _))
        (ffi-abi-admit-nominal ctx build resolved name-id position)]
      [_ (ffi-abi-unsupported resolved "has no C ABI form")])))

(define (ffi-abi-admit-nominal
  [ctx : tc.TcContext]
  [build : (&mut FfiAbiBuild)]
  [resolved : ast.AstType]
  [name-id : i64]
  [position : i64]) : ResultFfiAbiType
  (match (ffi-abi-aggregate-decl ctx name-id)
    [(Err _) (ffi-abi-unsupported resolved "has no C ABI form")]
    [(Ok decl)
      (let
        [declared : String
          (ci.intern-syntax-name-text-or (ffi-abi-decl-name-id (& decl)) "")]
        [known : i64 (ffi-abi-build-id-index build name-id)]
        (cond
          [(ast.ast-decl-opaque? (& decl))
            (cond
              [(not (= position ffi-abi-position-pointee))
                (ffi-abi-unsupported
                  resolved
                  "is (:opaque): it may cross the C boundary only behind a pointer")]
              [(>= known 0)
                (Ok
                  (Opaque (string.copy (& (array-ref build.names.slots known)))))]
              [else
                (let
                  [problem : String
                    (ffi-abi-claim-type-name! build name-id (& declared))]
                  (if (string.eq (& problem) "")
                    (let
                      [c-name : String (ffi-abi-c-spelling (& declared))]
                      (ffi_svec.push-ref!
                        (&mut build.opaques)
                        (string.copy (& c-name)))
                      (Ok (Opaque c-name)))
                    (Err problem)))])]
          [(ffi-abi-decl-enum? (& decl))
            (ffi-abi-unsupported resolved (ffi-abi-enum-message))]
          [(not (ffi-abi-decl-repr-c-struct? (& decl)))
            (ffi-abi-unsupported
              resolved
              "is not (:repr c): only (:repr c) structs have a C layout")]
          [(or
              (= position ffi-abi-position-param)
              (= position ffi-abi-position-result))
            (ffi-abi-unsupported resolved (ffi-abi-by-value-aggregate-message))]
          [(>= known 0)
            (Ok (Struct (string.copy (& (array-ref build.names.slots known)))))]
          [else
            (let
              [problem : String
                (ffi-abi-claim-type-name! build name-id (& declared))]
              (if (string.eq (& problem) "")
                (ffi-abi-build-struct
                  ctx
                  build
                  name-id
                  (ffi-abi-c-spelling (& declared)))
                (Err problem)))]))]))

;; Record the checked layout of repr-c struct NAME-ID, already named C-NAME.
(define (ffi-abi-build-struct
  [ctx : tc.TcContext]
  [build : (&mut FfiAbiBuild)]
  [name-id : i64]
  [c-name : String]) : ResultFfiAbiType
  (match (tc.tc-inline-aggregate-layout-for-id ctx name-id)
    [(Err message) (Err message)]
    [(Ok layout)
      (match layout
        [(Enum _ _ _)
          (Err
            (str_cat.str-cat "type `" (& c-name) "` " (ffi-abi-enum-message)))]
        [(Struct size align field-layouts)
          (let
            [fields : ffi_field_vec.Vec (ffi_field_vec.new)]
            [field-names : ffi_svec.Vec (ffi_svec.new)]
            [count : i64
              (tc.tc-inline-field-layout-list-count (& field-layouts))]
            [i : i64 0]
            (while (< i count)
              (match (tc.tc-inline-field-layout-list-ref (& field-layouts) i)
                [(Field field-name-id field-ty offset)
                  (let
                    [declared : String
                      (ci.intern-syntax-name-text-or field-name-id "")]
                    [field-name : String (ffi-abi-c-spelling (& declared))]
                    [problem : String
                      (ffi-abi-c-identifier-problem (& field-name))]
                    [element : ast.AstType
                      (tc.tc-type-without-regions
                        (tc.tc-type-strip-region
                          (tc.tc-resolve-type ctx field-ty)))]
                    [array-count : i64
                      (match (& element)
                        [(Array _ n) n]
                        [_ 0])]
                    [element-ty : ast.AstType
                      (match (& element)
                        [(Array inner _) (tc.tc-context-type-get ctx inner)]
                        [_ element])]
                    (cond
                      [(not (string.eq (& problem) ""))
                        (return
                          (Err
                            (str_cat.str-cat
                              "struct `"
                              (& c-name)
                              "` field `"
                              declared
                              "`: C name `"
                              field-name
                              "` "
                              problem)))]
                      [(>=
                          (ffi-abi-string-index (& field-names) (& field-name))
                          0)
                        (return
                          (Err
                            (str_cat.str-cat
                              "struct `"
                              (& c-name)
                              "` field `"
                              declared
                              "`: C name `"
                              field-name
                              "` collides with another field")))]
                      [else
                        (match (ffi-abi-admit
                          ctx
                          build
                          element-ty
                          ffi-abi-position-field)
                          [(Ok field-type)
                            (ffi_svec.push-ref!
                              (&mut field-names)
                              (string.copy (& field-name)))
                            (ffi_field_vec.push-ref!
                              (&mut fields)
                              (FfiAbiField
                                field-name
                                field-type
                                offset
                                array-count))]
                          [(Err message)
                            (return
                              (Err
                                (str_cat.str-cat
                                  "struct `"
                                  (& c-name)
                                  "` field `"
                                  declared
                                  "`: "
                                  message)))])]))])
              (+= i 1))
            (ffi_struct_vec.push-ref!
              (&mut build.structs)
              (FfiAbiStruct (string.copy (& c-name)) size align fields))
            (Ok (Struct c-name)))])]))

;; --- export selection ----------------------------------------------------------
;;
;; The interim export source until `(:c-export "name")` metadata (syntax
;; proposal S6) lands: a top-level function of the entry file that carries
;; `(:export-symbol NAME)` for a NAME the caller requested. Every
;; `:export-symbol` function is lowered to a C-ABI entry
;; (`compiler-backend-index-c-export?`), so the attribute is the whole
;; condition. Replacing this function is the only change S6 needs here.
(defstruct FfiAbiCandidate
  (name String)
  (slot i64))

(import (vector.vector FfiAbiCandidate core) as ffi_candidate_vec)

(defenum ResultFfiAbiCandidates
  (Ok ffi_candidate_vec.Vec)
  (Err cdiag.CompilerDiagnosticList))

(define (ffi-abi-decl-export-symbol [decl : (& ast.AstDecl)]) : String
  (match decl
    [(DefFn _ _ _ _ _ metadata)
      (match (ast.ast-fn-metadata-export (& metadata))
        [(Export symbol) (ci.intern-id-str symbol)]
        [(No) ""])]
    [(Unsafe inner) (ffi-abi-decl-export-symbol (& (deref inner)))]
    [_ ""]))

(define (ffi-abi-select-exports
  [decls : (& ast.AstDeclList)]
  [paths : (& ast.AstDeclPathList)]
  [entry-path : (& str)]
  [requested : (& ffi_svec.Vec)]) : ResultFfiAbiCandidates
  (let
    [diags : cdiag.CompilerDiagnosticList
      (cdiag.compiler-diagnostic-list-empty)]
    [out : ffi_candidate_vec.Vec (ffi_candidate_vec.new)]
    [n : i64 (ast.ast-decl-list-len decls)]
    [r : i64 0]
    (while (< r requested.len)
      (let
        [name : String (string.copy (& (array-ref requested.slots r)))]
        [found : i64 -1]
        [matches : i64 0]
        [slot : i64 0]
        (while (< slot n)
          (when
            (and
              (string.eq
                (& (ast.ast-decl-path-list-get paths slot ""))
                entry-path)
              (string.eq
                (&
                  (ffi-abi-decl-export-symbol
                    (ast.ast-decl-list-ref-borrowed decls slot)))
                (& name)))
            (set! found slot)
            (+= matches 1))
          (+= slot 1))
        (cond
          [(< (ffi-abi-string-index requested (& name)) r)
            (cdiag.compiler-diagnostic-list-push!
              (&mut diags)
              (cdiag.compiler-diagnostic-at-start
                (string.copy entry-path)
                (str_cat.str-cat
                  "C export: `"
                  name
                  "` is requested more than once")))]
          [(= matches 0)
            (cdiag.compiler-diagnostic-list-push!
              (&mut diags)
              (cdiag.compiler-diagnostic-at-start
                (string.copy entry-path)
                (str_cat.str-cat
                  "C export: no top-level function in this file carries (:export-symbol \""
                  name
                  "\")")))]
          [(> matches 1)
            (cdiag.compiler-diagnostic-list-push!
              (&mut diags)
              (cdiag.compiler-diagnostic-at-start
                (string.copy entry-path)
                (str_cat.str-cat
                  "C export: more than one function carries (:export-symbol \""
                  name
                  "\")")))]
          [else
            (ffi_candidate_vec.push-ref!
              (&mut out)
              (FfiAbiCandidate name found))]))
      (+= r 1))
    (if (> (cdiag.compiler-diagnostic-list-count diags) 0)
      (Err diags)
      (Ok out))))

;; --- the table -----------------------------------------------------------------
(define (ffi-abi-decl-span [decls : (& ast.AstDeclList)] [slot : i64]) : FfiAbiSpan
  (match (parse_core.compiler-parse-decl-span
    (& (ast.ast-node-pool-state-capture))
    decls
    slot)
    [(Some span) (ffi-abi-span-from-ast span)]
    [(None) (ffi-abi-span-none)]))

(define (ffi-abi-fn-decl-params [decl : (& ast.AstDecl)]) : ast.AstParamList
  (match decl
    [(DefFn _ _ params _ _ _) (ast.ast-param-list-shallow-copy (& params))]
    [(Unsafe inner) (ffi-abi-fn-decl-params (& (deref inner)))]
    [_
      (ast.ast-param-list-shallow-copy
        (& (ast.AstParamList (__tl_make-array ast.AstParam 0) 0)))]))

(define (ffi-abi-fn-decl-ret [decl : (& ast.AstDecl)]) : ast.AstType
  (match decl
    [(DefFn _ _ _ ret _ _) (ast.clone-ast-type (& ret))]
    [(Unsafe inner) (ffi-abi-fn-decl-ret (& (deref inner)))]
    [_ (Unit)]))

;; CTX checking as the module of the entry file ENTRY-PATH: the one its
;; `(module NAME)` declaration names, else the root module.
(define (ffi-abi-entry-module-context
  [ctx : tc.TcContext]
  [decls : (& ast.AstDeclList)]
  [paths : (& ast.AstDeclPathList)]
  [entry-path : (& str)]) : tc.TcContext
  (let
    [n : i64 (ast.ast-decl-list-len decls)]
    [i : i64 0]
    (while (< i n)
      (when
        (string.eq (& (ast.ast-decl-path-list-get paths i "")) entry-path)
        (match (ast.ast-decl-list-ref-borrowed decls i)
          [(Module module-id)
            (return
              (tc.tc-context-with-module-id
                ctx
                (& (ci.intern-syntax-name-text-or module-id ""))
                module-id))]
          [_ unit]))
      (+= i 1))
    (tc.tc-context-with-module-id ctx "" cbi.compiler-builtin-id-fix-empty)))

;; Build and validate the C export table for the exports REQUESTED from the
;; entry file ENTRY-PATH of the checked program in CTX.
(define (ffi-abi-table-from-checked
  [ctx : tc.TcContext]
  [paths : (& ast.AstDeclPathList)]
  [entry-path : (& str)]
  [module : String]
  [target : compiler_abi.CompilerRegTargetAbi]
  [requested : (& ffi_svec.Vec)]) : ResultFfiAbiTable
  (let
    [program : ast.AstProgram (tc.tc-context-program ctx)]
    [decls : ast.AstDeclList
      (match program
        [(Program decls-box) (deref decls-box)])]
    [ctx : tc.TcContext
      (ffi-abi-entry-module-context ctx (& decls) paths entry-path)]
    (match (ffi-abi-select-exports (& decls) paths entry-path requested)
      [(Err diags) (Err diags)]
      [(Ok candidates)
        (let
          [diags : cdiag.CompilerDiagnosticList
            (cdiag.compiler-diagnostic-list-empty)]
          [build : FfiAbiBuild (ffi-abi-build-new)]
          [exports : ffi_export_vec.Vec (ffi_export_vec.new)]
          [c : i64 0]
          (while (< c candidates.len)
            (let
              [name : String
                (string.copy (& (array-ref candidates.slots c).name))]
              [slot : i64 (array-ref candidates.slots c).slot]
              [decl : ast.AstDecl
                (ast.ast-decl-list-get (& decls) slot (ast.ast-decl-fallback))]
              [span : FfiAbiSpan (ffi-abi-decl-span (& decls) slot)]
              [params : ast.AstParamList (ffi-abi-fn-decl-params (& decl))]
              [types : ffi_type_vec.Vec (ffi_type_vec.new)]
              [problem : String ""]
              [p : i64 0]
              (while (and (< p params.len) (string.eq (& problem) ""))
                (match (& (array-ref params.slots p))
                  [(Param _ param-ty _)
                    (match (ffi-abi-admit
                      ctx
                      (&mut build)
                      (ast.clone-ast-type (& param-ty))
                      ffi-abi-position-param)
                      [(Ok ty) (ffi_type_vec.push-ref! (&mut types) ty)]
                      [(Err message)
                        (set!
                          problem
                          (str_cat.str-cat
                            "parameter "
                            (string.int->string (+ p 1))
                            ": "
                            message))])])
                (+= p 1))
              (let
                [ret : FfiAbiType
                  (if (string.eq (& problem) "")
                    (match (ffi-abi-admit
                      ctx
                      (&mut build)
                      (ffi-abi-fn-decl-ret (& decl))
                      ffi-abi-position-result)
                      [(Ok ty) ty]
                      [(Err message)
                        (set! problem (str_cat.str-cat "result: " message))
                        Void])
                    Void)]
                (if (string.eq (& problem) "")
                  (ffi_export_vec.push-ref!
                    (&mut exports)
                    (FfiAbiExport
                      (string.copy (& name))
                      (ffi-abi-link-identity target (string.copy (& name)))
                      ret
                      types
                      (string.copy entry-path)
                      span))
                  (cdiag.compiler-diagnostic-list-push!
                    (&mut diags)
                    (ffi-abi-diagnostic
                      entry-path
                      (& span)
                      (str_cat.str-cat "C export `" name "`: " problem))))))
            (+= c 1))
          (if (> (cdiag.compiler-diagnostic-list-count diags) 0)
            (Err diags)
            (ffi-abi-table-finish
              (FfiAbiTable
                ffi-abi-schema-version
                target
                module
                build.opaques
                build.structs
                exports))))])))