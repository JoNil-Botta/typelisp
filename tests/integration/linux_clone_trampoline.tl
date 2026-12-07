;; Direct Linux integration test for the register-only `tl_linux_clone`
;; trampoline: non-capturing closure, capturing closure across parent frame
;; teardown/clobber, 16-byte child stack alignment, parent futex join via
;; CLONE_CHILD_CLEARTID, fail-closed child return exit, and `-errno` failures.
(unsafe
  (extern (tl-thread-init) : unit (:symbol "tl_thread_init")))

(unsafe
  (extern (tl-linux-clone
    [flags : i64]
    [child-stack : i64]
    [control : i64]
    [child-closure : (-> i64 i64)]) : i64 (:symbol "tl_linux_clone")))

;; CLONE_VM | CLONE_FS | CLONE_FILES | CLONE_SIGHAND | CLONE_THREAD |
;; CLONE_SYSVSEM | CLONE_CHILD_CLEARTID
(define linux-clone-flags : i64
  2428672)

;; CLONE_THREAD without CLONE_SIGHAND always fails with -EINVAL (-22).
(define linux-clone-invalid-flags : i64
  65536)
(define child-stack-size : i64
  65536)

;; Control page layout (all 8-byte aligned after the 4-byte ctid + 4-byte gate):
;;   +0  : i32 clear-tid (initialized to 1 by parent; kernel clears to 0 + wakes futex on exit)
;;   +4  : i32 gate (parent sets to 1 after clobbering its stack; child waits when gate-mode != 0)
;;   +8  : i64 result
;;   +16 : i64 child stack sample address
;;   +24 : i64 stack low bound
;;   +32 : i64 stack high bound
;;   +40 : i64 wait-for-gate flag (0 = run immediately, 1 = wait on +4)
(define (read-i32 [addr : i64]) : i32
  (unsafe
    (atomic-load (int->ptr (cast addr : u64) : (Ptr i32)))))

(define (write-i32! [addr : i64] [value : i32]) : unit
  (unsafe
    (atomic-store! (int->ptr (cast addr : u64) : (MutPtr i32)) value)))

(define (read-i64 [addr : i64]) : i64
  (unsafe
    (atomic-load (int->ptr (cast addr : u64) : (Ptr i64)))))

(define (write-i64! [addr : i64] [value : i64]) : unit
  (unsafe
    (atomic-store! (int->ptr (cast addr : u64) : (MutPtr i64)) value)))

(define (mmap-anon [size : i64]) : i64
  (unsafe
    (syscall 9 0 size 3 0x22 -1 0)))

(define (munmap-anon [addr : i64] [size : i64]) : i64
  (unsafe
    (syscall 11 addr size)))

(define (futex-wait-i32 [addr : i64] [expected : i32]) : unit
  (while (= (read-i32 addr) expected)
    (begin
      (unsafe
        (syscall 202 addr 0 (cast expected : i64) 0 0 0))
      unit)))

(define (futex-wake-all [addr : i64]) : unit
  (unsafe
    (syscall 202 addr 1 2147483647 0 0 0))
  unit)

(define (reset-control!
  [control : i64]
  [stack-low : i64]
  [stack-high : i64]
  [wait-gate : i64]) : unit
  (write-i32! control (cast 1 : i32))
  (write-i32! (+ control 4) (cast 0 : i32))
  (write-i64! (+ control 8) 0)
  (write-i64! (+ control 16) 0)
  (write-i64! (+ control 24) stack-low)
  (write-i64! (+ control 32) stack-high)
  (write-i64! (+ control 40) wait-gate))

(define (sample-stack-addr [seed : i64]) : i64
  (let
    [slot : i64 seed]
    (unsafe
      (cast (ptr->int (ptr-addr-of slot)) : i64))))

;; Non-capturing child function (closure env_ptr == 0).
;; Exercises tl_thread_init, child-stack allocation via __tl_make-array, stack
;; sample capture, and normal return through the trampoline's SYS_exit(0) path.
(define (non-capturing-child [control : i64]) : i64
  (unsafe
    (tl-thread-init))
  (let
    [sp : i64 (sample-stack-addr 11)]
    [low : i64 (read-i64 (+ control 24))]
    [high : i64 (read-i64 (+ control 32))]
    [buf : (__tl_dyn-array i64) (__tl_make-array i64 4)]
    (set! (array-ref buf 0) 10)
    (set! (array-ref buf 1) 20)
    (set! (array-ref buf 2) 30)
    (set! (array-ref buf 3) 40)
    (write-i64! (+ control 16) sp)
    (if (and (>= sp low) (< sp high) (= (bit-and sp 7) 0))
      (write-i64!
        (+ control 8)
        (+
          (+ (array-ref buf 0) (array-ref buf 1))
          (+ (array-ref buf 2) (array-ref buf 3))))
      (write-i64! (+ control 8) -1))
    0))

;; Recursive helper to overwrite the parent stack frame after a spawn helper
;; has returned, proving the child never touches the parent's %rbp or frame.
(define (clobber-parent-stack [depth : i64] [acc : i64]) : i64
  (if (<= depth 0)
    acc
    (let
      [a : i64 (+ acc depth)]
      [b : i64 (bit-xor a 0x55aa55aa)]
      [c : i64 (+ b (* depth 7))]
      (+ (clobber-parent-stack (- depth 1) (+ acc 1)) (bit-and (+ a (+ b c)) 1)))))

