(import borrow_temporary_module_shadow_std as std_mod)
(import borrow_temporary_module_shadow_local as local_mod)

(define (word) : String
  "#ab")

(define (char-at [_s : (& str)] [_i : i64]) : char
  'E')

(define (string-length [_s : (& str)]) : i64
  99)

(define (main) : i64
  (unless (= (std_mod.std-char) '#') (return 1))
  (unless (= (std_mod.std-len) 3) (return 2))
  (unless (= (local_mod.local-char) 'Z') (return 3))
  (unless (= (local_mod.local-len) 77) (return 4))
  (unless (= (char-at (& (word)) 0) 'E') (return 5))
  (unless (= (string-length (& (word))) 99) (return 6))
  42)