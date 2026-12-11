;# Decode a canonical toolchain profile record (the frame an importer admits,
;# `codec.encode-profile-record`). The serializer instantiation lives here,
;# apart from the encode-only profile codec. A record decodes only when its
;# re-encoding is byte-identical.
(import native_link_manifest_types as n)

;; The serializer instantiation below names `wire` as its tree module.
;; lint-allow: unused-import
(import native_link_manifest_wire as wire)
(import native_link_manifest_binary as binary)
(import native_link_manifest_binary_reader as reader)
(import native_link_manifest_codec as codec)
(import stdlib.serialize)
(import (serialize.serialize wire n.NativeToolchainProfile) as profile_codec)

(defenum NativeProfileResult
  (NativeProfile n.NativeToolchainProfile)
  (NativeProfileFailed codec.NativeCodecError))

(define (decode-profile-record
  [data : (& b (__tl_dyn-array u8))]
  [limits : (& l binary.Limits)]) : NativeProfileResult
  (match (reader.decode data (binary.ProfileDocument) limits)
    [(reader.DecodeFailed error) (NativeProfileFailed (codec.WireError error))]
    [(reader.Decoded tree)
      (match (profile_codec.decode tree)
        [(profile_codec.Err error)
          (NativeProfileFailed (codec.SchemaError error))]
        [(profile_codec.Ok value)
          (match (codec.encode-profile-record (& value) limits)
            [(codec.NativeEncodeFailed error) (NativeProfileFailed error)]
            [(codec.NativeBytes canonical)
              (if (codec.bytes-equal? data (& canonical))
                (NativeProfile value)
                (NativeProfileFailed (codec.NonCanonicalRecord)))])])]))