(import stdlib.json)
(import stdlib.serialize)

(defstruct AuditJsonRecord
  (number i64)
  (flags (Tuple bool bool))
  (samples (Array i64 2)))

(import (serialize.serialize json AuditJsonRecord) as audit_json_record)
(import stdlib.runtime as _runtime)
(import stdlib.ffi as _ffi)
(import stdlib.profile as _profile)
(import stdlib.fs_rooted as _fs_rooted)
(import stdlib.random as _random)
(import stdlib.crypto_random)
(import stdlib.msvc)
(import stdlib.thread)
(import stdlib.sync)
(import stdlib.atomic as _atomic)
(import (thread.handle i64) as worker)
(import (sync.channel i64) as channel)
(import (sync.mutex i64) as mutex)
(import stdlib.text_buf_borrowed as _text_buf_borrowed)
(import stdlib.hash)
(import (hash.hash i64) as key_hash)
(import stdlib.hashmap)
(import (hashmap.hashmap i64 i64) as counts)
(import stdlib.arena)
(import stdlib.vector)
(import (vector.vector i64 core) as values)

(defstruct LedgerToken
  (:cleanup drop-token)
  (value i64 (:cleanup release-value)))

(define (release-value [_value : i64]) : unit
  unit)

(import (vector.vector LedgerToken) as tokens)

;; Typed uses also materialize lazily loaded modules for the observer.
(define (crypto-success? [result : crypto_random.ResultFillRandom]) : bool
  (match result
    [(OkFillRandom) true]
    [(ErrFillRandom _) false]))

(define (tool-executable [tool : (& tool msvc.MsvcTool)]) : (& tool str)
  (& tool.executable))

(define (main) : i64
  (let
    [_encoded : json.Json
      (audit_json_record.to-json
        (AuditJsonRecord 0 (tuple false false) (array 0 0)))]
    [items (values.new)]
    [scratch (arena.make)]
    (arena.destroy-safe! scratch)
    (values.len (& items))))

(import stdlib.net.ip as _ip)
(import stdlib.net.http_head_codec as _http_head_codec)
(import stdlib.net.http_trailer as _http_trailer)
(import stdlib.io_caller_result as _io_caller_result)