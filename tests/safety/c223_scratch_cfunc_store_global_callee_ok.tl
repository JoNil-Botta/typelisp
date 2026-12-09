;; Positive control: a raw CFunc holds only a native code address (no closure
;; environment), so storing a struct/enum containing one into a global under
;; with-scratch is sound (mirrors stdlib/net/resolver_iphelper_windows.tl).
(defstruct Capability
  (module u64)
  (entry (CFunc unsafe-nullable (-> u32 u32))))

(defenum LoadResult
  (Unavailable u32)
  (Loaded Capability))

(defstruct Publication
  (state i64)
  (slot LoadResult))

(define published : Publication
  (Publication 0 (Unavailable (cast 0 : u32))))

(define (publish-capability [module : u64]) : i64
  (let
    [entry : (CFunc unsafe-nullable (-> u32 u32))
      (ptr-null : (CFunc unsafe-nullable (-> u32 u32)))]
    (set! published.slot (Loaded (Capability module entry)))
    (set! published.state 2)
    (match published.slot
      [(Unavailable _) 0]
      [(Loaded cap) (cast cap.module : i64)])))

(define (main) : i64
  (with-scratch (publish-capability (cast 42 : u64))))