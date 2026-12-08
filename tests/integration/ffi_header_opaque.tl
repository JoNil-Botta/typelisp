;; An (:opaque) aggregate in a C header (#8737): even with (:repr c) the
;; header carries only `typedef struct Session Session;`, and every export
;; mentions it behind a pointer. The C driver supplies suitably sized storage
;; it never inspects.
(defstruct Session
  (:opaque)
  (:repr c)
  (id i64)
  (hits i32))

(define (session-init [s : (MutPtr Session)] [id : i64])
  (:export-symbol "fo_session_init") : unit
  (unsafe
    (begin
      (set! (deref s).id id)
      (set! (deref s).hits 0))))

(define (session-hit [s : (MutPtr Session)])
  (:export-symbol "fo_session_hit") : i32
  (unsafe
    (begin
      (set! (deref s).hits (+ (deref s).hits 1))
      (deref s).hits)))

(define (session-id [s : (Ptr Session)])
  (:export-symbol "fo_session_id") : i64
  (unsafe
    (deref s).id))

(extern (ffi_header_opaque_drive) : i64)

(define (main) : i64
  (ffi_header_opaque_drive))