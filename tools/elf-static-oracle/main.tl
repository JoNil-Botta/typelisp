;; Test access to the object route and structural readback for deliberately
;; malformed inputs. Public executables use the compiler's ordinary driver.
(import linker_elf_static as linker)
(import linker_elf_partial as partial)
(import driver as bench)
(import build_id_fixtures as fixtures)
(import dynamic_plan)
(import linker_elf_static_build_id as build_id)
(import linker_elf_static_layout as layout)
(import linker_elf_static_image as image)
(import linker_elf_static_verify as verify)
(import linker_elf_image_validate as validate)
(import linker_elf_static_input as input)
(import linker_static_graph as graph)
(import native_link_manifest_types as native)
(import native_link_manifest_builder as builder)
(import native_link_manifest_core as manifest)
(import stdlib.hashmap)
(import (hashmap.hashmap String i64) as names)
(import stdlib.io)
(import stdlib.fs)
(import stdlib.iterator)
(import stdlib.byte_buf)
(import stdlib.byte_le as le)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String core) as strings)

(defstruct SemanticFrames
  (manifest byte_buf.ByteBuf)
  (profile byte_buf.ByteBuf))

(defenum FramesResult
  (Ok SemanticFrames)
  (Err String))

(define (canonical-frames
  [archive : (& str)]
  [debug? : bool]
  [origins : linker.LinkInputOrigins]) : FramesResult
  (let
    [limits (manifest.default-limits)]
    [closed
      (try
        (linker.admit-closed-input
          (not (string.eq archive ""))
          debug?
          origins
          (& limits)))]
    (Ok (SemanticFrames closed.id.manifest closed.id.profile))))

(define (cli-origins) : linker.LinkInputOrigins
  (linker.LinkInputOrigins
    (native.CommandLineOrigin (cast 1 : u64))
    (native.CommandLineOrigin (cast 2 : u64))))

(define (compiler-frames
  [archive : (& str)]
  [debug? : bool]
  [manifest-path : (& str)]
  [profile-path : (& str)]) : graph.Status
  (let
    [frames
      (try (canonical-frames archive debug? (linker.compiler-link-origins)))]
    (try (linker.publish manifest-path (byte_buf.as-bytes (& frames.manifest))))
    (linker.publish profile-path (byte_buf.as-bytes (& frames.profile)))))

(define (benchmark-frames
  [dwarf? : bool]
  [manifest-path : (& str)]
  [profile-path : (& str)]) : graph.Status
  (let
    [count : i64 (- (io.arg-count) 4)]
    [events (builder.event-builder (+ count 16))]
    (for [i (iterator.range 0 count)]
      (bench.record-input!
        (&mut events)
        i
        (bench.has-suffix? (io.arg (+ i 4)) ".a")))
    (let
      [settings (try (bench.prepare-image-input events dwarf?))]
      (try
        (linker.publish
          manifest-path
          (byte_buf.as-bytes (& settings.id.manifest))))
      (linker.publish profile-path (byte_buf.as-bytes (& settings.id.profile))))))

(define (rejects-field?
  [bytes : (&mut (__tl_dyn-array u8))]
  [p : (& layout.Plan)]
  [field : i64]
  [replacement : i64]) : bool
  (let
    [saved : i64 (le.read-u64 bytes field)]
    (le.set-u64! bytes field replacement)
    (let
      [rejected : bool
        (match (verify.structure bytes p)
          [(Err _) true]
          [(Ok) false])]
      (le.set-u64! bytes field saved)
      rejected)))

;; A stripped image no longer has the writer's tables. Check the actual
;; loader-facing image with the same independent executable policy.
(define (validate-image [path : String]) : graph.Status
  (let
    [bytes (byte_buf.to-array (io.read-file path))]
    [policy
      (validate.Policy
        (Exec)
        ""
        (__tl_make-array String 0)
        (NoRunpath)
        false
        false)]
    [report (validate.validate (& bytes) (& policy))]
    (if (validate.accepted? (& report))
      (Ok)
      (Err (validate.failure-text (& report))))))

(define (load-header [bytes : (& (__tl_dyn-array u8))] [flags : i64]) : i64
  (for [i (iterator.range 0 (le.read-u16 bytes 56))]
    (let
      [at (+ (le.read-u64 bytes 32) (* 56 i))]
      (when
        (and
          (= (le.read-u32 bytes at) 1)
          (= (le.read-u32 bytes (+ at 4)) flags))
        (return at))))
  -1)

(define (mutations [object : String]) : graph.Status
  (let
    [frames (try (canonical-frames "" false (cli-origins)))]
    [g : graph.Graph (graph.new)]
    [groups : names.Map (names.with-capacity 8)]
    [raw : (__tl_dyn-array u8) (byte_buf.to-array (io.read-file object))]
    (try (input.add-object! (&mut g) (&mut groups) (& raw) false))
    (let
      [bytes : (__tl_dyn-array u8)
        (try
          (image.render!
            (&mut g)
            "_tl_start"
            (build_id.Required 2)
            (byte_buf.as-bytes (& frames.manifest))
            (byte_buf.as-bytes (& frames.profile))))]
      [p : layout.Plan
        (try (layout.plan! (&mut g) (graph.global (& g) "_tl_start")))]
      [rw (load-header (& bytes) 6)]
      [rx (load-header (& bytes) 5)]
      [rw-file : i64 (+ rw 32)]
      [end : i64 (+ (le.read-u64 (& bytes) rw-file) 1)]
      (when (or (< rw 0) (< rx 0)) (return (Err "missing static load")))
      (unless
        (rejects-field? (&mut bytes) (& p) (+ rw 8) 0)
        (return (Err "wrong RW file offset accepted")))
      (unless
        (rejects-field? (&mut bytes) (& p) rw-file end)
        (return (Err "file-backed BSS accepted")))
      (unless
        (rejects-field? (&mut bytes) (& p) 24 0)
        (return (Err "entry zero accepted")))
      (unless
        (rejects-field? (&mut bytes) (& p) 40 0)
        (return (Err "overlapping header tables accepted")))
      (unless
        (rejects-field? (&mut bytes) (& p) rx 30064771073)
        (return (Err "RWX accepted")))
      (Ok))))

