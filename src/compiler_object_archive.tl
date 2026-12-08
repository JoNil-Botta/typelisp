;; Export facts captured before the object writer retires its symbol inventory.
(import compiler_backend_state as target)
(import stdlib.clone)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.vector)

(defstruct Export
  (name String)
  (ordinal i64))

(import (vector.vector Export core) as exports)

(defstruct ExportSummary
  (symbols exports.Vec)
  (name-bytes i64))

(define (clone-export-summary [source : (& ExportSummary)]) : ExportSummary
  (let
    [copy (exports.with-capacity source.symbols.len)]
    (for [i (iterator.range 0 source.symbols.len)]
      (exports.push-ref!
        (&mut copy)
        (Export
          (string.copy (& (array-ref source.symbols.slots i).name))
          (array-ref source.symbols.slots i).ordinal)))
    (ExportSummary copy source.name-bytes)))

(defstruct Object
  (bytes String)
  (exports ExportSummary))

(clone.gen-clone Object)

(defenum ResultObject
  (:must-use)
  (Ok Object)
  (Err String))

(defstruct Member
  (name String)
  (target target.CompilerBackendTarget)
  (object Object))

(clone.gen-clone Member)

(defenum ResultMember
  (:must-use)
  (Ok Member)
  (Err String))

(clone.gen-clone ResultMember)

(defenum ResultExport
  (:must-use)
  (Ok)
  (Err String))

(define max-symbols : i64
  262144)
(define max-name-bytes : i64
  16777216)

(define (empty-summary) : ExportSummary
  (ExportSummary (exports.new) 0))

(define (valid-member-name? [name : (& str)]) : bool
  (let
    [size (string.string-length name)]
    (unless (and (> size 0) (<= size 255)) (return false))
    (for [i (iterator.range 0 size)]
      (let
        [c (string.string-ref name i)]
        (unless
          (or
            (and (>= c 'A') (<= c 'Z'))
            (and (>= c 'a') (<= c 'z'))
            (and (>= c '0') (<= c '9'))
            (= c '_')
            (and (> i 0) (or (= c '.') (= c '+') (= c '-'))))
          (return false))))
    true))

(define (valid-export-name? [name : (& str)]) : bool
  (let
    [size (string.string-length name)]
    (unless (and (> size 0) (<= size 4096)) (return false))
    (for [i (iterator.range 0 size)]
      (when (= (cast (string.string-ref name i) : i64) 0) (return false)))
    true))

(define (record-export!
  [summary : (&mut ExportSummary)]
  [name : (& str)]
  [ordinal : i64]) : ResultExport
  (let
    [size (string.string-length name)]
    (when
      (or
        (>= summary.symbols.len max-symbols)
        (> size (- max-name-bytes summary.name-bytes)))
      (return (Err "archive export summary exceeds resource limits")))
    (unless
      (valid-export-name? name)
      (return
        (Err
          (str_cat.str-cat
            "invalid archive export name at symbol "
            (string.int->string ordinal)))))
    (exports.push-ref!
      (&mut summary.symbols)
      (Export (string.copy name) ordinal))
    (+= summary.name-bytes size)
    Ok))

(define (member
  [name : String]
  [profile : target.CompilerBackendTarget]
  [object : Object]
  [max-object-bytes : i64]) : ResultMember
  (if (and
    (valid-member-name? (& name))
    (>= max-object-bytes 0)
    (<= (string.string-length (& object.bytes)) max-object-bytes))
    (Ok (Member name profile object))
    (Err (str_cat.str-cat "invalid archive member name or object size: " name))))