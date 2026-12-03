;; Test access to the object route and structural readback for deliberately
;; malformed inputs. Public executables use the compiler's ordinary driver.
(import linker_elf_static as linker)
(import linker_elf_static_build_id as build_id)
(import linker_elf_static_layout as layout)
(import linker_elf_static_image as image)
(import linker_elf_static_verify as verify)
(import linker_elf_static_input as input)
(import linker_static_graph as graph)
(import native_link_manifest_types as native)
(import stdlib.hashmap)
(import (hashmap.hashmap String i64) as names)
(import stdlib.io)
(import stdlib.byte_buf)
(import stdlib.byte_le as le)
(import stdlib.string)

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

(define (mutations [object : String]) : graph.Status
  (let
    [g : graph.Graph (graph.new)]
    [groups : names.Map (names.with-capacity 8)]
    [raw : (__tl_dyn-array u8) (byte_buf.to-array (io.read-file object))]
    (try (input.add-object! (&mut g) (&mut groups) (& raw) false))
    (let
      [bytes : (__tl_dyn-array u8) (try (image.render! (&mut g) "_tl_start"))]
      [p : layout.Plan
        (try (layout.plan! (&mut g) (graph.global (& g) "_tl_start")))]
      [rw-file : i64 (+ 96 (* 3 56))]
      [end : i64 (+ (le.read-u64 (& bytes) rw-file) 1)]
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
        (rejects-field? (&mut bytes) (& p) (+ 64 (* 2 56)) 30064771073)
        (return (Err "RWX accepted")))
      (Ok))))

(define (verify-id [path : (& str)]) : graph.Status
  (let
    [bytes : (__tl_dyn-array u8)
      (byte_buf.to-array (io.read-file (string.copy path)))]
    (build_id.verify-content (& bytes))))

(define (main) : i64
  (match (cond
    [(string.eq (io.arg 1) "--mutations") (mutations (string.copy (io.arg 2)))]
    [(string.eq (io.arg 1) "--verify-id") (verify-id (io.arg 2))]
    [else
      (match (linker.link
        (io.arg 1)
        (io.arg 2)
        (io.arg 3)
        (linker.LinkInputOrigins
          (native.CommandLineOrigin (cast 1 : u64))
          (native.CommandLineOrigin (cast 2 : u64)))
        false)
        [(Linked) (graph.Status.Ok)]
        [(or (Capacity reason) (Failed reason)) (graph.Status.Err reason)])])
    [(Ok) 0]
    [(Err e)
      (io.eprint "{}\n" e)
      1]))