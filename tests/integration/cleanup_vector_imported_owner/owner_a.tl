(import stdlib.vector)
(import owner_b)
(import (vector.vector owner_b.Item) as item_vec)
(import (vector.vector owner_b.Item core) as item_core_vec)
(import (vector.vector owner_b.Slot core) as slot_vec)

;; Pushes three items and two slots (one holding an item): four item cleanups.
(define (run) : i64
  (begin
    (with
      ([items (item_vec.new) item_vec.cleanup-vec])
      (item_vec.push-ref! (&mut items) (owner_b.Item 1)))
    (with
      ([items (item_core_vec.new) item_core_vec.cleanup-vec])
      (begin
        (item_core_vec.push-ref! (&mut items) (owner_b.Item 2))
        (item_core_vec.push-ref! (&mut items) (owner_b.Item 3))))
    (with
      ([slots (slot_vec.new) slot_vec.cleanup-vec])
      (begin
        (slot_vec.push-ref! (&mut slots) (owner_b.Slot.Empty))
        (slot_vec.push-ref! (&mut slots) (owner_b.Slot.Full (owner_b.Item 4)))))
    owner_b.item-cleanups))