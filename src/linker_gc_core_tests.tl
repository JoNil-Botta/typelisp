;; Synthetic graphs for the typed linker GC core: every root and edge kind,
;; dead owners, duplicates, order permutation, deep and cyclic graphs, the
;; GC-disabled plan, invalid associations, and the ELF retention root.
(import linker_gc_core as gc)
(import linker_elf_static_input as elf-input)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.test)

(define (ok? [status : gc.Status]) : bool
  (match status
    [(Ok) true]
    [(Err _) false]))

(define (mark! [c : (&mut gc.Core)]) : gc.Status
  (try (gc.validate! c))
  (unless (gc.enabled? c) (gc.retain-all! c))
  (try (gc.flush-roots! c))
  (try (gc.drain! c))
  (gc.finish! c))

(define (nodes! [c : (&mut gc.Core)] [n : i64] [kind : i64]) : i64
  (let
    [first : i64 (gc.count c)]
    (for [i (iterator.range 0 n)]
      (gc.add-node! c kind i))
    first))

(define (edge! [c : (&mut gc.Core)] [a : i64] [b : i64] [e : gc.Edge]) : unit
  (test.assert-true (ok? (gc.add-edge! c a b e)) "edge admitted"))

(define (assert-node
  [c : (& gc.Core)]
  [node : i64]
  [outcome : i64]
  [reason : i64]
  [witness : i64]
  [message : String]) : unit
  (test.assert-i64-eq (gc.outcome c node) outcome (string.copy (& message)))
  (test.assert-i64-eq (gc.reason c node) reason (string.copy (& message)))
  (test.assert-i64-eq (gc.witness c node) witness message))

(define (root-case [root : gc.Root] [id : i64]) : unit
  (let
    [c : gc.Core (gc.new)]
    [base : i64 (nodes! (&mut c) 3 gc.section)]
    (gc.add-root! (&mut c) base root)
    (edge! (&mut c) base (+ base 1) (gc.Relocation))
    (test.assert-true (ok? (mark! (&mut c))) "root marks")
    (test.assert-i64-eq (gc.root-id root) id "stable root ID")
    (assert-node (& c) base gc.live id -1 "root is live with its reason")
    (assert-node (& c) (+ base 1) gc.live 16 base "root retains its target")
    (assert-node (& c) (+ base 2) gc.unreached 0 -1 "unrooted stays dead")))

(define (assert-roots) : unit
  (root-case (gc.Entry) 1)
  (root-case (gc.Forced) 2)
  (root-case (gc.Exported) 3)
  (root-case (gc.InitArray) 4)
  (root-case (gc.Tls) 5)
  (root-case (gc.TlsCallback) 6)
  (root-case (gc.TargetRuntime) 7)
  (root-case (gc.RetainAll) 8)
  (root-case (gc.Retain) 9))

;; SHF_GNU_RETAIN roots ordinary sections of a selected input only.
(define (assert-retain-roots) : unit
  (let
    [retain : u64 (cast 2097152 : u64)]
    [plain : u64 (cast 6 : u64)]
    (test.assert-true
      (elf-input.retain-root? (bit-or retain plain) elf-input.code)
      "retained code is a root")
    (test.assert-true
      (elf-input.retain-root? retain elf-input.data)
      "retained data is a root")
    (test.assert-false
      (elf-input.retain-root? plain elf-input.code)
      "unflagged code is no root")
    (test.assert-false
      (elf-input.retain-root? retain 0)
      "losing or non-allocated section is no root")
    (test.assert-false
      (elf-input.retain-root? retain elf-input.discarded-code)
      "losing code is no root")
    (test.assert-false
      (elf-input.retain-root? retain elf-input.unwind)
      "frame table is no root")
    (test.assert-false
      (elf-input.retain-root? retain elf-input.abort-rows)
      "associated rows are no root")))

;; A live source retains the dependent; a dead source retains nothing.
(define (edge-case [edge : gc.Edge] [id : i64] [kind : i64]) : unit
  (let
    [c : gc.Core (gc.new)]
    [live-owner : i64 (gc.add-node! (&mut c) gc.section 0)]
    [kept : i64 (gc.add-node! (&mut c) kind 1)]
    [dead-owner : i64 (gc.add-node! (&mut c) gc.section 2)]
    [dropped : i64 (gc.add-node! (&mut c) kind 3)]
    [expected : i64
      (if (= kind gc.metadata)
        gc.retained
        gc.live)]
    (gc.add-root! (&mut c) live-owner (gc.Entry))
    (edge! (&mut c) live-owner kept edge)
    (edge! (&mut c) dead-owner dropped edge)
    (test.assert-true (ok? (mark! (&mut c))) "edge marks")
    (test.assert-i64-eq (gc.edge-id edge) id "stable edge ID")
    (assert-node (& c) kept expected id live-owner "live source retains")
    (assert-node (& c) dropped gc.unreached 0 -1 "dead source drops")
    (let
      [s : gc.Summary (gc.summary (& c) 0 0)]
      (test.assert-i64-eq s.edges-live 1 "one live edge")
      (test.assert-i64-eq s.edges-dead 1 "one dead edge"))))

