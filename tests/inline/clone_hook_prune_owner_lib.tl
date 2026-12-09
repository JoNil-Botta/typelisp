;; Owner of hand-written clone hooks that only generated code calls (#10555).
(import stdlib.clone)
(import stdlib.hashmap)

(defstruct Payload
  (items (__tl_dyn-array i64)))

(define (clone-payload [value : (& Payload)]) : Payload
  (Payload (__tl_make-array i64 (array-length value.items))))

(import (hashmap.hashmap i64 Payload) as payload_map)

(defstruct Inner
  (items (__tl_dyn-array i64)))

(define (clone-inner [value : (& Inner)]) : Inner
  (Inner (__tl_make-array i64 (array-length value.items))))

(defstruct Outer
  (inner Inner))

(clone.gen-clone Outer)

(define (payload-count) : i64
  3)