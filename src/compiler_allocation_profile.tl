;; compiler_allocation_profile.tl - Opt-in compiler arena ownership telemetry.
;;
;; Keep the inactive footprint deliberately small: one owner word and one
;; control function. No accounting is added to tl_alloc or the inline bump
;; allocator. Actions are 0=query and 2=snapshot.
;;
;; The compile command that selects `--profile-allocations` owns the session as
;; a one-word value: zero when inactive, otherwise the entry arena handle with
;; its low bit set (arena headers are word aligned, so a zero entry arena stays
;; distinguishable). The job carries the word in its `CompilerProfileState`, so
;; two jobs never share or clobber one active flag or entry arena.
(import stdlib.arena)
(import stdlib.io)
(import stdlib.string)

(defstruct CompilerAllocationProfile
  (word i64))

(define (compiler-allocation-profile-none) : CompilerAllocationProfile
  (CompilerAllocationProfile 0))

(define (compiler-allocation-profile-for-entry-arena [entry-arena : i64]) : CompilerAllocationProfile
  (CompilerAllocationProfile (bit-or entry-arena 1)))

;; Start a session at the current arena and print the row header.
(define (compiler-allocation-profile-start) : CompilerAllocationProfile
  (io.print-error
    "compile-allocation-profile|phase|owner|arena_root|bump_bytes|committed_bytes|reserved_bytes|segments\n")
  (compiler-allocation-profile-for-entry-arena (arena.tl_arena_current)))

(define (compiler-allocation-profile-entry-arena-handle
  [profile : CompilerAllocationProfile]) : i64
  (bit-and profile.word (bit-not 1)))

