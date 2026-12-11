(cfg test (import stdlib.test))

;# First-class arena helper API.
;#
;# Provides explicit arena handles for advanced allocation control. Prefer
;# `(with-arena ...)` for scoped reclamation when possible; these helpers expose
;# manual switching/rewinding/destruction and can invalidate live heap handles.
;#
;# Usage: `(import stdlib.arena)`
;#
;# Temporary scratch work should usually use lexical `with-arena`; values
;# allocated inside the scoped arena cannot escape:
;#
;# ```typelisp
;# (import stdlib.arena)
;# (import stdlib.string)
;#
;# (define (scratch-score [n : i64]) : i64
;#   (with-arena scratch
;#     (let
;#       [prefix : String "phase:"]
;#       [suffix : String (string.int->string n)]
;#       [text : String (string.append (& prefix) (& suffix))]
;#       (string.string-length text))))
;# ```
;#
;# To keep one result from repeated scratch work, allocate a first-class arena
;# with `make` and use `with-escape`; the form clones supported results
;# back into the enclosing active arena:
;#
;# ```typelisp
;# (import stdlib.arena)
;# (import stdlib.string)
;#
;# (define (build-message [scratch : arena.Arena] [n : i64]) : String
;#   (with-escape
;#     scratch
;#     (let
;#       [prefix : String "kept:"]
;#       [suffix : String (string.int->string n)]
;#       (string.append (& prefix) (& suffix)))))
;# ```
;#
;# `with-escape` rewinds its scratch arena on exit, except a `make-atomic` one,
;# which other threads may be using: that keeps what the body allocated until it
;# is destroyed, so a loop over it grows it on every pass. Pass a `make` arena or
;# use `with-scratch` where the memory must be reclaimed.
;#
;# For one-shot scratch work, `with-scratch` creates and destroys the scratch
;# arena itself while cloning one supported result back into the enclosing
;# active arena:
;#
;# ```typelisp
;# (import stdlib.string)
;#
;# (define (build-once [n : i64]) : String
;#   (with-scratch
;#     (string.append "once:" (string.int->string n))))
;# ```
;#
;# To keep results owned by the target arena itself, use `in-arena`. It switches
;# the active allocation target for the dynamic extent and restores the previous
;# active arena without marking, rewinding, destroying, or cloning:
;#
;# ```typelisp
;# (import stdlib.arena)
;# (import stdlib.string)
;#
;# (define (build-in-level
;#   [level : (arena.Arena owner)]
;#   [n : i64]) : (in owner String)
;#   (in-arena
;#     level
;#     (string.append "level:" (string.int->string n))))
;# ```
;#
;# For a branded `(Arena owner)`, `in-arena` derives allocation provenance from
;# the resolved type. Locals, parameters, and aggregate fields therefore produce
;# `(in owner T)` values that calls and matching lifetime-parameterized
;# aggregates can preserve. Shared or exclusive references to a branded arena
;# are also `in-arena` targets; their allocation brand comes from the referent,
;# and entering the extent does not transfer the owner. Bare `Arena` keeps the
;# legacy direct-local behavior.
;#
;# Arena handles identify the stable first segment of an arena. Growth appends
;# physical segments behind that root, so `current` and stored handles retain
;# identity across growth and rewind. Destroying a root (or any physical
;# segment accepted by the low-level hook) invalidates the complete chain.
;# Manual arena switching, rewinding, and destruction remain explicit unsafe
;# operations for code that can prove all invalidated handles are dead:
;#
;# ```typelisp
;# (import stdlib.arena)
;#
;# (define (manual-step) : unit
;#   (let
;#     [home : arena.Arena (arena.current)]
;#     [scratch : arena.Arena (arena.make)]
;#     (unsafe
;#       (begin
;#         (arena.set! scratch)
;#         (arena.rewind (arena.mark))
;#         (arena.set! home)
;#         (arena.destroy scratch)))))
;# ```
;#
;# `Arena` and `ArenaMark` are nominal wrappers over raw runtime handles. An
;# unannotated canonical `make` or `make-atomic` call is checker-refined to the
;# move-only `(Arena fresh)` form; the generated brand is phantom, so both forms
;# retain the same one-word ABI. Writing an explicit bare `Arena` annotation
;# deliberately erases that brand for compatibility. The direct owner stays
;# tracked: copying it into another binding, an aggregate, a closure or a result
;# moves it, so no copy outlives its safe destroy or rewind (SPEC 5.16). The
;# raw `tl_*` hooks remain exported for compiler/runtime internals and FFI-like
;# low-level code; ordinary user code should use the typed helpers below.
;: First-class arena handle with a private runtime identity.
(defstruct Arena
  (handle i64 (:opaque)))

