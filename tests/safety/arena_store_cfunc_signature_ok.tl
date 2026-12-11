;; C277: a callback-free C function pointer call reaches its signature's bucket
;; and the C exports and function values that reached foreign code. Calling one
;; inside a scoped arena is admitted even though an address-taken function of
;; the same arity but another parameter type stores an arena allocation into a
;; global, as in the Windows resolver's adapter query under its scratch arena.
(import stdlib.string)

(define leaked : String
  "")

(define (leak-pair [_target : i64] [_size : (MutPtr u32)]) : u32
  (set! leaked (string.append "leak-" "pair"))
  (cast 0 : u32))

(define (query [entry : (CFunc nullable (-> u32 (MutPtr u32) u32))]) : u32
  (if (ptr-null? entry)
    (cast 87 : u32)
    (let
      [size : u32 (cast 0 : u32)]
      ((c-fn-check entry)
        (cast 38 : u32)
        (unsafe
          (ptr-addr-of size))))))

(define (main) : i64
  (let
    [_keep : (-> i64 (MutPtr u32) u32) leak-pair]
    [entry : (CFunc nullable (-> u32 (MutPtr u32) u32))
      (ptr-null : (CFunc nullable (-> u32 (MutPtr u32) u32)))]
    [status : u32 (with-scratch (query entry))]
    (if (= status (cast 87 : u32))
      42
      1)))