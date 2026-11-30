(defstruct Hidden
  (:opaque)
  (score i64))

(define payload : Hidden
  (Hidden 9))