;; Spawns a capturing closure and immediately returns so its stack frame is
;; torn down and clobbered by the caller before the child runs past its gate.
(define (spawn-capturing-and-return
  [stack-arg : i64]
  [control : i64]
  [base : i64]
  [scale : i64]
  [bias : i64]) : i64
  (let
    [worker : (-> i64 i64)
      (lambda ([ctrl : i64]) : i64
        (unsafe
          (tl-thread-init))
        (when
          (!= (read-i64 (+ ctrl 40)) 0)
          (futex-wait-i32 (+ ctrl 4) (cast 0 : i32)))
        (let
          [sp : i64 (sample-stack-addr (+ base bias))]
          [low : i64 (read-i64 (+ ctrl 24))]
          [high : i64 (read-i64 (+ ctrl 32))]
          [arr : (__tl_dyn-array i64) (__tl_make-array i64 2)]
          (set! (array-ref arr 0) (* base scale))
          (set! (array-ref arr 1) bias)
          (write-i64! (+ ctrl 16) sp)
          (if (and (>= sp low) (< sp high) (= (bit-and sp 7) 0))
            (write-i64! (+ ctrl 8) (+ (array-ref arr 0) (array-ref arr 1)))
            (write-i64! (+ ctrl 8) -1))
          0))]
    (unsafe
      (tl-linux-clone linux-clone-flags stack-arg control worker))))

(define (main) : i64
  (let
    [control : i64 (mmap-anon 4096)]
    [stack : i64 (mmap-anon child-stack-size)]
    (when (or (< control 0) (< stack 0)) (return 1))
    (let
      [top : i64 (+ stack child-stack-size)]
      ;; 1. Non-capturing closure with 16-byte aligned child_stack (`top`).
      (reset-control! control stack top 0)
      (let
        [tid1 : i64
          (unsafe
            (tl-linux-clone linux-clone-flags top control non-capturing-child))]
        (when (<= tid1 0) (return 2))
        (futex-wait-i32 control (cast 1 : i32)))
      (let
        [res1 : i64 (read-i64 (+ control 8))]
        [sp1 : i64 (read-i64 (+ control 16))]
        (when (!= res1 100) (return 3))
        ;; 2. Non-capturing closure with misaligned child_stack (`top - 8`):
        ;;    `andq $-16, %rsi` must align down to `top - 16`, shifting child
        ;;    stack addresses by exactly 16 bytes relative to `sp1`.
        (reset-control! control stack top 0)
        (let
          [tid2 : i64
            (unsafe
              (tl-linux-clone
                linux-clone-flags
                (- top 8)
                control
                non-capturing-child))]
          (when (<= tid2 0) (return 4))
          (futex-wait-i32 control (cast 1 : i32)))
        (let
          [res2 : i64 (read-i64 (+ control 8))]
          [sp2 : i64 (read-i64 (+ control 16))]
          (when (!= res2 100) (return 5))
          (when (!= (- sp1 sp2) 16) (return 6)))
        ;; 3. Non-capturing closure with `top - 1` also aligns down to `top - 16`.
        (reset-control! control stack top 0)
        (let
          [tid3 : i64
            (unsafe
              (tl-linux-clone
                linux-clone-flags
                (- top 1)
                control
                non-capturing-child))]
          (when (<= tid3 0) (return 7))
          (futex-wait-i32 control (cast 1 : i32)))
        (let
          [res3 : i64 (read-i64 (+ control 8))]
          [sp3 : i64 (read-i64 (+ control 16))]
          (when (!= res3 100) (return 8))
          (when (!= (- sp1 sp3) 16) (return 9)))
        ;; 4. Capturing closure spawned from a helper whose stack frame returns
        ;;    and is overwritten before the child passes its gate.
        (reset-control! control stack top 1)
        (let
          [tid4 : i64 (spawn-capturing-and-return (- top 8) control 13 7 9)]
          (when (<= tid4 0) (return 10))
          ;; Clobber parent stack before releasing child gate.
          (let
            [clobber : i64 (clobber-parent-stack 48 0)]
            (when (< clobber 0) (return 11)))
          (write-i32! (+ control 4) (cast 1 : i32))
          (futex-wake-all (+ control 4))
          (futex-wait-i32 control (cast 1 : i32)))
        (let
          [res4 : i64 (read-i64 (+ control 8))]
          [sp4 : i64 (read-i64 (+ control 16))]
          (when (!= res4 100) (return 12))
          (when (or (< sp4 stack) (>= sp4 top)) (return 13)))
        ;; 5. Kernel -errno failure path: invalid clone flags -> -EINVAL (-22).
        (let
          [err1 : i64
            (unsafe
              (tl-linux-clone
                linux-clone-invalid-flags
                top
                control
                non-capturing-child))]
          (when (!= err1 -22) (return 14)))
        ;; 6. Null / too-small child_stack fails closed with -EINVAL (-22).
        (let
          [err2 : i64
            (unsafe
              (tl-linux-clone linux-clone-flags 0 control non-capturing-child))]
          (when (!= err2 -22) (return 15))))
      (munmap-anon stack child-stack-size)
      (munmap-anon control 4096)
      42)))