(define (assert-edges) : unit
  (edge-case (gc.Relocation) 16 gc.section)
  (edge-case (gc.GroupMember) 17 gc.section)
  (edge-case (gc.Associative) 18 gc.section)
  (edge-case (gc.UnwindFde) 19 gc.record)
  (edge-case (gc.UnwindCie) 20 gc.record)
  (edge-case (gc.DebugDependency) 21 gc.metadata))

;; .pdata/.xdata follow their owner; an FDE keeps its CIE only while live;
;; unwind and debug metadata never retain the code they describe.
(define (assert-owned-children) : unit
  (let
    [c : gc.Core (gc.new)]
    [code : i64 (nodes! (&mut c) 2 gc.section)]
    [unwind : i64 (nodes! (&mut c) 4 gc.section)]
    [cies : i64 (nodes! (&mut c) 2 gc.record)]
    [fdes : i64 (nodes! (&mut c) 2 gc.record)]
    [debug : i64 (nodes! (&mut c) 2 gc.metadata)]
    (gc.add-root! (&mut c) code (gc.Entry))
    (for [i (iterator.range 0 2)]
      (edge! (&mut c) (+ code i) (+ unwind (* 2 i)) (gc.Associative))
      (edge! (&mut c) (+ code i) (+ unwind (+ (* 2 i) 1)) (gc.Associative))
      (edge! (&mut c) (+ code i) (+ fdes i) (gc.UnwindFde))
      (edge! (&mut c) (+ code i) (+ debug i) (gc.DebugDependency)))
    (edge! (&mut c) fdes cies (gc.UnwindCie))
    (edge! (&mut c) (+ fdes 1) cies (gc.UnwindCie))
    (edge! (&mut c) (+ fdes 1) (+ cies 1) (gc.UnwindCie))
    ;; A malformed back edge from metadata must not root code.
    (edge! (&mut c) debug (+ code 1) (gc.Relocation))
    (test.assert-true (ok? (mark! (&mut c))) "owned children mark")
    (test.assert-true (gc.live? (& c) unwind) "live owner keeps .pdata")
    (test.assert-true (gc.live? (& c) (+ unwind 1)) "live owner keeps .xdata")
    (test.assert-false (gc.live? (& c) (+ unwind 2)) "dead owner drops .pdata")
    (test.assert-false (gc.live? (& c) (+ unwind 3)) "dead owner drops .xdata")
    (test.assert-true (gc.live? (& c) fdes) "live owner keeps its FDE")
    (test.assert-false (gc.live? (& c) (+ fdes 1)) "dead owner drops its FDE")
    (assert-node (& c) cies gc.live 20 fdes "live FDE keeps its CIE")
    (test.assert-false (gc.live? (& c) (+ cies 1)) "CIE of dead FDEs drops")
    (assert-node (& c) debug gc.retained 21 code "debug follows its owner")
    (test.assert-i64-eq
      (gc.outcome (& c) (+ debug 1))
      gc.unreached
      "dead debug")
    (test.assert-false (gc.live? (& c) (+ code 1)) "metadata roots no code")))

(define (ledger [c : (& gc.Core)]) : i64
  (let
    [hash : i64 7]
    (for [i (iterator.range 0 (gc.count c))]
      (set! hash (+ (* hash 31) (gc.outcome c i)))
      (set! hash (+ (* hash 31) (gc.reason c i)))
      (set! hash (+ (* hash 31) (gc.witness c i))))
    hash))

;; Diamond with competing witnesses and several root kinds.
(define (permuted [order : i64] [duplicates : bool]) : gc.Core
  (let
    [c : gc.Core (gc.new)]
    [base : i64 (nodes! (&mut c) 8 gc.section)]
    [count : i64
      (if duplicates
        2
        1)]
    [from : (Array i64 9) (array 0 0 1 2 3 4 5 6 6)]
    [to : (Array i64 9) (array 1 2 3 3 4 5 6 7 1)]
    [kinds : (Array i64 9) (array 0 1 0 2 0 1 0 2 0)]
    (for [k (iterator.range 0 count)]
      (if (= order 0)
        (begin
          (gc.add-root! (&mut c) base (gc.Entry))
          (gc.add-root! (&mut c) (+ base 5) (gc.Forced)))
        (begin
          (gc.add-root! (&mut c) (+ base 5) (gc.Forced))
          (gc.add-root! (&mut c) base (gc.Entry))))
      (for [j (iterator.range 0 9)]
        (let
          [i : i64
            (if (= order 0)
              j
              (- 8 j))]
          [edge : gc.Edge
            (cond
              [(= (array-ref kinds i) 0) (gc.Relocation)]
              [(= (array-ref kinds i) 1) (gc.GroupMember)]
              [else (gc.Associative)])]
          (edge!
            (&mut c)
            (+ base (array-ref from i))
            (+ base (array-ref to i))
            edge))))
    (test.assert-true (ok? (mark! (&mut c))) "permuted graph marks")
    c))

