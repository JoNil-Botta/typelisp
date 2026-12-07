;; Canonical Git checkout inventory v1. IDs and the encoded stream are byte
;; strings. Producers supply records in Git tree preorder.
(import git_object_core as git)
(import stdlib.byte_buf_core as buffer)
(import stdlib.byte_le)
(import stdlib.hashmap)
(import (hashmap.hashmap String i64) as path_map)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.string_utf8)

(defenum GitInventoryKind
  (Directory)
  (Regular)
  (Executable))

(defstruct GitInventoryEntry
  (kind GitInventoryKind)
  (path String)
  (object-id String)
  (blob-length i64))

(defstruct GitCheckoutInventory
  (format git.GitObjectFormat)
  (commit String)
  (tree String)
  (entries (__tl_dyn-array GitInventoryEntry)))

(defenum ResultGitCheckoutInventory
  (:must-use)
  (Ok GitCheckoutInventory)
  (Err String))

(defenum ResultGitInventoryBytes
  (:must-use)
  (Ok String)
  (Err String))

(define git-inventory-domain : String
  "typelisp-git-checkout-inventory")
(define git-inventory-schema : i64
  1)
(define git-inventory-max-i64 : i64
  9223372036854775807)

(define (git-inventory-format-tag [format : (& git.GitObjectFormat)])
  (:cold) : i64
  (match format
    [(Sha1) 1]
    [(Sha256) 2]))

(define (git-inventory-kind-tag [kind : (& GitInventoryKind)])
  (:cold) : i64
  (match kind
    [(Directory) 1]
    [(Regular) 2]
    [(Executable) 3]))

(define (git-inventory-file-id
  [inventory : (& owner GitCheckoutInventory)]
  [path : (& str)])
  (:cold) : String
  (for [i (iterator.range 0 (array-length inventory.entries))]
    (let
      [entry : (& owner GitInventoryEntry) (& (array-ref inventory.entries i))]
      (when
        (string.eq (& entry.path) path)
        (return
          (match (& entry.kind)
            [(Directory) ""]
            [(or (Regular) (Executable)) (string.copy (& entry.object-id))])))))
  "")

(define (git-inventory-path-valid? [path : (& str)])
  (:cold) : bool
  (let
    [size : i64 (string.string-length path)]
    [start : i64 0]
    (when (or (= size 0) (> size 4294967295)) (return false))
    (for [i (iterator.range 0 (+ size 1))]
      (when
        (or (= i size) (= (git.git-object-byte path i) 47))
        (when (= i start) (return false))
        (let
          [count : i64 (- i start)]
          (when
            (and
              (= (git.git-object-byte path start) 46)
              (or
                (= count 1)
                (and (= count 2) (= (git.git-object-byte path (+ start 1)) 46))))
            (return false)))
        (set! start (+ i 1)))
      (when (and (< i size) (= (git.git-object-byte path i) 0)) (return false)))
    (match (string_utf8.validate path)
      [(Valid) true]
      [_ false])))

(define (git-inventory-header-size [width : i64])
  (:cold) : i64
  (+ 59 (* 2 width)))

(define (git-inventory-path-parent-length [path : (& str)])
  (:cold) : i64
  (let
    [index : i64 (- (string.string-length path) 1)]
    (while (and (>= index 0) (!= (git.git-object-byte path index) 47))
      (-= index 1))
    index))

