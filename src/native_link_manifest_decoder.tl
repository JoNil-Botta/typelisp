;# Canonical wire decoding for native-link structs, the inverse of
;# `native_link_manifest_encoder`. `stdlib.serialize` generates a module per
;# struct, returns at each failed hook, so every field repeats the cleanup of
;# those before it, and compares an enum tag with each variant inline: for a
;# toolchain profile that is a few percent of the compiler's own build. Here
;# one module holds every decoder, and a field is one call that records the
;# first failure in `error` and yields a placeholder; the caller drops the
;# value unless `error` is still empty.
(import native_link_manifest_wire as wire)
(import stdlib.comptime as ct)
(import stdlib.serialize)
(import stdlib.string)

;: The first failure of a decode; empty while it has succeeded.
(defstruct Failure
  (why String))

;: Record `why` unless an earlier failure is recorded.
(define (fail! [error : (&mut Failure)] [why : (& str)]) : unit
  (when (string.eq (& error.why) "") (set! error.why (string.copy why))))

(define (found [result : wire.Lookup] [why : (& str)] [error : (&mut Failure)]) : wire.Value
  (match result
    [(wire.Found value) value]
    [(wire.Missing)
      (fail! error why)
      (wire.Null)]))

;: Field `key` of the record `object`.
(define (field
  [object : (& wire.Value)]
  [key : (& str)]
  [error : (&mut Failure)]) : wire.Value
  (found
    (wire.field-value-owned object (string.copy key))
    "native link wire: missing field"
    error))

;: Element `index` of the sequence `items`.
(define (item [items : (& wire.Value)] [index : i64] [error : (&mut Failure)]) : wire.Value
  (found
    (wire.sequence-value-owned items index)
    "native link wire: missing sequence item"
    error))

(define (expect-record [value : (& wire.Value)] [error : (&mut Failure)]) : unit
  (match value
    [(wire.Record _) unit]
    [_ (fail! error "native link wire: expected record")]))

(define (count [value : (& wire.Value)] [error : (&mut Failure)]) : i64
  (match value
    [(wire.Sequence items) items.len]
    [_
      (fail! error "native link wire: expected sequence")
      0]))

(define (text [value : wire.Value] [error : (&mut Failure)]) : String
  (match value
    [(wire.ByteString found) found]
    [_
      (fail! error "native link wire: expected byte string")
      (string.copy "")]))

(define (boolean [value : wire.Value] [error : (&mut Failure)]) : bool
  (match value
    [(wire.Boolean found) found]
    [_
      (fail! error "native link wire: expected bool")
      false]))

(define (integer
  [value : wire.Value]
  [signed : bool]
  [bits : i64]
  [error : (&mut Failure)]) : u64
  (match (wire.integer-value value signed bits)
    [(wire.Integer number) number]
    [(wire.BadInteger)
      (fail! error "native link wire: integer out of range")
      (cast 0 : u64)]))

;: The index of the enum `value`'s tag in `variants`, where each variant is its
;: name, a digit for its payload count and a newline; 0 on a failure.
(define (variant-index
  [value : (& wire.Value)]
  [variants : (& str)]
  [error : (&mut Failure)]) : i64
  (expect-record value error)
  (let
    [tag : String (text (field value "tag" error) error)]
    [payload : wire.Value (field value "payload" error)]
    [payloads : i64 (count (& payload) error)]
    [length : i64 (string.string-length (& tag))]
    [total : i64 (string.string-length variants)]
    [start : i64 0]
    [index : i64 0]
    (while (< start total)
      (let
        [end : i64 start]
        (while (!= (cast (string.string-ref variants end) : i64) 10)
          (set! end (+ end 1)))
        (when
          (and
            (= (- end start) (+ length 1))
            (string.is-string-prefix-at variants (& tag) start))
          (when
            (!=
              (- (cast (string.string-ref variants (- end 1)) : i64) 48)
              payloads)
            (fail! error "serialize: enum payload length mismatch"))
          (return index))
        (set! start (+ end 1))
        (set! index (+ index 1))))
    (fail! error "serialize: unknown enum tag")
    0))

(define (expect-count
  [items : (& wire.Value)]
  [expected : i64]
  [error : (&mut Failure)]) : unit
  (when
    (!= (count items error) expected)
    (fail! error "serialize: sequence length mismatch")))

