;; Export facts captured before the object writer retires its symbol inventory.
(import compiler_object as obj)
(import compiler_backend_state as target)
(import stdlib.clone)
(import stdlib.hashmap)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.vector)
(import (hashmap.hashmap String i64) as ordinals)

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
  (Ok Object)
  (Err String))

(defstruct Member
  (name String)
  (target target.CompilerBackendTarget)
  (object Object))

(clone.gen-clone Member)

(defenum ResultMember
  (Ok Member)
  (Err String))

(clone.gen-clone ResultMember)

(defenum ResultSummary
  (Ok ExportSummary)
  (Err String))

(defenum ResultExport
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
    (unless
      (valid-export-name? name)
      (return
        (Err
          (str_cat.str-cat
            "invalid archive export name at symbol "
            (string.int->string ordinal)))))
    (when
      (or
        (>= summary.symbols.len max-symbols)
        (> size (- max-name-bytes summary.name-bytes)))
      (return (Err "archive export summary exceeds resource limits")))
    (exports.push-ref!
      (&mut summary.symbols)
      (Export (string.copy name) ordinal))
    (+= summary.name-bytes size)
    Ok))

(define (summarize [image : (& obj.CompilerObjectImage)]) : ResultSummary
  (let
    [count image.symbols.len]
    (unless
      (and
        (>= count 0)
        (<= count max-symbols)
        (<= count (array-length image.symbols.slots)))
      (return (Err "archive image exceeds symbol row limit")))
    (let
      [summary (empty-summary)]
      [seen (ordinals.new)]
      (for [i (iterator.range 0 count)]
        (match (& (array-ref image.symbols.slots i))
          [(obj.CompilerObjectSymbol.Symbol name binding kind section)
            (let
              [section-only?
                (match kind
                  [(Section) true]
                  [_ false])]
              [defined?
                (match section
                  [(Some _) true]
                  [(No) false])]
              [valid?
                (match binding
                  [(Local) defined?]
                  [(Extern) (and (not defined?) (not section-only?))]
                  [(Export)
                    (when
                      (and defined? (not section-only?))
                      (let
                        [first
                          (ordinals.lookup-value-or
                            (ordinals.get-borrowed (& seen) name)
                            -1)]
                        (when
                          (>= first 0)
                          (return
                            (Err
                              (str_cat.str-cat
                                "duplicate archive export "
                                (string.copy name)
                                " at symbols "
                                (string.int->string first)
                                " and "
                                (string.int->string i)))))
                        (try (record-export! (&mut summary) name i))
                        (ordinals.insert-ref! (&mut seen) (string.copy name) i)))
                    (and defined? (not section-only?))])]
              (unless
                valid?
                (return
                  (Err
                    (str_cat.str-cat
                      "invalid archive symbol "
                      (string.copy name)
                      " at ordinal "
                      (string.int->string i))))))]))
      (Ok summary))))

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