(define (assert-determinism) : unit
  (let
    [a : gc.Core (permuted 0 false)]
    [b : gc.Core (permuted 1 false)]
    [d : gc.Core (permuted 1 true)]
    [sa : gc.Summary (gc.summary (& a) 0 0)]
    [sd : gc.Summary (gc.summary (& d) 0 0)]
    (test.assert-i64-eq (ledger (& a)) (ledger (& b)) "order permutation")
    (test.assert-i64-eq
      (ledger (& a))
      (ledger (& d))
      "duplicate edges and roots")
    (test.assert-i64-eq sa.edges-live sd.edges-live "duplicate edge count")
    (test.assert-i64-eq
      sa.sections-live
      sd.sections-live
      "duplicate node count")
    (test.assert-i64-eq sa.sections-live 8 "diamond is live")
    ;; Node 3 is reached from 1 (relocation) and 2 (group) at the same depth.
    (assert-node (& a) 3 gc.live 16 1 "smallest reason wins")
    (assert-node (& a) 6 gc.live 16 5 "shallowest predecessor wins")))

(define (assert-deep-and-cyclic) : unit
  (let
    [c : gc.Core (gc.new)]
    [n : i64 200000]
    [base : i64 (nodes! (&mut c) n gc.section)]
    (for [i (iterator.range 1 n)]
      (edge! (&mut c) (+ base (- i 1)) (+ base i) (gc.Relocation)))
    (edge! (&mut c) (+ base (- n 1)) base (gc.Relocation))
    (gc.add-root! (&mut c) (+ base 1) (gc.Entry))
    (test.assert-true (ok? (mark! (&mut c))) "deep cycle marks")
    (let
      [s : gc.Summary (gc.summary (& c) 0 0)]
      (test.assert-i64-eq s.sections-live n "every node is live")
      (test.assert-i64-eq s.edges-live n "every edge is live"))
    (assert-node (& c) base gc.live 16 (+ base (- n 1)) "cycle closes")
    (assert-node (& c) (+ base 7) gc.live 16 (+ base 6) "chain witness")))

;; GC-disabled links still produce a complete plan: every admissible section
;; is a root, discards stay dead, and records and metadata follow owners.
(define (assert-disabled) : unit
  (let
    [c : gc.Core (gc.new)]
    [base : i64 (nodes! (&mut c) 3 gc.section)]
    [debug : i64 (nodes! (&mut c) 2 gc.metadata)]
    [cie : i64 (gc.add-node! (&mut c) gc.record 5)]
    [fdes : i64 (nodes! (&mut c) 2 gc.record)]
    (gc.set-enabled! (&mut c) false)
    (gc.discard! (&mut c) (+ base 2) (gc.ComdatLoser))
    (gc.add-root! (&mut c) base (gc.Entry))
    (edge! (&mut c) base (+ base 1) (gc.Relocation))
    (edge! (&mut c) (+ base 1) debug (gc.DebugDependency))
    (edge! (&mut c) (+ base 2) (+ debug 1) (gc.DebugDependency))
    (edge! (&mut c) (+ base 1) fdes (gc.UnwindFde))
    (edge! (&mut c) (+ base 2) (+ fdes 1) (gc.UnwindFde))
    (edge! (&mut c) fdes cie (gc.UnwindCie))
    (edge! (&mut c) (+ fdes 1) cie (gc.UnwindCie))
    (test.assert-true (ok? (mark! (&mut c))) "disabled GC marks")
    (assert-node (& c) base gc.live 1 -1 "entry keeps its reason")
    (assert-node (& c) (+ base 1) gc.live 8 -1 "retained without GC")
    (assert-node (& c) (+ base 2) gc.discarded 33 -1 "discard stays dead")
    (assert-node (& c) debug gc.retained 21 (+ base 1) "metadata follows owner")
    (assert-node (& c) (+ debug 1) gc.unreached 0 -1 "loser metadata dead")
    (assert-node (& c) fdes gc.live 19 (+ base 1) "FDE follows owner")
    (assert-node (& c) (+ fdes 1) gc.unreached 0 -1 "orphan FDE stays dead")
    (assert-node (& c) cie gc.live 20 fdes "CIE follows its FDE")
    (let
      [s : gc.Summary (gc.summary (& c) 0 0)]
      (test.assert-i64-eq s.sections-live 3 "disabled live count")
      (test.assert-i64-eq s.sections-dead 2 "disabled dead count")))
  ;; Roots flushed once per extraction offer each node once; later nodes
  ;; are offered at the next flush.
  (let
    [c : gc.Core (gc.new)]
    [first : i64 (nodes! (&mut c) 2 gc.section)]
    (gc.set-enabled! (&mut c) false)
    (gc.retain-all! (&mut c))
    (test.assert-true (ok? (gc.flush-roots! (&mut c))) "first flush")
    (gc.retain-all! (&mut c))
    (test.assert-true (ok? (gc.flush-roots! (&mut c))) "empty flush")
    (let
      [late : i64 (nodes! (&mut c) 2 gc.section)]
      (gc.discard! (&mut c) (+ late 1) (gc.GroupLoser))
      (test.assert-true (ok? (mark! (&mut c))) "late nodes mark")
      (assert-node (& c) first gc.live 8 -1 "early node retained")
      (assert-node (& c) late gc.live 8 -1 "late node retained")
      (assert-node (& c) (+ late 1) gc.discarded 32 -1 "late discard dead")
      (test.assert-i64-eq (gc.count (& c)) 4 "no duplicate nodes"))))

