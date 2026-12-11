;# Decode a canonical toolchain profile record (the frame an importer admits,
;# `codec.encode-profile-record`). The decode-only instantiation lives here,
;# apart from the encode-only profile codec. A record decodes only when its
;# re-encoding is byte-identical.
(import native_link_manifest_types as n)
(import native_link_manifest_binary as binary)
(import native_link_manifest_binary_reader as reader)
(import native_link_manifest_codec as codec)
(import native_link_manifest_decoder as decoder)
(import stdlib.string)

(decoder.struct-decoder n.ContentIdentity)

(decoder.struct-decoder n.RuntimeVersion)

(decoder.struct-decoder n.SourceSpan)

(decoder.struct-decoder n.NativePathRef)

(decoder.struct-decoder n.LogicalRoot)

(decoder.struct-decoder n.ProfileFile)

(decoder.struct-decoder n.ProfileInput)

(decoder.struct-decoder n.ProfileTool)

(decoder.struct-decoder n.ProfileSearchRoot)

(decoder.struct-decoder n.WindowsImagePolicy)

(decoder.struct-decoder n.SystemImport)

(decoder.struct-decoder n.DebugPolicy)

(decoder.struct-decoder n.CapabilityRow)

(decoder.struct-decoder n.HardeningRow)

(decoder.struct-decoder n.NativeToolchainProfile)

(defenum NativeProfileResult
  (NativeProfile n.NativeToolchainProfile)
  (NativeProfileFailed codec.NativeCodecError))

(define (decode-profile-record
  [data : (& b (__tl_dyn-array u8))]
  [limits : (& l binary.Limits)]) : NativeProfileResult
  (match (reader.decode data (binary.ProfileDocument) limits)
    [(reader.DecodeFailed error) (NativeProfileFailed (codec.WireError error))]
    [(reader.Decoded tree)
      (let
        [failure : decoder.Failure (decoder.Failure "")]
        [value : n.NativeToolchainProfile
          (decode-NativeToolchainProfile tree (&mut failure))]
        (if (string.eq (& failure.why) "")
          (match (codec.encode-profile-record (& value) limits)
            [(codec.NativeEncodeFailed why) (NativeProfileFailed why)]
            [(codec.NativeBytes canonical)
              (if (codec.bytes-equal? data (& canonical))
                (NativeProfile value)
                (NativeProfileFailed (codec.NonCanonicalRecord)))])
          (NativeProfileFailed (codec.SchemaError failure.why))))]))