(define (git-inventory-preorder?
  [inventory : (& inventory GitCheckoutInventory)])
  (:cold) : bool
  (let
    [count : i64 (array-length inventory.entries)]
    [parents : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    [siblings : (__tl_dyn-array i64) (__tl_make-array i64 (+ count 1))]
    [seen : path_map.Map (path_map.with-capacity count)]
    [depth : i64 0]
    (for [i (iterator.range 0 count)]
      (let
        [entry : (& inventory GitInventoryEntry)
          (& (array-ref inventory.entries i))]
        [parent-length : i64 (git-inventory-path-parent-length (& entry.path))]
        [directory : bool (= (git-inventory-kind-tag (& entry.kind)) 1)]
        (while (and
          (> depth 0)
          (!=
            (string.string-length
              (&
                (array-ref inventory.entries (array-ref parents (- depth 1))).path))
            parent-length))
          (-= depth 1))
        (when
          (if (= depth 0)
            (>= parent-length 0)
            (not
              (string.is-string-prefix-at
                (& entry.path)
                (&
                  (array-ref inventory.entries (array-ref parents (- depth 1))).path)
                0)))
          (return false))
        (let
          [index : i64 (array-ref siblings depth)]
          (when
            (> index 0)
            (let
              [prior : (& inventory GitInventoryEntry)
                (& (array-ref inventory.entries (- index 1)))]
              (when
                (>=
                  (git.git-object-tree-name-compare
                    (& prior.path)
                    (= (git-inventory-kind-tag (& prior.kind)) 1)
                    (& entry.path)
                    directory)
                  0)
                (return false)))))
        (when
          (path_map.contains-borrowed? (& seen) (& entry.path))
          (return false))
        (path_map.insert-ref! (&mut seen) (string.copy (& entry.path)) 1)
        (set! (array-ref siblings depth) (+ i 1))
        (when
          directory
          (set! (array-ref parents depth) i)
          (+= depth 1)
          (set! (array-ref siblings depth) 0))))
    true))

;; Width and path size have already been checked by the producer.
(define (git-inventory-record-size
  [width : i64]
  [path-size : i64]
  [directory : bool]) : i64
  (+
    (+ 5 width)
    (+
      path-size
      (if directory
        0
        8))))

(define (git-inventory-entry-size [entry : (& GitInventoryEntry)] [width : i64])
  (:cold) : i64
  (let
    [tag : i64 (git-inventory-kind-tag (& entry.kind))]
    (if (and
      (= (string.string-length (& entry.object-id)) width)
      (git-inventory-path-valid? (& entry.path))
      (>= entry.blob-length 0)
      (or (!= tag 1) (= entry.blob-length 0)))
      (git-inventory-record-size
        width
        (string.string-length (& entry.path))
        (= tag 1))
      -1)))

(define (git-inventory-write-bytes!
  [out : (&mut buffer.ByteBufBuilder)]
  [value : (& str)]) : unit
  (for [i (iterator.range 0 (string.string-length value))]
    (buffer.byte-buf-builder-push out (cast (git.git-object-byte value i) : u8))))

;; Both producers preflight the complete stream before writing the header.
(define (git-inventory-write-header!
  [out : (&mut buffer.ByteBufBuilder)]
  [format : (& git.GitObjectFormat)]
  [commit : (& str)]
  [root : (& str)]
  [count : i64]
  [aggregate : i64]) : unit
  (byte_le.push-u32! out (string.string-length (& git-inventory-domain)))
  (git-inventory-write-bytes! out (& git-inventory-domain))
  (byte_le.push-u32! out git-inventory-schema)
  (buffer.byte-buf-builder-push
    out
    (cast (git-inventory-format-tag format) : u8))
  (buffer.byte-buf-builder-push out (cast (string.string-length commit) : u8))
  (byte_le.push-u16! out 0)
  (git-inventory-write-bytes! out commit)
  (git-inventory-write-bytes! out root)
  (byte_le.push-u64! out count)
  (byte_le.push-u64! out aggregate))

(define (git-inventory-write-record!
  [out : (&mut buffer.ByteBufBuilder)]
  [kind : (& GitInventoryKind)]
  [path : (& str)]
  [id : (& str)]
  [length : i64]) : unit
  (let
    [tag : i64 (git-inventory-kind-tag kind)]
    (buffer.byte-buf-builder-push out (cast tag : u8))
    (byte_le.push-u32! out (string.string-length path))
    (git-inventory-write-bytes! out path)
    (git-inventory-write-bytes! out id)
    (when (!= tag 1) (byte_le.push-u64! out length))))

(define (git-inventory-encode [inventory : (& inventory GitCheckoutInventory)])
  (:cold) : ResultGitInventoryBytes
  (let
    [width : i64
      (if (= (git-inventory-format-tag (& inventory.format)) 1)
        20
        32)]
    [count : i64 (array-length inventory.entries)]
    [size : i64 (git-inventory-header-size width)]
    [aggregate : i64 0]
    (when
      (or
        (!= (string.string-length (& inventory.commit)) width)
        (!= (string.string-length (& inventory.tree)) width))
      (return (Err "inventory: invalid header ID width")))
    (for [i (iterator.range 0 count)]
      (let
        [entry : (& inventory GitInventoryEntry)
          (& (array-ref inventory.entries i))]
        [record-size : i64 (git-inventory-entry-size entry width)]
        (when
          (or
            (< record-size 0)
            (> record-size (- git-inventory-max-i64 size))
            (> entry.blob-length (- git-inventory-max-i64 aggregate)))
          (return (Err "inventory: invalid record or overflowing inventory")))
        (+= size record-size)
        (+= aggregate entry.blob-length)))
    (unless
      (git-inventory-preorder? inventory)
      (return (Err "inventory: records are not in Git tree preorder")))
    (let
      [out : buffer.ByteBufBuilder (buffer.byte-buf-builder-with-capacity size)]
      (git-inventory-write-header!
        (&mut out)
        (& inventory.format)
        (& inventory.commit)
        (& inventory.tree)
        count
        aggregate)
      (for [i (iterator.range 0 count)]
        (let
          [row : (& inventory GitInventoryEntry)
            (& (array-ref inventory.entries i))]
          (git-inventory-write-record!
            (&mut out)
            (& row.kind)
            (& row.path)
            (& row.object-id)
            row.blob-length)))
      (Ok (buffer.byte-buf-builder-finish-string (& out))))))

;; Use the same little-endian byte order as the builder, reading from a byte
;; string once the caller has checked the complete field's bounds.
(define (git-inventory-read-le [input : (& str)] [offset : i64] [width : i64])
  (:cold) : i64
  (let
    [value : i64 0]
    (for [i (iterator.range 0 width)]
      (set!
        value
        (bit-or value (shl (git.git-object-byte input (+ offset i)) (* 8 i)))))
    value))

(define (git-inventory-decode [input : (& str)])
  (:cold) : ResultGitCheckoutInventory
  (let
    [size : i64 (string.string-length input)]
    (when
      (or
        (< size (git-inventory-header-size 20))
        (!= (git-inventory-read-le input 0 4) 31)
        (not
          (string.eq
            (string.substring input 4 31)
            (string.copy (& git-inventory-domain))))
        (!= (git-inventory-read-le input 35 4) git-inventory-schema)
        (!= (git-inventory-read-le input 41 2) 0))
      (return (Err "inventory: invalid v1 header")))
    (let
      [tag : i64 (git.git-object-byte input 39)]
      [width : i64 (git.git-object-byte input 40)]
      (when
        (not (or (and (= tag 1) (= width 20)) (and (= tag 2) (= width 32))))
        (return (Err "inventory: invalid object format or width")))
      (let
        [cursor : i64 (git-inventory-header-size width)]
        (when (< size cursor) (return (Err "inventory: truncated header")))
        (let
          [format : git.GitObjectFormat
            (if (= tag 1)
              (Sha1)
              (Sha256))]
          [commit : String (string.substring input 43 width)]
          [tree : String (string.substring input (+ 43 width) width)]
          [count : i64 (git-inventory-read-le input (- cursor 16) 8)]
          [aggregate : i64 (git-inventory-read-le input (- cursor 8) 8)]
          [observed : i64 0]
          (when
            (or
              (< aggregate 0)
              (< count 0)
              (> count (/ (- size cursor) (+ 6 width))))
            (return (Err "inventory: invalid counts")))
          (let
            [entries : (__tl_dyn-array GitInventoryEntry)
              (__tl_make-array GitInventoryEntry count)]
            (for [i (iterator.range 0 count)]
              (when
                (< (- size cursor) 5)
                (return (Err "inventory: truncated record")))
              (let
                [kind : i64 (git.git-object-byte input cursor)]
                [path-size : i64 (git-inventory-read-le input (+ cursor 1) 4)]
                [tail : i64
                  (if (= kind 1)
                    0
                    8)]
                (+= cursor 5)
                (when
                  (or
                    (< kind 1)
                    (> kind 3)
                    (> (+ path-size (+ width tail)) (- size cursor)))
                  (return (Err "inventory: invalid record framing")))
                (let
                  [path : String (string.substring input cursor path-size)]
                  [id : String
                    (string.substring input (+ cursor path-size) width)]
                  [blob-length : i64
                    (if (= kind 1)
                      0
                      (git-inventory-read-le
                        input
                        (+ cursor (+ path-size width))
                        8))]
                  (when
                    (or
                      (not (git-inventory-path-valid? (& path)))
                      (< blob-length 0)
                      (> blob-length (- aggregate observed)))
                    (return
                      (Err "inventory: invalid record path or blob length")))
                  (+= observed blob-length)
                  (+= cursor (+ path-size (+ width tail)))
                  (set!
                    (array-ref entries i)
                    (GitInventoryEntry
                      (cond
                        [(= kind 1) (Directory)]
                        [(= kind 2) (Regular)]
                        [else (Executable)])
                      path
                      id
                      blob-length)))))
            (if (and (= cursor size) (= observed aggregate))
              (let
                [inventory : GitCheckoutInventory
                  (GitCheckoutInventory format commit tree entries)]
                (if (git-inventory-preorder? (& inventory))
                  (Ok inventory)
                  (Err "inventory: records are not in Git tree preorder")))
              (Err "inventory: expected exact EOF and blob byte count"))))))))