;: Decode the owned wire value `value` as a `T`, recording a failure in the
;: enclosing decoder's `error`.
(defmacro (decode-value [T : type] [value : ct.Expr]) : ct.Expr
  (let
    [error : ct.Expr (ct.expr-var "error")]
    [bits : i64
      (match (type-kind T)
        [(or "u8" "i8") 8]
        [(or "u16" "i16") 16]
        [(or "u32" "i32") 32]
        [_ 64])]
    (match (type-kind T)
      ["string" `(native_link_manifest_decoder.text ,value ,error)]
      ["bool" `(native_link_manifest_decoder.boolean ,value ,error)]
      [(or "u8" "u16" "u32" "u64")
        `(cast
          (native_link_manifest_decoder.integer
            ,value
            false
            ,(ct.expr-int bits)
            ,error)
          : ,T)]
      [(or "i8" "i16" "i32" "i64")
        `(cast
          (native_link_manifest_decoder.integer
            ,value
            true
            ,(ct.expr-int bits)
            ,error)
          : ,T)]
      ["struct"
        `(,(ct.expr-var (ct.string-append "decode-" (type-nominal-name T)))
          ,value
          ,error)]
      [(or "array" "dyn-array")
        (let
          [element : ct.Expr (array-element-type T)]
          [fixed : bool (string.eq (type-kind T) "array")]
          [length : ct.Expr
            (if fixed
              `(stdlib.serialize.array-fixed-length ,T)
              `(native_link_manifest_decoder.count (& items) ,error))]
          [out : ct.Expr
            (if fixed
              `(make-array ,element (stdlib.serialize.array-fixed-length ,T))
              `(__tl_make-array ,element length))]
          [check : ct.Expr
            (if fixed
              `(native_link_manifest_decoder.expect-count
                (& items)
                length
                ,error)
              `unit)]
          `(let
            [items : native_link_manifest_wire.Value ,value]
            [length : i64 ,length]
            [out : ,T ,out]
            [i : i64 0]
            ,check
            (while (< i length)
              (__tl_array-set!
                out
                i
                (native_link_manifest_decoder.decode-value
                  ,element
                  (native_link_manifest_decoder.item (& items) i ,error)))
              (set! i (+ i 1)))
            out))]
      ["enum" `(native_link_manifest_decoder.decode-enum ,T ,value)]
      [_
        (ct.comptime-error
          (ct.string-append
            "native link decoder: unsupported field type "
            (type-key T)))])))

(defmacro (decode-enum [T : type] [value : ct.Expr]) : ct.Expr
  (let
    [error : ct.Expr (ct.expr-var "error")]
    [value-name : String (ct.syntax-name-fresh "enum_value")]
    [index-name : String (ct.syntax-name-fresh "enum_index")]
    [variants : String ""]
    [result : ct.Expr `(begin)]
    [variant : i64 0]
    (while (< variant (enum-variant-count T))
      (let
        [payloads : i64 (enum-variant-payload-count T variant)]
        [payload : i64 (- payloads 1)]
        [arguments : ct.ExprList (ct.expr-list-empty)]
        (while (>= payload 0)
          (set!
            arguments
            (ct.expr-list-cons
              `(native_link_manifest_decoder.decode-value
                ,(enum-variant-payload-type T variant payload)
                (native_link_manifest_decoder.item
                  (&
                    (native_link_manifest_decoder.field
                      (& ,(ct.expr-var value-name))
                      "payload"
                      ,error))
                  ,(ct.expr-int payload)
                  ,error))
              arguments))
          (set! payload (- payload 1)))
        (let
          [construct : ct.Expr
            (ct.expr-call
              (ct.module-value-expr
                (type-nominal-module T)
                (enum-variant-name T variant))
              arguments)]
          ;; Variant 0 is also the placeholder of a failed lookup.
          (set!
            result
            (if (= variant 0)
              construct
              `(if (= ,(ct.expr-var index-name) ,(ct.expr-int variant))
                ,construct
                ,result))))
        (set!
          variants
          (ct.string-append
            variants
            (ct.string-append
              (enum-variant-name T variant)
              (ct.string-append (ct.int->string payloads) "\n")))))
      (set! variant (+ variant 1)))
    (ct.expr-let-scope
      value-name
      value
      (ct.expr-let-scope
        index-name
        `(native_link_manifest_decoder.variant-index
          (& ,(ct.expr-var value-name))
          ,(ct.expr-string variants)
          ,error)
        result))))

;: Define `decode-<name>` for the struct `T`: an owned wire value to a `T` that
;: is meaningful only while `error` is empty. It calls the decoder of each
;: struct `T` holds, which the same module defines.
(defmacro (struct-decoder [T : type (:kind struct)]) : Decls
  (let
    [value : ct.Expr (ct.expr-var "value")]
    [error : ct.Expr (ct.expr-var "error")]
    [arguments : ct.ExprList (ct.expr-list-empty)]
    [index : i64 (- (struct-field-count T) 1)]
    (while (>= index 0)
      (set!
        arguments
        (ct.expr-list-cons
          `(native_link_manifest_decoder.decode-value
            ,(struct-field-type T index)
            (native_link_manifest_decoder.field
              (& ,value)
              ,(ct.expr-string (struct-field-name T index))
              ,error))
          arguments))
      (set! index (- index 1)))
    `(define (,(ct.expr-var (ct.string-append "decode-" (type-nominal-name T)))
      [,value : native_link_manifest_wire.Value]
      [,error : (&mut native_link_manifest_decoder.Failure)]) : ,T
      (native_link_manifest_decoder.expect-record (& ,value) ,error)
      ,(ct.expr-call
        (ct.module-value-expr (type-nominal-module T) (type-nominal-name T))
        arguments))))