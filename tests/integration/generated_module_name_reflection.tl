(import stdlib.comptime)
(import stdlib.hashmap)
(import stdlib.string)

(defstruct LocalValue
  (score i64))

(import (hashmap.hashmap i64 LocalValue) as local_map)

(defmacro (has-module-name [target : Module]) : bool
  (let
    [name : String (comptime.module-name target)]
    (comptime.expr-bool (not (string.eq name "")))))

(define (main) : i64
  (unless (has-module-name local_map) (return 1))
  (let
    [entries : local_map.Map (local_map.new)]
    (local_map.insert! entries 1 (LocalValue 42))
    (match (local_map.get (& entries) 1)
      [(LookupFound value) value.score]
      [(LookupMissing) 1])))