(define (semantic-id
  [path : (& str)]
  [manifest-path : (& str)]
  [profile-path : (& str)]
  [output : (& str)]) : graph.Status
  (let
    [bytes : (__tl_dyn-array u8)
      (byte_buf.to-array (io.read-file (string.copy path)))]
    [manifest : byte_buf.ByteBuf (io.read-file (string.copy manifest-path))]
    [profile : byte_buf.ByteBuf (io.read-file (string.copy profile-path))]
    [m (byte_buf.as-bytes (& manifest))]
    [p (byte_buf.as-bytes (& profile))]
    (if (string.eq output "")
      (build_id.verify-semantic (& bytes) (build_id.Required 2) m p)
      (begin
        (try (build_id.seal-semantic! (&mut bytes) (build_id.Required 2) m p))
        (try (build_id.verify-semantic (& bytes) (build_id.Required 2) m p))
        (let
          [sealed : byte_buf.ByteBuf (byte_buf.from-array bytes)]
          (linker.publish output (byte_buf.as-bytes (& sealed))))))))

(define (replay-semantic-id
  [path : (& str)]
  [manifest-path : (& str)]
  [profile-path : (& str)]) : graph.Status
  (let
    [manifest : byte_buf.ByteBuf (io.read-file (string.copy manifest-path))]
    [profile : byte_buf.ByteBuf (io.read-file (string.copy profile-path))]
    (fixtures.check-stream
      path
      (fs.file-size path)
      (build_id.Required 2)
      (byte_buf.as-bytes (& manifest))
      (byte_buf.as-bytes (& profile))
      false)))

;; `--relocatable <out> <in>...`: the partial link the parity checks drive.
(define (relocatable) : graph.Status
  (let
    [paths : strings.Vec (strings.new)]
    (for [i (iterator.range 3 (io.arg-count))]
      (strings.push-ref! (&mut paths) (string.copy (io.arg i))))
    (partial.link-relocatable (& paths) (io.arg 2))))

(define (main) : i64
  (match (cond
    [(string.eq (io.arg 1) "--relocatable") (relocatable)]
    [(string.eq (io.arg 1) "--build-id-fixtures") (fixtures.run (io.arg 2))]
    [(string.eq (io.arg 1) "--dynamic-plan") (dynamic_plan.run-plan)]
    [(string.eq (io.arg 1) "--dynamic-link") (dynamic_plan.run-link)]
    [(string.eq (io.arg 1) "--mutate-semantic-frames")
      (fixtures.check-semantic-bytes
        (io.read-file (string.copy (io.arg 2)))
        (io.read-file (string.copy (io.arg 3))))]
    [(string.eq (io.arg 1) "--mutations") (mutations (string.copy (io.arg 2)))]
    [(string.eq (io.arg 1) "--validate-image")
      (validate-image (string.copy (io.arg 2)))]
    [(string.eq (io.arg 1) "--compiler-frames")
      (compiler-frames (io.arg 2) false (io.arg 3) (io.arg 4))]
    [(string.eq (io.arg 1) "--compiler-debug-frames")
      (compiler-frames (io.arg 2) true (io.arg 3) (io.arg 4))]
    [(string.eq (io.arg 1) "--compiler-debug-link")
      (match (linker.link-with-debug-sections
        (io.arg 2)
        (io.arg 3)
        (io.arg 4)
        (linker.compiler-link-origins)
        (linker.RequireDwarf)
        false).result
        [(Linked) (graph.Status.Ok)]
        [(Failed failure) (graph.Status.Err failure.message)])]
    [(string.eq (io.arg 1) "--benchmark-frames")
      (benchmark-frames false (io.arg 2) (io.arg 3))]
    [(string.eq (io.arg 1) "--benchmark-dwarf-frames")
      (benchmark-frames true (io.arg 2) (io.arg 3))]
    [(string.eq (io.arg 1) "--verify-semantic")
      (semantic-id (io.arg 2) (io.arg 3) (io.arg 4) "")]
    [(string.eq (io.arg 1) "--verify-replay")
      (replay-semantic-id (io.arg 2) (io.arg 3) (io.arg 4))]
    [(string.eq (io.arg 1) "--seal-semantic")
      (semantic-id (io.arg 2) (io.arg 3) (io.arg 4) (io.arg 5))]
    [else
      (match (linker.link (io.arg 1) (io.arg 2) (io.arg 3) (cli-origins) false)
        [(Linked) (graph.Status.Ok)]
        [(Failed failure) (graph.Status.Err failure.message)])])
    [(Ok) 0]
    [(Err e)
      (io.eprint "{}\n" e)
      1]))