;: Rewind mark for the current active arena.
(defstruct ArenaMark
  (handle i64 (:opaque)))

;: Safe ordinary-arena phase token. Both fields are opaque: `rewind-safe!`
;: trusts them, so code outside this module family can neither construct a
;: phase, read its owner or mark, nor overwrite them (#10947).
(defstruct ArenaPhase
  (arena Arena (:opaque))
  (mark ArenaMark (:opaque)))

;: Runtime hook backing `make`.
(extern (tl_arena_make) : i64)

;: Runtime hook for compiler-owned small-reservation arenas.
(extern (tl_arena_make_small) : i64)

;: Runtime hook backing `make-atomic`.
(extern (tl_arena_make_atomic) : i64)

;: Runtime hook backing `current`.
(extern (tl_arena_current) : i64)

;: Runtime hook backing `mark`.
(extern (tl_region_mark) : i64)

;: Runtime hook backing `set!`.
(unsafe
  (extern (tl_arena_set [arg0 : i64]) : unit))

;: Runtime hook backing `destroy`.
(unsafe
  (extern (tl_arena_destroy [arg0 : i64]) : unit))

;: Runtime hook backing `rewind`.
(unsafe
  (extern (tl_region_reset [arg0 : i64]) : unit))

;: Create a fresh independent arena and return its handle without switching to
;: it. An unannotated canonical call receives a fresh move-only checker brand.
;:
;: Prefer `with-scratch` for one-shot scratch clone-out, or pass the handle to
;: `with-escape` when the scratch arena should be reused. Direct switching or
;: destruction of the handle remains unsafe.
(define (make) : Arena
  (unsafe
    (from-raw-handle (tl_arena_make))))

;: Create a fresh independent atomic arena without switching to it. An
;: unannotated canonical call receives a fresh move-only checker brand that
;: retains the atomic-owner proof through lifetime-parameterized aggregates.
(define (make-atomic) : Arena
  (unsafe
    (from-raw-handle (tl_arena_make_atomic))))

;: Return the stable root handle for the current active arena, or `0` before the
;: first allocation. The value remains identical when the arena grows.
(define (current) : Arena
  (unsafe
    (from-raw-handle (tl_arena_current))))

;: Return a rewind mark for the current active arena.
;:
;: Rewinding to the mark is unsafe because it invalidates later allocations.
(define (mark) : ArenaMark
  (ArenaMark (tl_region_mark)))

;: Wrap a raw runtime arena handle for low-level interop. The caller must
;: ensure the arena remains live for every use. Zero identifies the default
;: arena. The returned handle carries no checker brand.
(unsafe
  (define (from-raw-handle [handle : i64]) : Arena
    ;; lint-allow: unused-unsafe -- the bootstrap seed requires this raw constructor effect.
    (unsafe
      (Arena handle))))

;: Wrap a saved runtime mark for low-level interop. Before rewinding, the
;: caller must restore the arena that issued the mark and ensure it remains
;: valid there. Zero may be used as an inactive sentinel.
(unsafe
  (define (mark-from-raw-handle [handle : i64]) : ArenaMark
    (ArenaMark handle)))

;: Start a safe phase for a direct-local arena owner.
;:
;: The compiler recognizes this call when the argument is a direct local
;: `make` or `make-atomic` owner. It records a checker generation for later
;: `in-arena` allocations and returns a token that can be consumed by
;: `rewind-safe!`.
(define (phase [arena : Arena]) : ArenaPhase
  (let
    [home : Arena (current)]
    (unsafe
      (tl_arena_set (raw-handle arena)))
    (let
      [mark : ArenaMark (mark)]
      (unsafe
        (tl_arena_set (raw-handle home)))
      (ArenaPhase arena mark))))

;: Return the raw runtime handle for low-level interop.
(define (raw-handle [arena : Arena]) : i64
  arena.handle)

;: Return the raw runtime mark for low-level interop.
(define (mark-raw-handle [mark : ArenaMark]) : i64
  mark.handle)

;: Compare two arena handles by their raw runtime identity.
(define (eq? [left : Arena] [right : Arena]) : bool
  (= (raw-handle left) (raw-handle right)))

;: Compare two arena marks by their raw runtime identity.
(define (mark-eq? [left : ArenaMark] [right : ArenaMark]) : bool
  (= (mark-raw-handle left) (mark-raw-handle right)))

;: Switch the active arena to `arena`.
;:
;: This invalidates allocation assumptions for code that still expects the old
;: active arena, so calls require `(unsafe ...)`.
(unsafe
  (define (set! [arena : Arena]) : unit
    (unsafe
      (tl_arena_set (raw-handle arena)))))

;: Destroy `arena` and any chained physical segments reachable from its stable
;: root. The root handle and all allocations become invalid.
;:
;: All heap handles into that arena become invalid, so calls require
;: `(unsafe ...)`.
(unsafe
  (define (destroy [arena : Arena]) : unit
    (unsafe
      (tl_arena_destroy (raw-handle arena)))))

;: Rewind the current active arena to `mark`.
;:
;: Heap handles allocated after the mark become invalid, so calls require
;: `(unsafe ...)`.
(unsafe
  (define (rewind [mark : ArenaMark]) : unit
    (unsafe
      (tl_region_reset (mark-raw-handle mark)))))

;: Safely rewind a direct-local arena owner to a phase mark.
;:
;: The compiler consumes `phase` and rejects later use of values allocated in
;: the phase generation. Atomic owners additionally require all checker-visible
;: thread users to be joined or released before the rewind.
(define (rewind-safe! [phase : ArenaPhase]) : unit
  (let
    [home : Arena (current)]
    (unsafe
      (tl_arena_set (raw-handle phase.arena))
      (tl_region_reset (mark-raw-handle phase.mark))
      (tl_arena_set (raw-handle home)))))

;: Safely destroy a direct-local owner or branded local aggregate owner place.
;:
;: The compiler consumes the exact owner place and rejects later use of every
;: current-function value carrying its brand. A parameter or parameter-rooted
;: place of brand `r` is accepted only when the enclosing function declares
;: `(:invalidate r)` on a parameter; such a helper must destroy that brand exactly
;: once on every normal exit, and each call invalidates the caller's values of
;: the argument's brand. Atomic owners additionally require all checker-visible
;: thread users to be joined or released before destruction.
(define (destroy-safe! [arena : Arena]) : unit
  (unsafe
    (tl_arena_destroy (raw-handle arena))))

(test
  arena-first-class-api
  (let
    [home : Arena (current)]
    [scratch : Arena (make)]
    (unsafe
      (stdlib.arena.set! scratch))
    (let
      [scratch-current : Arena (current)]
      [scratch-mark : ArenaMark (mark)]
      (test.assert-true
        (eq? scratch-current scratch)
        "arena-first-class-api: (eq? scratch-current scratch)")
      (unsafe
        (rewind scratch-mark)
        (stdlib.arena.set! home)
        (destroy scratch)))))