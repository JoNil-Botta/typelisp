; Exercise the production path check on UTF-16 fixtures without loading a DLL.
(import stdlib.crypto_random as rng)
(import stdlib.string)

(define (wide [text : String]) : (Array u16 64)
  (let
    [out : (Array u16 64) (make-array u16 64)]
    [i : i64 0]
    (while (< i (string.string-length (& text)))
      (set! (array-ref out i) (cast (string.string-ref (& text) i) : u16))
      (+= i 1))
    out))

(define (check-path [text : String] [reported : i64] [code : i64]) : bool
  (let
    [name : String "X:\\Windows\\System32\\bcrypt.dll"]
    [length : i64 (string.string-length (& name))]
    [expected : (Array u16 64) (wide name)]
    [actual : (Array u16 64) (wide text)]
    (match (unsafe
      (rng.windows-check-bcrypt-path
        (ptr-cast (__tl_array-data expected) : (Ptr u16))
        length
        (ptr-cast (__tl_array-data actual) : (Ptr u16))
        reported))
      [(OkFillRandom) (= code 0)]
      [(ErrFillRandom (CryptoRandomWindowsLibraryUnavailable error))
        (= code (cast error : i64))]
      [_ false])))

(define (main) : i64
  (let
    [path : String "X:\\Windows\\System32\\bcrypt.dll"]
    [n : i64 (string.string-length (& path))]
    (cond
      [(not (check-path (string.copy (& path)) n 0)) 1]
      [(not (check-path "x:\\WINDOWS\\system32\\BCRYPT.DLL" n 0)) 2]
      [(not (check-path "X:\\Windows\\System64\\bcrypt.dll" n 1154)) 3]
      [(not (check-path (string.copy (& path)) 1024 122)) 4]
      [(not (check-path (string.copy (& path)) (- n 1) 122)) 5]
      [(not (check-path "X:\\bcrypt.dll" 13 1154)) 6]
      [else 42])))