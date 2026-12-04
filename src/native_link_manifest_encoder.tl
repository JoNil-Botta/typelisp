;# Instantiate the canonical wire traversal for native-link structs without
;# importing the full serializer. The nested aliases follow serialize.encode-fields.
(import native_link_manifest_wire as wire)
(import stdlib.comptime as ct)
(import stdlib.serialize)

(defmacro (nested-encoders [T : type] [alias : ct.Expr]) : Decls
  (let
    [name : String
      (match alias
        [(ct.Expr.Var name) name]
        [_ (ct.comptime-error "native link encoder: expected an alias")])]
    (match (type-kind T)
      ["struct" `(import (native_link_manifest_encoder.encoder ,T) as ,alias)]
      [(or "array" "dyn-array")
        (let
          [element : ct.Expr (array-element-type T)]
          [element-alias : ct.Expr
            (ct.expr-var (ct.string-append name "_elem"))]
          `(native_link_manifest_encoder.nested-encoders
            ,element
            ,element-alias))]
      ["enum"
        (let
          [declarations : ct.Expr `(begin)]
          [variant : i64 0]
          (while (< variant (enum-variant-count T))
            (let
              [prefix : String
                (ct.string-append
                  (ct.string-append name "_variant_")
                  (ct.string-append (ct.int->string variant) "_payload_"))]
              [payload : i64 0]
              (while (< payload (enum-variant-payload-count T variant))
                (let
                  [payload-type : ct.Expr
                    (enum-variant-payload-type T variant payload)]
                  [payload-alias : ct.Expr
                    (ct.expr-var
                      (ct.string-append prefix (ct.int->string payload)))]
                  (set!
                    declarations
                    `(begin
                      ,declarations
                      (native_link_manifest_encoder.nested-encoders
                        ,payload-type
                        ,payload-alias))))
                (set! payload (+ payload 1))))
            (set! variant (+ variant 1)))
          declarations)]
      [(or "string" "bool" "u8" "u16" "u32" "u64" "i8" "i16" "i32" "i64")
        `(begin)]
      [_ (ct.comptime-error "native link encoder: unsupported field type")])))

(defmacro (encoder [T : type (:kind struct)]) : Module
  (let
    [module-name : ct.Expr
      (ct.expr-var
        (ct.string-append
          "native_link_manifest_encoder.generated."
          (type-nominal-name T)))]
    [declarations : ct.Expr `(begin)]
    [index : i64 0]
    (while (< index (struct-field-count T))
      (let
        [field-type : ct.Expr (struct-field-type T index)]
        [field-alias : ct.Expr
          (ct.expr-var
            (ct.string-append "__serialize_nested_f" (ct.int->string index)))]
        (set!
          declarations
          `(begin
            ,declarations
            (native_link_manifest_encoder.nested-encoders
              ,field-type
              ,field-alias))))
      (set! index (+ index 1)))
    `(begin
      (module ,module-name)
      (import native_link_manifest_types)
      (import native_link_manifest_wire)
      (import native_link_manifest_encoder)
      (import stdlib.serialize)
      ,declarations
      (define (encode-ref [value : (& value ,T)]) : native_link_manifest_wire.Value
        (native_link_manifest_wire.object-finish
          (stdlib.serialize.encode-fields native_link_manifest_wire ,T 0 value)))
      (define (encode [value : ,T]) : native_link_manifest_wire.Value
        (encode-ref (& value))))))