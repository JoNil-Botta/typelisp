;; The reader census checks predicate coverage before cfg filtering. Function
;; ownership and call evidence come exclusively from the checked observer.
(import cost)
(import compiler_builtin_ids as builtin)
(import compiler_cfg_core as cfg_core)
(import compiler_intern as intern)
(import compiler_target_cfg_core as target)
(import lex)
(import read as reader)
(import token)
(import table)
(import stdlib.hashmap)
(import (hashmap.hashmap String i64) as index)
(import stdlib.vector)
(import (vector.vector String) as strings)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)

(define (predicate
  [path : (& path str)]
  [form : reader.SpannedSexpr]
  [depth : i64]
  [kinds : (& kinds index.Map)]) : unit
  (cost.charge!)
  (when (> depth 64) (io.panic "proof-ledger: cfg predicate depth"))
  (match (reader.spanned-sexpr-view form)
    [(Sym id _)
      (let
        [name (intern.intern-syntax-id-text id)]
        (io.print
          "predicate\t{}\t{}\t{}\n"
          path
          name
          (cond
            [(target.compiler-target-derived-cfg? (& name)) "target"]
            [(cfg_core.compiler-cfg-builtin? (intern.intern-syntax-id-value id))
              "compiler-implied"]
            [(= (table.lookup kinds (& name)) 1) "production"]
            [(= (table.lookup kinds (& name)) 2) "evidence"]
            [else
              (io.eprint "unclassified cfg {} in {}\n" name path)
              (io.panic "proof-ledger: configuration gap")])))]
    [(List (slice (Sym op _) & rest) _)
      (let
        [name (intern.intern-syntax-id-text op)]
        (unless
          (or
            (string.eq (& name) "any")
            (string.eq (& name) "all")
            (string.eq (& name) "not"))
          (io.panic "proof-ledger: unknown cfg expression"))
        (for [child rest]
          (predicate path (deref child) (+ depth 1) kinds)))]
    [_ (io.panic "proof-ledger: unknown cfg predicate")]))

(define (walk
  [path : (& path str)]
  [form : reader.SpannedSexpr]
  [depth : i64]
  [kinds : (& kinds index.Map)]) : unit
  (cost.charge!)
  (when (> depth 256) (io.panic "proof-ledger: reader depth cap"))
  (match (reader.spanned-sexpr-view form)
    [(List (slice (Sym head _) condition & _) _)
      (when
        (=
          (intern.intern-syntax-id-value head)
          (builtin.compiler-builtin-ctfe "cfg"))
        (predicate path condition 0 kinds))]
    [_ unit])
  (match (reader.spanned-sexpr-view form)
    [(or (List children _) (BracketList children _))
      (for [child children]
        (walk path (deref child) (+ depth 1) kinds))]
    [_ unit]))

(define (main) : i64
  (cost.start! 32768)
  (unless (= (io.arg-count) 3) (io.panic "usage: configs SOURCE MATRIX"))
  (builtin.compiler-builtin-initialize-for-parse!)
  (let
    [path (io.arg 1)]
    [rows (table.lines (io.arg 2))]
    [kinds (index.with-capacity 32)]
    [source (byte_buf.to-string (io.read-file (string.copy (& path))))]
    (unless
      (string.eq (strings.get (& rows) 0 "") "usage\tpredicate")
      (io.panic "proof-ledger: unknown matrix schema"))
    (for [i (iterator.range 1 (strings.len (& rows)))]
      (let
        [line (strings.get (& rows) i "")]
        [fields (table.fields (& line))]
        [usage (strings.get (& fields) 0 "")]
        [name (strings.get (& fields) 1 "")]
        [kind : i64
          (cond
            [(string.eq (& usage) "production") 1]
            [(string.eq (& usage) "evidence") 2]
            [else 0])]
        (when
          (or
            (!= (strings.len (& fields)) 2)
            (= kind 0)
            (string.eq (& name) "")
            (>= (table.lookup (& kinds) (& name)) 0))
          (io.panic "proof-ledger: invalid or duplicate matrix predicate"))
        (index.insert-ref! (&mut kinds) name kind)))
    (match (lex.spanned-result (& source))
      [(Err err)
        (io.eprint "{}\n" (token.source-error-message err))
        1]
      [(Ok tokens)
        (let
          [cur (__tl_make-array i64 1)]
          [mark (reader.sp-node-pool-len)]
          (while (!=
            (reader.peek-spanned-tag (& tokens) (& cur))
            (token.tag-end))
            (match (reader.form-spanned-result (& tokens) (&mut cur))
              [(Err err)
                (io.eprint "{}\n" (token.source-error-message err))
                (return 1)]
              [(Ok form) (walk (& path) form 0 (& kinds))])
            (reader.sp-node-pool-truncate! mark))
          (io.print "source\t{}\n" path)
          (cost.report "configs" (* 48 1048576))
          0)])))