;; Return the allocator-accounted live payload owned by one arena root. This is
;; the same bump-byte quantity used by `tl_profile_alloc_live`, restricted to a
;; named owner. It walks arena segments, never compiler objects, and allocates
;; no measurement storage. Compile-profile lifetime rows use it even when the
;; opt-in verbose allocation profiler is inactive, and lowering uses it in every
;; build to rotate lowered-IR chunks at a byte budget (#9059), so ordinary and
;; profile builds choose the same chunk boundaries.
(define (compiler-allocation-profile-arena-bump-bytes [arena-handle : i64]) : i64
  (if (= arena-handle 0)
    0
    (let
      [root-candidate : i64
        (unsafe
          (ptr-read (ptr-offset (int->ptr arena-handle : (Ptr i64)) 5)))]
      [root : i64
        (if (= root-candidate 0)
          arena-handle
          root-candidate)]
      [active-candidate : i64
        (unsafe
          (ptr-read (ptr-offset (int->ptr root : (Ptr i64)) 7)))]
      [active : i64
        (if (= active-candidate 0)
          root
          active-candidate)]
      [retired : i64
        (unsafe
          (ptr-read (ptr-offset (int->ptr root : (Ptr i64)) 4)))]
      [used : i64 0]
      [cursor : i64 active]
      (while (not (= cursor 0))
        (+=
          used
          (-
            (unsafe
              (ptr-read (ptr-offset (int->ptr cursor : (Ptr i64)) 2)))
            (unsafe
              (ptr-read (ptr-offset (int->ptr cursor : (Ptr i64)) 1)))))
        (set!
          cursor
          (unsafe
            (ptr-read (ptr-offset (int->ptr cursor : (Ptr i64)) 0)))))
      (set! cursor retired)
      (while (not (= cursor 0))
        (+=
          used
          (-
            (unsafe
              (ptr-read (ptr-offset (int->ptr cursor : (Ptr i64)) 2)))
            (unsafe
              (ptr-read (ptr-offset (int->ptr cursor : (Ptr i64)) 1)))))
        (set!
          cursor
          (unsafe
            (ptr-read (ptr-offset (int->ptr cursor : (Ptr i64)) 4)))))
      used)))

(define (compiler-allocation-profile-control!
  [profile : CompilerAllocationProfile]
  [action : i64]
  [phase : (& phase str)]
  [owner : String]
  [arena-handle : i64]) : i64
  (match action
    [0
      (if (= profile.word 0)
        0
        1)]
    [2
      (if (= profile.word 0)
        0
        (let
          [root-candidate : i64
            (if (= arena-handle 0)
              0
              (unsafe
                (ptr-read (ptr-offset (int->ptr arena-handle : (Ptr i64)) 5))))]
          [root : i64
            (if (= arena-handle 0)
              0
              (if (= root-candidate 0)
                arena-handle
                root-candidate))]
          [active : i64
            (if (= root 0)
              0
              (let
                [current : i64
                  (unsafe
                    (ptr-read (ptr-offset (int->ptr root : (Ptr i64)) 7)))]
                (if (= current 0)
                  root
                  current)))]
          [retired : i64
            (if (= root 0)
              0
              (unsafe
                (ptr-read (ptr-offset (int->ptr root : (Ptr i64)) 4))))]
          [used : i64 0]
          [committed : i64 0]
          [reserved : i64 0]
          [segments : i64 0]
          [cursor : i64 active]
          (while (not (= cursor 0))
            (let
              [segment-used : i64
                (-
                  (unsafe
                    (ptr-read (ptr-offset (int->ptr cursor : (Ptr i64)) 2)))
                  (unsafe
                    (ptr-read (ptr-offset (int->ptr cursor : (Ptr i64)) 1))))]
              [committed-end : i64
                (cfg
                  windows
                  (unsafe
                    (ptr-read (ptr-offset (int->ptr cursor : (Ptr i64)) 8)))
                  (unsafe
                    (ptr-read (ptr-offset (int->ptr cursor : (Ptr i64)) 3))))]
              [segment-committed : i64 (- committed-end cursor)]
              [segment-reserved : i64
                (-
                  (unsafe
                    (ptr-read (ptr-offset (int->ptr cursor : (Ptr i64)) 3)))
                  cursor)]
              (if (> segment-used 0)
                (+= used segment-used)
                unit)
              (if (> segment-committed 0)
                (+= committed segment-committed)
                unit)
              (if (> segment-reserved 0)
                (+= reserved segment-reserved)
                unit)
              (+= segments 1)
              (set!
                cursor
                (unsafe
                  (ptr-read (ptr-offset (int->ptr cursor : (Ptr i64)) 0))))))
          (set! cursor retired)
          (while (not (= cursor 0))
            (let
              [segment-used : i64
                (-
                  (unsafe
                    (ptr-read (ptr-offset (int->ptr cursor : (Ptr i64)) 2)))
                  (unsafe
                    (ptr-read (ptr-offset (int->ptr cursor : (Ptr i64)) 1))))]
              [committed-end : i64
                (cfg
                  windows
                  (unsafe
                    (ptr-read (ptr-offset (int->ptr cursor : (Ptr i64)) 8)))
                  (unsafe
                    (ptr-read (ptr-offset (int->ptr cursor : (Ptr i64)) 3))))]
              [segment-committed : i64 (- committed-end cursor)]
              [segment-reserved : i64
                (-
                  (unsafe
                    (ptr-read (ptr-offset (int->ptr cursor : (Ptr i64)) 3)))
                  cursor)]
              (if (> segment-used 0)
                (+= used segment-used)
                unit)
              (if (> segment-committed 0)
                (+= committed segment-committed)
                unit)
              (if (> segment-reserved 0)
                (+= reserved segment-reserved)
                unit)
              (+= segments 1)
              (set!
                cursor
                (unsafe
                  (ptr-read (ptr-offset (int->ptr cursor : (Ptr i64)) 4))))))
          (with-scratch
            (io.print-error "compile-allocation-profile|")
            (io.print-error phase)
            (io.print-error "|")
            (io.print-error owner)
            (io.print-error "|")
            (io.print-error (string.int->string root))
            (io.print-error "|")
            (io.print-error (string.int->string used))
            (io.print-error "|")
            (io.print-error (string.int->string committed))
            (io.print-error "|")
            (io.print-error (string.int->string reserved))
            (io.print-error "|")
            (io.print-error (string.int->string segments))
            (io.print-error "\n")
            0)))]
    [_ 0]))