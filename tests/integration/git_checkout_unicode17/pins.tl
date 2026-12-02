(import stdlib.string)
(import stdlib.str_cat)
(import stdlib.byte_buf)
(import stdlib.crypto_sha256 as sha)
(import stdlib.io)

(define (fail [file : (& file str)] [line : i64] [message : String]) : never
  (io.eprintln "{}:{}: {}" file line message)
  (io.platform-exit 1))

(defstruct Pin
  (name String)
  (size i64)
  (hash String))

(define (pin [index : i64]) : Pin
  (match index
    [0
      (Pin
        "DerivedAge.txt"
        138286
        "f8ecdf768bdc210f201abd271d9bc587825618a86a7046a8146cc816393f1998")]
    [1
      (Pin
        "DerivedNormalizationProps.txt"
        1377582
        "71fd6a206a2c0cdd41feb6b7f656aa31091db45e9cedc926985d718397f9e488")]
    [2
      (Pin
        "NormalizationTest.txt"
        2827429
        "5019ffd530751a741900c849c0e010332f142a3612234639bd200b82138a87db")]
    [3
      (Pin
        "PropList.txt"
        145465
        "130dcddcaadaf071008bdfce1e7743e04fdfbc910886f017d9f9ac931d8c64dd")]
    [4
      (Pin
        "UnicodeData.txt"
        2198209
        "2e1efc1dcb59c575eedf5ccae60f95229f706ee6d031835247d843c11d96470c")]
    [_ (fail "inputs" 0 "invalid Unicode input index")]))

(define (read-pinned [directory : (& directory str)] [index : i64]) : String
  (let
    [source : Pin (pin index)]
    [path : String
      (str_cat.str-cat
        (string.copy directory)
        "/"
        (string.copy (& source.name)))]
    [contents : byte_buf.ByteBuf
      (match (io.try-read-file path)
        [(io.OkIoBytes value) value]
        [(io.ErrIoBytes _)
          (fail (& source.name) 0 "missing or unreadable pinned input")])]
    (when
      (!= (byte_buf.len (& contents)) source.size)
      (fail (& source.name) 0 "pinned byte size mismatch"))
    (match (sha.digest (byte_buf.as-bytes (& contents)))
      [(sha.Sha256FinalizeOk digest)
        (when
          (not (string.eq (sha.to-hex (& digest)) (& source.hash)))
          (fail (& source.name) 0 "pinned SHA-256 mismatch"))]
      [(sha.Sha256FinalizeErr _) (fail (& source.name) 0 "SHA-256 failure")])
    (byte_buf.to-string contents)))