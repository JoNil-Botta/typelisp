;# Canonical semantic-input records for interchange and replay.
(import native_link_manifest_types as n)
(import native_link_manifest_wire as wire)
(import native_link_manifest_binary as binary)
(import native_link_manifest_binary_reader as reader)
(import native_link_manifest_budget as budget)
(import native_link_manifest_codec as codec)
(import stdlib.clone)
(import stdlib.serialize)
(import native_link_manifest_records as records)
(import (serialize.serialize wire n.NativeLinkSemanticInput) as input_codec)

(defenum NativeInputResult
  (NativeInput n.NativeLinkSemanticInput)
  (NativeInputFailed codec.NativeCodecError))

(define (normalize-input [value : n.NativeLinkSemanticInput]) : n.NativeLinkSemanticInput
  (set! value.manifest (records.normalize-manifest value.manifest))
  (set! value.profile (codec.normalize-profile value.profile))
  value)

(define (encode-input-record
  [value : (& v n.NativeLinkSemanticInput)]
  [limits : (& l binary.Limits)]) : codec.NativeBytesResult
  (let
    [check : budget.Budget (budget.new limits)]
    (budget.observe n.NativeLinkSemanticInput (deref value) (&mut check))
    (when
      (not check.ok)
      (return (codec.NativeEncodeFailed (codec.InputBudgetExceeded))))
    (let
      [tree : wire.Value
        (input_codec.encode (normalize-input (clone.deep (deref value))))]
      (match (binary.encode (& tree) (binary.SemanticInputDocument) limits)
        [(binary.Encoded data) (codec.NativeBytes data)]
        [(binary.EncodeFailed error)
          (codec.NativeEncodeFailed (codec.WireError error))]))))

(define (decode-input-record
  [data : (& b (__tl_dyn-array u8))]
  [limits : (& l binary.Limits)]) : NativeInputResult
  (match (reader.decode data (binary.SemanticInputDocument) limits)
    [(reader.DecodeFailed error) (NativeInputFailed (codec.WireError error))]
    [(reader.Decoded tree)
      (match (input_codec.decode tree)
        [(input_codec.Err error) (NativeInputFailed (codec.SchemaError error))]
        [(input_codec.Ok value)
          (match (encode-input-record (& value) limits)
            [(codec.NativeEncodeFailed error) (NativeInputFailed error)]
            [(codec.NativeBytes canonical)
              (if (codec.bytes-equal? data (& canonical))
                (NativeInput value)
                (NativeInputFailed (codec.NonCanonicalRecord)))])])]))