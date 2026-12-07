(import stdlib.local_ipc_slots as slots)

(define (consume [table : slots.SlotTable]) : i64
  table.width)

(define (main) : i64
  (let
    [table (slots.make-table 1)]
    (+ (consume table) (consume table))))