(define (assert-invalid) : unit
  (let
    [c : gc.Core (gc.new)]
    [base : i64 (nodes! (&mut c) 4 gc.section)]
    (test.assert-false
      (ok? (gc.add-edge! (&mut c) base base (gc.Associative)))
      "self association fails")
    (edge! (&mut c) base (+ base 1) (gc.Associative))
    (test.assert-false
      (ok? (gc.add-edge! (&mut c) (+ base 2) (+ base 1) (gc.Associative)))
      "second owner fails")
    (edge! (&mut c) (+ base 1) (+ base 2) (gc.Associative))
    (edge! (&mut c) (+ base 2) base (gc.Associative))
    (test.assert-false (ok? (gc.validate! (&mut c))) "cyclic owners fail"))
  (let
    [c : gc.Core (gc.new)]
    [base : i64 (nodes! (&mut c) 2 gc.section)]
    (gc.discard! (&mut c) (+ base 1) (gc.ComdatLoser))
    (gc.add-root! (&mut c) base (gc.Entry))
    (edge! (&mut c) base (+ base 1) (gc.Relocation))
    (test.assert-false (ok? (mark! (&mut c))) "discarded node cannot re-enter"))
  (let
    [c : gc.Core (gc.new)]
    [code : i64 (gc.add-node! (&mut c) gc.section 0)]
    [debug : i64 (gc.add-node! (&mut c) gc.metadata 1)]
    (gc.add-root! (&mut c) code (gc.Entry))
    (edge! (&mut c) code debug (gc.Relocation))
    (test.assert-false (ok? (mark! (&mut c))) "metadata cannot enter the image"))
  (let
    [c : gc.Core (gc.new)]
    [code : i64 (gc.add-node! (&mut c) gc.section 0)]
    [debug : i64 (gc.add-node! (&mut c) gc.metadata 1)]
    (gc.add-root! (&mut c) code (gc.Entry))
    (edge! (&mut c) code debug (gc.Associative))
    (test.assert-false (ok? (mark! (&mut c))) "metadata is no associate"))
  (let
    [c : gc.Core (gc.new)]
    [code : i64 (gc.add-node! (&mut c) gc.section 0)]
    [debug : i64 (gc.add-node! (&mut c) gc.metadata 1)]
    (gc.add-root! (&mut c) code (gc.Entry))
    (edge! (&mut c) code debug (gc.GroupMember))
    (test.assert-false (ok? (mark! (&mut c))) "metadata is no group member"))
  (let
    [c : gc.Core (gc.new)]
    [base : i64 (nodes! (&mut c) 2 gc.section)]
    (gc.add-root! (&mut c) base (gc.Entry))
    (test.assert-true (ok? (mark! (&mut c))) "finished")
    (test.assert-false
      (ok? (gc.add-edge! (&mut c) base (+ base 1) (gc.Relocation)))
      "ledger is frozen")
    (let
      [late : i64 (gc.add-node! (&mut c) gc.section 9)]
      (gc.add-synthetic! (&mut c) late (gc.TargetRuntime))
      (assert-node (& c) late gc.live 7 -1 "synthetic output is live"))))

(define (main) : i64
  (assert-roots)
  (assert-retain-roots)
  (assert-edges)
  (assert-owned-children)
  (assert-determinism)
  (assert-deep-and-cyclic)
  (assert-disabled)
  (assert-invalid)
  42)