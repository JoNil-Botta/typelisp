;# benchmarks/sim_des_events/bench.tl - Deterministic discrete-event network simulator.
;#
;# Equivalent to benchmarks/sim_des_events/baseline.c. Simulates 64-128 arena
;# nodes (sources, edge switches, core routers, egress shapers, sinks) with
;# bounded ring queues, credit-based flow control, backpressure pause/resume
;# signaling, link degradation flaps, retry timers with backoff, closed-loop
;# ACK/ECN feedback, a binary min-heap event scheduler, and a 10-variant
;# payload defenum Event dispatched across multi-function handlers. Verifies
;# monotonic event clock, queue/credit bounds, and exact packet conservation
;# invariants, folding stats, timestamps, and packet IDs into a wrapping 64-bit
;# FNV-1a checksum.
(import stdlib.io)
(import stdlib.string)
(import stdlib.vector)

(define des-hash-basis : u64
  0xcbf29ce484222325)
(define des-hash-prime : u64
  1099511628211)
(define des-node-q-cap : i32
  32)
(define des-heap-cap : i64
  4096)
(define des-max-flows : i64
  128)
(define des-max-retries : i32
  3)
(define des-role-source : i32
  0)
(define des-role-edge : i32
  1)
(define des-role-core : i32
  2)
(define des-role-egress : i32
  3)
(define des-role-sink : i32
  4)
(define des-flag-link-busy : u32
  1)
(define des-flag-bp-active : u32
  2)
(define des-drain-tx-done : i32
  0)
(define des-drain-credit-wake : i32
  1)
(define des-drain-bp-clear : i32
  2)
(define des-ack-ok : i32
  0)
(define des-ack-ecn : i32
  1)
(define des-ack-nack : i32
  2)

(defenum Event
  (PacketGenerate i32 i32 i32 i32 u64 i64)
  (PacketArrive i32 i32 i32 u32 u64 i64)
  (LinkTxComplete i32 i32 i32 u32 u64 i64)
  (QueueDrain i32 i32 i32 i32)
  (BackpressureSignal i32 i32 i32 i32)
  (CreditGrant i32 i32 i32 i32 u64)
  (RetryTimer i32 i32 i32 u32 u64 i64)
  (AckFeedback i32 i32 i32 i32 u64 i64)
  (LinkFlap i32 i32 i32 i32)
  (StatsProbe i32 i32 u64))

(defstruct HeapEntry
  (time i64)
  (seq u64)
  (ev Event))

(defstruct QueuedPkt
  (pkt-id u64)
  (birth-time i64)
  (enq-time i64)
  (prev-hop i32)
  (size-bytes i32)
  (meta u32)
  (hop-count i32))

(defstruct SimNode
  (node-id i32)
  (role i32)
  (state-flags u32)
  (paused-ports u32)
  (degraded-ports u32)
  (q-cap i32)
  (q-head i32)
  (q-tail i32)
  (q-len i32)
  (q-high-water i32)
  (q-low-water i32)
  (q-max-seen i32)
  (credits i32)
  (max-credits i32)
  (link-rate-ticks i32)
  (prop-delay-ticks i32)
  (out-degree i32)
  (in-degree i32)
  (rr-cursor i32)
  (retry-backoff i32)
  (busy-until i64)
  (rx-count i64)
  (tx-count i64)
  (drop-count i64)
  (retry-count i64)
  (credit-grants-rx i64)
  (bp-pause-rx i64)
  (bytes-fwd i64)
  (q-delay-sum i64)
  (out-nodes (Array i32 4))
  (out-weights (Array i32 4))
  (in-nodes (Array i32 4))
  (ring (Array QueuedPkt 32)))

(defstruct FlowState
  (sent i64)
  (acked i64)
  (nacked i64)
  (ecn-marks i64)
  (rtt-sum i64)
  (cwnd i32)
  (inflight-est i32)
  (src-node i32)
  (dst-node i32)
  (prio i32)
  (base-size i32))

(defstruct TimeSlot
  (val i64))

(defstruct SimState
  (clock i64)
  (last-seq u64)
  (next-seq u64)
  (next-pkt-id u64)
  (rng u64)
  (checksum u64)
  (heap-len i64)
  (heap-cap i64)
  (num-nodes i64)
  (n-src i64)
  (n-edge i64)
  (n-core i64)
  (n-egr i64)
  (n-sink i64)
  (edge-base i64)
  (core-base i64)
  (egr-base i64)
  (sink-base i64)
  (num-flows i64)
  (gen-remaining i64)
  (total-sent i64)
  (total-delivered i64)
  (total-dropped i64)
  (in-flight i64)
  (total-queued i64)
  (in-transit-events i64)
  (in-tx-events i64)
  (in-retry-events i64)
  (total-retries i64)
  (total-retry-fires i64)
  (total-drains i64)
  (total-bp-signals i64)
  (total-credit-grants i64)
  (total-acks i64)
  (total-link-flaps i64)
  (total-probes i64)
  (events-processed i64)
  (epoch i32)
  (window-seq i32))

(import (vector.vector SimNode core) as nodevec)
(import (vector.vector FlowState core) as flowvec)
(import (vector.vector HeapEntry core) as heapvec)
(import (vector.vector SimState core) as simvec)

(define (des-mix [h : u64] [v : u64]) : u64
  (* (bit-xor h v) des-hash-prime))

(define (des-next-rng [state : u64]) : u64
  (+ (* state 6364136223846793005) 1442695040888963407))

(define (des-pack-meta
  [prio : i32]
  [ttl : i32]
  [retries : i32]
  [ecn : i32]
  [src-node : i32]
  [dst-node : i32]
  [flow-id : i32]) : u32
  (bit-or
    (cast (bit-and prio 3) : u32)
    (bit-or
      (shl (cast (bit-and ttl 15) : u32) 2)
      (bit-or
        (shl (cast (bit-and retries 3) : u32) 6)
        (bit-or
          (shl (cast (bit-and ecn 1) : u32) 8)
          (bit-or
            (shl (cast (bit-and src-node 127) : u32) 9)
            (bit-or
              (shl (cast (bit-and dst-node 127) : u32) 16)
              (shl (cast (bit-and flow-id 511) : u32) 23))))))))

(define (des-meta-prio [meta : u32]) : i32
  (cast (bit-and meta 3) : i32))

(define (des-meta-ttl [meta : u32]) : i32
  (cast (bit-and (shr meta 2) 15) : i32))

(define (des-meta-retries [meta : u32]) : i32
  (cast (bit-and (shr meta 6) 3) : i32))

(define (des-meta-ecn [meta : u32]) : i32
  (cast (bit-and (shr meta 8) 1) : i32))

(define (des-meta-src [meta : u32]) : i32
  (cast (bit-and (shr meta 9) 127) : i32))

(define (des-meta-dst [meta : u32]) : i32
  (cast (bit-and (shr meta 16) 127) : i32))

(define (des-meta-flow [meta : u32]) : i32
  (cast (bit-and (shr meta 23) 511) : i32))

(define (des-heap-less [a : (& HeapEntry)] [b : (& HeapEntry)]) : bool
  (or (< a.time b.time) (and (= a.time b.time) (< a.seq b.seq))))

(define (des-heap-sift-up [heap : (&mut (Slice HeapEntry))] [start-idx : i64]) : unit
  (let
    [idx : i64 start-idx]
    [item : HeapEntry (array-ref heap idx)]
    (while (> idx 0)
      (let
        [parent : i64 (shr (- idx 1) 1)]
        (if (des-heap-less (& item) (& (array-ref heap parent)))
          (begin
            (set! (array-ref heap idx) (array-ref heap parent))
            (set! idx parent))
          (break))))
    (set! (array-ref heap idx) item)))

(define (des-heap-sift-down
  [heap : (&mut (Slice HeapEntry))]
  [len : i64]
  [start-idx : i64]) : unit
  (let
    [idx : i64 start-idx]
    [item : HeapEntry (array-ref heap idx)]
    (while true
      (let
        [left : i64 (+ (shl idx 1) 1)]
        (when (>= left len) (break))
        (let
          [best : i64 left]
          [right : i64 (+ left 1)]
          (when
            (and
              (< right len)
              (des-heap-less
                (& (array-ref heap right))
                (& (array-ref heap left))))
            (set! best right))
          (if (des-heap-less (& (array-ref heap best)) (& item))
            (begin
              (set! (array-ref heap idx) (array-ref heap best))
              (set! idx best))
            (break)))))
    (set! (array-ref heap idx) item)))

(define (des-schedule
  [sim : (&mut SimState)]
  [heap : (&mut (Slice HeapEntry))]
  [ev-time : i64]
  [ev : Event]) : unit
  (when
    (< ev-time sim.clock)
    (io.panic "sim_des_events: scheduled event in the past"))
  (when
    (>= sim.heap-len sim.heap-cap)
    (io.panic "sim_des_events: event heap overflow"))
  (let
    [seq : u64 sim.next-seq]
    [idx : i64 sim.heap-len]
    (set! sim.next-seq (+ seq 1))
    (set! sim.heap-len (+ idx 1))
    (set! (array-ref heap idx) (HeapEntry ev-time seq ev))
    (des-heap-sift-up heap idx)))

(define (des-heap-pop [sim : (&mut SimState)] [heap : (&mut (Slice HeapEntry))]) : HeapEntry
  (when (<= sim.heap-len 0) (io.panic "sim_des_events: pop from empty heap"))
  (let
    [root : HeapEntry (array-ref heap 0)]
    [new-len : i64 (- sim.heap-len 1)]
    (set! sim.heap-len new-len)
    (when
      (> new-len 0)
      (set! (array-ref heap 0) (array-ref heap new-len))
      (des-heap-sift-down heap new-len 0))
    root))

(define (des-ring-push [nd : (&mut SimNode)] [pkt : QueuedPkt]) : unit
  (when
    (or (>= nd.q-len nd.q-cap) (>= nd.q-len des-node-q-cap))
    (io.panic "sim_des_events: ring queue overflow"))
  (let
    [tail : i32 nd.q-tail]
    (set! (array-ref nd.ring (cast tail : i64)) pkt)
    (set! nd.q-tail (bit-and (+ tail 1) (- des-node-q-cap 1)))
    (set! nd.q-len (+ nd.q-len 1))
    (when (> nd.q-len nd.q-max-seen) (set! nd.q-max-seen nd.q-len))))

(define (des-ring-pop [nd : (&mut SimNode)]) : QueuedPkt
  (when (<= nd.q-len 0) (io.panic "sim_des_events: ring queue underflow"))
  (let
    [head : i32 nd.q-head]
    [pkt : QueuedPkt (array-ref nd.ring (cast head : i64))]
    (set! nd.q-head (bit-and (+ head 1) (- des-node-q-cap 1)))
    (set! nd.q-len (- nd.q-len 1))
    pkt))

(define (des-select-out-port [nd : (& SimNode)] [meta : u32]) : i32
  (let
    [deg : i32 nd.out-degree]
    (when (<= deg 0) (return -1))
    (let
      [dst : i32 (des-meta-dst meta)]
      [flow : i32 (des-meta-flow meta)]
      [start : i32 (% (+ (+ dst flow) nd.rr-cursor) deg)]
      [best-port : i32 -1]
      [best-score : i32 1000000000]
      [off : i32 0]
      (while (< off deg)
        (let
          [p : i32 (% (+ start off) deg)]
          [bit : u32 (shl (cast 1 : u32) (cast p : u32))]
          (when
            (= (bit-and nd.paused-ports bit) 0)
            (let
              [score : i32
                (+ (array-ref nd.out-weights (cast p : i64)) (* off 3))]
              (when
                (!= (bit-and nd.degraded-ports bit) 0)
                (set! score (+ score 64)))
              (when
                (< score best-score)
                (set! best-score score)
                (set! best-port p)))))
        (set! off (+ off 1)))
      best-port)))

(define (des-compute-tx-delay
  [nd : (& SimNode)]
  [port : i32]
  [size-bytes : i32]
  [prio : i32]) : i64
  (let
    [base : i64 (cast nd.link-rate-ticks : i64)]
    [serial : i64 (/ (cast size-bytes : i64) 64)]
    [prio-bonus : i64
      (if (= prio 0)
        0
        (cast prio : i64))]
    [w-term : i64
      (cast (shr (array-ref nd.out-weights (cast port : i64)) 2) : i64)]
    [delay : i64 (+ (+ (+ base serial) prio-bonus) w-term)]
    (when
      (!= (bit-and nd.degraded-ports (shl (cast 1 : u32) (cast port : u32))) 0)
      (set! delay (+ delay 14)))
    (if (< delay 2)
      2
      delay)))

(define (des-emit-backpressure
  [sim : (&mut SimState)]
  [nodes : (& nodes (Slice SimNode))]
  [heap : (&mut (Slice HeapEntry))]
  [now : i64]
  [node-id : i32]
  [paused : i32]) : unit
  (let
    [nd : (& nodes SimNode) (& (array-ref nodes (cast node-id : i64)))]
    [in-deg : i32 nd.in-degree]
    [q-depth : i32 nd.q-len]
    [i : i32 0]
    (while (< i in-deg)
      (let
        [up : i32 (array-ref nd.in-nodes (cast i : i64))]
        (des-schedule
          sim
          heap
          (+ now 1)
          (BackpressureSignal up node-id paused q-depth)))
      (set! i (+ i 1)))))

(define (des-schedule-credit-return
  [sim : (&mut SimState)]
  [heap : (&mut (Slice HeapEntry))]
  [now : i64]
  [target-node : i32]
  [from-node : i32]
  [pkt-id : u64]) : unit
  (when
    (>= target-node 0)
    (let
      [wseq : i32 sim.window-seq]
      (set! sim.window-seq (+ wseq 1))
      (des-schedule
        sim
        heap
        (+ now 2)
        (CreditGrant target-node from-node 1 wseq (bit-xor pkt-id 0x5a5a5a5a))))))

(define (des-try-start-tx-on-node
  [sim : (&mut SimState)]
  [nd : (&mut SimNode)]
  [heap : (&mut (Slice HeapEntry))]
  [now : i64]
  [node-id : i32]) : i32
  (when (<= nd.q-len 0) (return -1))
  (when (!= (bit-and nd.state-flags des-flag-link-busy) 0) (return -1))
  (when (<= nd.credits 0) (return -1))
  (when (<= nd.out-degree 0) (return -1))
  (let
    [all-mask : u32 (- (shl (cast 1 : u32) (cast nd.out-degree : u32)) 1)]
    (when (= (bit-and nd.paused-ports all-mask) all-mask) (return -1)))
  (let
    [peek-meta : u32 (array-ref nd.ring (cast nd.q-head : i64)).meta]
    [port : i32 (des-select-out-port nd peek-meta)]
    (when (< port 0) (return -1))
    (let
      [pkt : QueuedPkt (des-ring-pop nd)]
      [q-wait : i64 (- now pkt.enq-time)]
      [next-node : i32 (array-ref nd.out-nodes (cast port : i64))]
      [prio : i32 (des-meta-prio pkt.meta)]
      [tx-delay : i64 (des-compute-tx-delay nd port pkt.size-bytes prio)]
      [clear-bp : i32 0]
      (set! sim.total-queued (- sim.total-queued 1))
      (when (< q-wait 0) (io.panic "sim_des_events: negative queue wait"))
      (set! nd.q-delay-sum (+ nd.q-delay-sum q-wait))
      (set! nd.rr-cursor (bit-and (+ nd.rr-cursor 1) 255))
      (set! nd.credits (- nd.credits 1))
      (set! nd.state-flags (bit-or nd.state-flags des-flag-link-busy))
      (set! nd.busy-until (+ now tx-delay))
      (when
        (and
          (!= (bit-and nd.state-flags des-flag-bp-active) 0)
          (<= nd.q-len nd.q-low-water))
        (set!
          nd.state-flags
          (bit-and nd.state-flags (bit-not des-flag-bp-active)))
        (set! clear-bp 1))
      (set! sim.in-tx-events (+ sim.in-tx-events 1))
      (des-schedule
        sim
        heap
        (+ now tx-delay)
        (LinkTxComplete
          node-id
          next-node
          pkt.size-bytes
          pkt.meta
          pkt.pkt-id
          pkt.birth-time))
      (when
        (>= pkt.prev-hop 0)
        (des-schedule-credit-return
          sim
          heap
          now
          pkt.prev-hop
          node-id
          pkt.pkt-id))
      clear-bp)))

(define (des-try-start-tx
  [sim : (&mut SimState)]
  [nodes : (&mut (Slice SimNode))]
  [heap : (&mut (Slice HeapEntry))]
  [now : i64]
  [node-id : i32]) : bool
  (let
    [rc : i32
      (des-try-start-tx-on-node
        sim
        (&mut (array-ref nodes (cast node-id : i64)))
        heap
        now
        node-id)]
    (when
      (= rc 1)
      (des-emit-backpressure
        sim
        (slice-view nodes 0 (length nodes))
        heap
        now
        node-id
        0))
    (>= rc 0)))

(define (des-handle-drop-or-retry
  [sim : (&mut SimState)]
  [nodes : (&mut nodes (Slice SimNode))]
  [heap : (&mut (Slice HeapEntry))]
  [now : i64]
  [node-id : i32]
  [size-bytes : i32]
  [meta : u32]
  [pkt-id : u64]
  [birth-time : i64]
  [reason : i32]) : unit
  (let
    [nd : (&mut nodes SimNode) (&mut (array-ref nodes (cast node-id : i64)))]
    [retries : i32 (des-meta-retries meta)]
    [src-node : i32 (des-meta-src meta)]
    [dst-node : i32 (des-meta-dst meta)]
    [flow-id : i32 (des-meta-flow meta)]
    [prio : i32 (des-meta-prio meta)]
    [max-retries : i32
      (cond [(= prio 3) 1] [(= prio 2) 2] [else des-max-retries])]
    [base-backoff : u32 (cast nd.retry-backoff : u32)]
    (set! nd.drop-count (+ nd.drop-count 1))
    (set!
      sim.checksum
      (des-mix
        sim.checksum
        (bit-xor
          (bit-xor pkt-id (shl (cast node-id : u64) 32))
          (cast reason : u64))))
    (if (and (!= reason 2) (< retries max-retries))
      (let
        [next-retries : i32 (+ retries 1)]
        [new-meta : u32
          (des-pack-meta prio 6 next-retries 0 src-node dst-node flow-id)]
        [backoff : i64
          (+
            (cast (shl base-backoff (cast next-retries : u32)) : i64)
            (cast (bit-and (+ pkt-id (cast node-id : u64)) 15) : i64))]
        (set! sim.total-retries (+ sim.total-retries 1))
        (set! sim.in-retry-events (+ sim.in-retry-events 1))
        (des-schedule
          sim
          heap
          (+ now backoff)
          (RetryTimer src-node dst-node size-bytes new-meta pkt-id birth-time)))
      (let
        [drop-lat : i64 (- now birth-time)]
        (set! sim.total-dropped (+ sim.total-dropped 1))
        (set! sim.in-flight (- sim.in-flight 1))
        (when (< drop-lat 0) (io.panic "sim_des_events: negative drop latency"))
        (des-schedule
          sim
          heap
          (+ now 3)
          (AckFeedback src-node node-id des-ack-nack flow-id pkt-id drop-lat))))))

(define (des-enqueue-on-node
  [sim : (&mut SimState)]
  [nd : (&mut SimNode)]
  [now : i64]
  [prev-hop : i32]
  [size-bytes : i32]
  [meta : u32]
  [pkt-id : u64]
  [birth-time : i64]
  [hop-count : i32]) : i32
  (when (>= nd.q-len nd.q-cap) (return -1))
  (des-ring-push
    nd
    (QueuedPkt pkt-id birth-time now prev-hop size-bytes meta hop-count))
  (set! sim.total-queued (+ sim.total-queued 1))
  (if (and
    (> nd.in-degree 0)
    (= (bit-and nd.state-flags des-flag-bp-active) 0)
    (>= nd.q-len nd.q-high-water))
    (begin
      (set! nd.state-flags (bit-or nd.state-flags des-flag-bp-active))
      1)
    0))

(define (des-enqueue-or-drop
  [sim : (&mut SimState)]
  [nodes : (&mut (Slice SimNode))]
  [heap : (&mut (Slice HeapEntry))]
  [now : i64]
  [node-id : i32]
  [prev-hop : i32]
  [size-bytes : i32]
  [meta : u32]
  [pkt-id : u64]
  [birth-time : i64]
  [hop-count : i32]) : unit
  (let
    [rc : i32
      (des-enqueue-on-node
        sim
        (&mut (array-ref nodes (cast node-id : i64)))
        now
        prev-hop
        size-bytes
        meta
        pkt-id
        birth-time
        hop-count)]
    (if (< rc 0)
      (des-handle-drop-or-retry
        sim
        nodes
        heap
        now
        node-id
        size-bytes
        meta
        pkt-id
        birth-time
        0)
      (begin
        (when
          (= rc 1)
          (des-emit-backpressure
            sim
            (slice-view nodes 0 (length nodes))
            heap
            now
            node-id
            1))
        (let
          [_ : bool (des-try-start-tx sim nodes heap now node-id)]
          unit)))))

(define (des-build-next-gen-event
  [sim : (&mut SimState)]
  [flows : (& flows (Slice FlowState))]
  [now : i64]
  [src-node : i32]
  [out-next-time : (&mut TimeSlot)]) : Event
  (set! sim.rng (des-next-rng sim.rng))
  (let
    [r : u64 sim.rng]
    [f-per-src-raw : i64 (/ sim.num-flows sim.n-src)]
    [f-per-src : i64
      (if (< f-per-src-raw 1)
        1
        f-per-src-raw)]
    [flow-id : i32
      (cast
        (+
          (* (cast src-node : i64) f-per-src)
          (cast (% (shr r 20) (cast f-per-src : u64)) : i64))
        : i32)]
    (when
      (>= (cast flow-id : i64) sim.num-flows)
      (set! flow-id (cast (% (cast src-node : i64) sim.num-flows) : i32)))
    (let
      [fl : (& flows FlowState) (& (array-ref flows (cast flow-id : i64)))]
      [sz : i32 (+ fl.base-size (cast (bit-and (shr r 32) 511) : i32))]
      [burst : bool (< (bit-and sim.total-sent 127) 76)]
      [cwnd-term : i64
        (if (>= fl.cwnd 16)
          0
          (cast (- 16 fl.cwnd) : i64))]
      [gap : i64
        (if burst
          (+ (+ 2 (cast (bit-and (shr r 12) 3) : i64)) (shr cwnd-term 3))
          (+ (+ 18 (cast (bit-and (shr r 12) 15) : i64)) (shr cwnd-term 1)))]
      [next-t : i64 (+ now gap)]
      (set! out-next-time.val next-t)
      (PacketGenerate src-node fl.dst-node flow-id sz r next-t))))

(define (des-handle-packet-generate
  [sim : (&mut SimState)]
  [nodes : (&mut (Slice SimNode))]
  [flows : (&mut flows (Slice FlowState))]
  [heap : (&mut (Slice HeapEntry))]
  [now : i64]
  [src-node : i32]
  [dst-node : i32]
  [flow-id : i32]
  [size-bytes : i32]
  [payload-seed : u64]
  [birth-time : i64]) : unit
  (let
    [pkt-id : u64 sim.next-pkt-id]
    [prio : i32
      (let
        [fl : (&mut flows FlowState)
          (&mut (array-ref flows (cast flow-id : i64)))]
        (set! fl.sent (+ fl.sent 1))
        (set! fl.inflight-est (+ fl.inflight-est 1))
        fl.prio)]
    (set! sim.next-pkt-id (+ pkt-id 1))
    (set! sim.total-sent (+ sim.total-sent 1))
    (set! sim.in-flight (+ sim.in-flight 1))
    (let
      [meta : u32 (des-pack-meta prio 6 0 0 src-node dst-node flow-id)]
      (set!
        sim.checksum
        (des-mix sim.checksum (bit-xor pkt-id (bit-and payload-seed 0xffff))))
      (des-enqueue-or-drop
        sim
        nodes
        heap
        now
        src-node
        -1
        size-bytes
        meta
        pkt-id
        birth-time
        0))
    (when
      (> sim.gen-remaining 0)
      (set! sim.gen-remaining (- sim.gen-remaining 1))
      (let
        [next-time : TimeSlot (TimeSlot now)]
        [next-gen : Event
          (des-build-next-gen-event
            sim
            (slice-view flows 0 (length flows))
            now
            src-node
            (&mut next-time))]
        (des-schedule sim heap next-time.val next-gen)))))

(define (des-handle-sink-delivery
  [sim : (&mut SimState)]
  [nd : (&mut SimNode)]
  [heap : (&mut (Slice HeapEntry))]
  [now : i64]
  [sink-id : i32]
  [from-node : i32]
  [size-bytes : i32]
  [meta : u32]
  [pkt-id : u64]
  [birth-time : i64]) : unit
  (set! nd.rx-count (+ nd.rx-count 1))
  (set! nd.bytes-fwd (+ nd.bytes-fwd (cast size-bytes : i64)))
  (set! sim.total-delivered (+ sim.total-delivered 1))
  (set! sim.in-flight (- sim.in-flight 1))
  (let
    [e2e : i64 (- now birth-time)]
    [src-node : i32 (des-meta-src meta)]
    [flow-id : i32 (des-meta-flow meta)]
    [ecn : i32 (des-meta-ecn meta)]
    [status : i32
      (if (!= ecn 0)
        des-ack-ecn
        des-ack-ok)]
    (when (< e2e 0) (io.panic "sim_des_events: negative end-to-end latency"))
    (set! nd.q-delay-sum (+ nd.q-delay-sum e2e))
    (set! sim.checksum (des-mix sim.checksum pkt-id))
    (set!
      sim.checksum
      (des-mix
        sim.checksum
        (bit-xor
          (bit-xor (cast e2e : u64) (shl (cast sink-id : u64) 24))
          (cast meta : u64))))
    (des-schedule-credit-return sim heap now from-node sink-id pkt-id)
    (des-schedule
      sim
      heap
      (+ now 4)
      (AckFeedback src-node sink-id status flow-id pkt-id e2e))))

(define (des-handle-packet-arrive
  [sim : (&mut SimState)]
  [nodes : (&mut nodes (Slice SimNode))]
  [heap : (&mut (Slice HeapEntry))]
  [now : i64]
  [node-id : i32]
  [from-node : i32]
  [size-bytes : i32]
  [meta : u32]
  [pkt-id : u64]
  [birth-time : i64]) : unit
  (set! sim.in-transit-events (- sim.in-transit-events 1))
  (when
    (< sim.in-transit-events 0)
    (io.panic "sim_des_events: negative in-transit counter"))
  (let
    [q-len : i32 0]
    [q-cap : i32 0]
    [q-hi : i32 0]
    (let
      [nd : (&mut nodes SimNode) (&mut (array-ref nodes (cast node-id : i64)))]
      (when
        (= nd.role des-role-sink)
        (des-handle-sink-delivery
          sim
          nd
          heap
          now
          node-id
          from-node
          size-bytes
          meta
          pkt-id
          birth-time)
        (return unit))
      (set! nd.rx-count (+ nd.rx-count 1))
      (set! q-len nd.q-len)
      (set! q-cap nd.q-cap)
      (set! q-hi nd.q-high-water))
    (let
      [ttl : i32 (des-meta-ttl meta)]
      (when
        (<= ttl 0)
        (des-schedule-credit-return sim heap now from-node node-id pkt-id)
        (des-handle-drop-or-retry
          sim
          nodes
          heap
          now
          node-id
          size-bytes
          meta
          pkt-id
          birth-time
          2)
        (return unit))
      (let
        [prio : i32 (des-meta-prio meta)]
        [retries : i32 (des-meta-retries meta)]
        [ecn : i32 (des-meta-ecn meta)]
        [src-node : i32 (des-meta-src meta)]
        [dst-node : i32 (des-meta-dst meta)]
        [flow-id : i32 (des-meta-flow meta)]
        (when
          (>= q-len q-hi)
          (set! ecn 1)
          (when
            (and
              (>= prio 2)
              (>= q-len (- q-cap 2))
              (= (bit-and (+ pkt-id (cast node-id : u64)) 3) 0))
            (des-schedule-credit-return sim heap now from-node node-id pkt-id)
            (des-handle-drop-or-retry
              sim
              nodes
              heap
              now
              node-id
              size-bytes
              meta
              pkt-id
              birth-time
              1)
            (return unit)))
        (let
          [next-meta : u32
            (des-pack-meta prio (- ttl 1) retries ecn src-node dst-node flow-id)]
          (when
            (>= q-len q-cap)
            (des-schedule-credit-return sim heap now from-node node-id pkt-id)
            (des-handle-drop-or-retry
              sim
              nodes
              heap
              now
              node-id
              size-bytes
              next-meta
              pkt-id
              birth-time
              0)
            (return unit))
          (des-enqueue-or-drop
            sim
            nodes
            heap
            now
            node-id
            from-node
            size-bytes
            next-meta
            pkt-id
            birth-time
            (- 6 ttl)))))))

(define (des-handle-link-tx-complete
  [sim : (&mut SimState)]
  [nodes : (&mut nodes (Slice SimNode))]
  [heap : (&mut (Slice HeapEntry))]
  [now : i64]
  [node-id : i32]
  [next-node : i32]
  [size-bytes : i32]
  [meta : u32]
  [pkt-id : u64]
  [birth-time : i64]) : unit
  (set! sim.in-tx-events (- sim.in-tx-events 1))
  (when
    (< sim.in-tx-events 0)
    (io.panic "sim_des_events: negative in-tx counter"))
  (let
    [prop : i64
      (let
        [nd : (&mut nodes SimNode)
          (&mut (array-ref nodes (cast node-id : i64)))]
        (set!
          nd.state-flags
          (bit-and nd.state-flags (bit-not des-flag-link-busy)))
        (set! nd.tx-count (+ nd.tx-count 1))
        (set! nd.bytes-fwd (+ nd.bytes-fwd (cast size-bytes : i64)))
        (+
          (cast nd.prop-delay-ticks : i64)
          (cast (bit-and (bit-xor pkt-id (cast next-node : u64)) 3) : i64)))]
    [q-len : i32 (array-ref nodes (cast node-id : i64)).q-len]
    (set! sim.in-transit-events (+ sim.in-transit-events 1))
    (des-schedule
      sim
      heap
      (+ now prop)
      (PacketArrive next-node node-id size-bytes meta pkt-id birth-time))
    (cond
      [(>= q-len 4)
        (des-schedule
          sim
          heap
          now
          (QueueDrain node-id 2 des-drain-tx-done next-node))]
      [(> q-len 0)
        (let
          [_ : bool (des-try-start-tx sim nodes heap now node-id)]
          unit)]
      [else unit])))

(define (des-handle-queue-drain
  [sim : (&mut SimState)]
  [nodes : (&mut (Slice SimNode))]
  [heap : (&mut (Slice HeapEntry))]
  [now : i64]
  [node-id : i32]
  [budget : i32]
  [reason : i32]
  [trigger-node : i32]) : unit
  (set! sim.total-drains (+ sim.total-drains 1))
  (set!
    sim.checksum
    (des-mix
      sim.checksum
      (bit-xor
        (bit-xor
          (bit-xor (shl (cast node-id : u64) 16) (shl (cast reason : u64) 8))
          (cast budget : u64))
        (shl (cast trigger-node : u64) 24))))
  (when
    (> budget 0)
    (let
      [_ : bool (des-try-start-tx sim nodes heap now node-id)]
      unit)))

(define (des-handle-backpressure-signal
  [sim : (&mut SimState)]
  [nodes : (&mut nodes (Slice SimNode))]
  [heap : (&mut (Slice HeapEntry))]
  [now : i64]
  [target-node : i32]
  [source-node : i32]
  [paused : i32]
  [q-depth : i32]) : unit
  (set! sim.total-bp-signals (+ sim.total-bp-signals 1))
  (let
    [nd : (&mut nodes SimNode)
      (&mut (array-ref nodes (cast target-node : i64)))]
    [port : i32 -1]
    [p : i32 0]
    (while (< p nd.out-degree)
      (when
        (= (array-ref nd.out-nodes (cast p : i64)) source-node)
        (set! port p)
        (break))
      (set! p (+ p 1)))
    (when
      (< port 0)
      (io.panic "sim_des_events: backpressure from unknown downstream port"))
    (let
      [bit : u32 (shl (cast 1 : u32) (cast port : u32))]
      (if (!= paused 0)
        (begin
          (set! nd.paused-ports (bit-or nd.paused-ports bit))
          (set! nd.bp-pause-rx (+ nd.bp-pause-rx 1)))
        (begin
          (set! nd.paused-ports (bit-and nd.paused-ports (bit-not bit)))
          (when
            (and
              (> nd.q-len 0)
              (= (bit-and nd.state-flags des-flag-link-busy) 0))
            (des-schedule
              sim
              heap
              (+ now 1)
              (QueueDrain target-node 1 des-drain-bp-clear source-node)))))))
  (set!
    sim.checksum
    (des-mix
      sim.checksum
      (bit-xor
        (bit-xor
          (bit-xor
            (shl (cast target-node : u64) 20)
            (shl (cast source-node : u64) 8))
          (shl (cast paused : u64) 4))
        (cast q-depth : u64)))))

(define (des-handle-credit-grant
  [sim : (&mut SimState)]
  [nodes : (&mut nodes (Slice SimNode))]
  [heap : (&mut (Slice HeapEntry))]
  [now : i64]
  [target-node : i32]
  [from-node : i32]
  [credits-delta : i32]
  [window-seq : i32]
  [flow-tag : u64]) : unit
  (set! sim.total-credit-grants (+ sim.total-credit-grants 1))
  (let
    [action : i32 0]
    (let
      [nd : (&mut nodes SimNode)
        (&mut (array-ref nodes (cast target-node : i64)))]
      [old-credits : i32 nd.credits]
      (set! nd.credit-grants-rx (+ nd.credit-grants-rx 1))
      (set! nd.credits (+ nd.credits credits-delta))
      (when
        (> nd.credits nd.max-credits)
        (io.panic "sim_des_events: credit overflow"))
      (set!
        sim.checksum
        (des-mix
          sim.checksum
          (bit-xor
            (bit-xor
              (bit-xor
                (bit-and flow-tag 0xffff)
                (shl (cast target-node : u64) 16))
              (shl (cast from-node : u64) 24))
            (cast window-seq : u64))))
      (when
        (and (> nd.q-len 0) (= (bit-and nd.state-flags des-flag-link-busy) 0))
        (set!
          action
          (if (= old-credits 0)
            1
            2))))
    (cond
      [(= action 1)
        (des-schedule
          sim
          heap
          now
          (QueueDrain target-node 1 des-drain-credit-wake from-node))]
      [(= action 2)
        (let
          [_ : bool (des-try-start-tx sim nodes heap now target-node)]
          unit)]
      [else unit])))

(define (des-handle-retry-timer
  [sim : (&mut SimState)]
  [nodes : (&mut nodes (Slice SimNode))]
  [heap : (&mut (Slice HeapEntry))]
  [now : i64]
  [node-id : i32]
  [dst-node : i32]
  [size-bytes : i32]
  [meta : u32]
  [pkt-id : u64]
  [birth-time : i64]) : unit
  (set! sim.in-retry-events (- sim.in-retry-events 1))
  (when
    (< sim.in-retry-events 0)
    (io.panic "sim_des_events: negative in-retry counter"))
  (set! sim.total-retry-fires (+ sim.total-retry-fires 1))
  (let
    [nd : (&mut nodes SimNode) (&mut (array-ref nodes (cast node-id : i64)))]
    (set! nd.retry-count (+ nd.retry-count 1)))
  (set!
    sim.checksum
    (des-mix
      sim.checksum
      (bit-xor (bit-xor pkt-id (shl (cast dst-node : u64) 12)) (cast now : u64))))
  (des-enqueue-or-drop
    sim
    nodes
    heap
    now
    node-id
    -1
    size-bytes
    meta
    pkt-id
    birth-time
    0))

(define (des-handle-ack-feedback
  [sim : (&mut SimState)]
  [flows : (&mut flows (Slice FlowState))]
  [src-node : i32]
  [sink-node : i32]
  [status : i32]
  [flow-id : i32]
  [pkt-id : u64]
  [e2e-latency : i64]) : unit
  (set! sim.total-acks (+ sim.total-acks 1))
  (let
    [fl : (&mut flows FlowState) (&mut (array-ref flows (cast flow-id : i64)))]
    (when (> fl.inflight-est 0) (set! fl.inflight-est (- fl.inflight-est 1)))
    (cond
      [(= status des-ack-ok)
        (set! fl.acked (+ fl.acked 1))
        (set! fl.rtt-sum (+ fl.rtt-sum e2e-latency))
        (when (< fl.cwnd 32) (set! fl.cwnd (+ fl.cwnd 1)))]
      [(= status des-ack-ecn)
        (set! fl.acked (+ fl.acked 1))
        (set! fl.ecn-marks (+ fl.ecn-marks 1))
        (set! fl.rtt-sum (+ fl.rtt-sum e2e-latency))
        (set!
          fl.cwnd
          (if (> fl.cwnd 4)
            (shr fl.cwnd 1)
            2))]
      [else
        (set! fl.nacked (+ fl.nacked 1))
        (set!
          fl.cwnd
          (if (> fl.cwnd 2)
            (shr fl.cwnd 1)
            1))])
    (set!
      sim.checksum
      (des-mix
        sim.checksum
        (bit-xor
          (bit-xor
            (bit-xor
              (bit-xor pkt-id (shl (cast src-node : u64) 8))
              (shl (cast sink-node : u64) 16))
            (shl (cast fl.cwnd : u64) 24))
          (cast status : u64))))))

(define (des-handle-link-flap
  [sim : (&mut SimState)]
  [nodes : (&mut nodes (Slice SimNode))]
  [heap : (&mut (Slice HeapEntry))]
  [now : i64]
  [node-id : i32]
  [port-idx : i32]
  [degraded : i32]
  [extra-delay : i32]) : unit
  (set! sim.total-link-flaps (+ sim.total-link-flaps 1))
  (let
    [bit : u32 (shl (cast 1 : u32) (cast port-idx : u32))]
    (if (!= degraded 0)
      (begin
        (let
          [nd : (&mut nodes SimNode)
            (&mut (array-ref nodes (cast node-id : i64)))]
          (when
            (= (bit-and nd.degraded-ports bit) 0)
            (set! nd.degraded-ports (bit-or nd.degraded-ports bit))
            (set!
              (array-ref nd.out-weights (cast port-idx : i64))
              (+ (array-ref nd.out-weights (cast port-idx : i64)) extra-delay))))
        (des-schedule
          sim
          heap
          (+ now 180)
          (LinkFlap node-id port-idx 0 extra-delay)))
      (begin
        (let
          [nd : (&mut nodes SimNode)
            (&mut (array-ref nodes (cast node-id : i64)))]
          (when
            (!= (bit-and nd.degraded-ports bit) 0)
            (set! nd.degraded-ports (bit-and nd.degraded-ports (bit-not bit)))
            (set!
              (array-ref nd.out-weights (cast port-idx : i64))
              (- (array-ref nd.out-weights (cast port-idx : i64)) extra-delay))))
        (when
          (> sim.gen-remaining 0)
          (set! sim.rng (des-next-rng sim.rng))
          (let
            [span : i64 (+ sim.n-edge sim.n-core)]
            [next-nd : i32
              (cast
                (+
                  sim.edge-base
                  (cast (% (shr sim.rng 16) (cast span : u64)) : i64))
                : i32)]
            [deg : i32 (array-ref nodes (cast next-nd : i64)).out-degree]
            [next-port : i32 (cast (% (shr sim.rng 40) (cast deg : u64)) : i32)]
            [delay : i32 (+ 12 (cast (bit-and (shr sim.rng 48) 15) : i32))]
            (des-schedule
              sim
              heap
              (+ now 420)
              (LinkFlap next-nd next-port 1 delay)))))))
  (set!
    sim.checksum
    (des-mix
      sim.checksum
      (bit-xor
        (bit-xor
          (bit-xor (shl (cast node-id : u64) 16) (shl (cast port-idx : u64) 8))
          (shl (cast degraded : u64) 4))
        (cast now : u64)))))

(define (des-verify-invariants
  [sim : (& SimState)]
  [nodes : (& nodes (Slice SimNode))]
  [final-drain : bool]) : unit
  (when
    (!=
      sim.total-sent
      (+ (+ sim.total-delivered sim.total-dropped) sim.in-flight))
    (io.panic "sim_des_events: packet conservation invariant failed"))
  (let
    [parts : i64
      (+
        (+ (+ sim.total-queued sim.in-transit-events) sim.in-tx-events)
        sim.in-retry-events)]
    [q-sum : i64 0]
    [i : i64 0]
    (when
      (!= sim.in-flight parts)
      (io.panic "sim_des_events: in-flight decomposition invariant failed"))
    (while (< i sim.num-nodes)
      (let
        [nd : (& nodes SimNode) (& (array-ref nodes i))]
        (when
          (or (< nd.q-len 0) (> nd.q-len nd.q-cap) (> nd.q-cap des-node-q-cap))
          (io.panic "sim_des_events: node queue bounds violated"))
        (when
          (or
            (< nd.q-head 0)
            (>= nd.q-head des-node-q-cap)
            (< nd.q-tail 0)
            (>= nd.q-tail des-node-q-cap))
          (io.panic "sim_des_events: ring indices out of bounds"))
        (when
          (!= (bit-and (+ nd.q-head nd.q-len) (- des-node-q-cap 1)) nd.q-tail)
          (io.panic "sim_des_events: ring head/tail/len mismatch"))
        (when
          (or (< nd.credits 0) (> nd.credits nd.max-credits))
          (io.panic "sim_des_events: node credit bounds violated"))
        (when
          final-drain
          (when
            (or
              (!= nd.q-len 0)
              (!= nd.credits nd.max-credits)
              (!= nd.paused-ports 0)
              (!= nd.degraded-ports 0)
              (!= nd.state-flags 0))
            (io.panic "sim_des_events: node not cleanly drained at epoch end")))
        (set! q-sum (+ q-sum (cast nd.q-len : i64))))
      (set! i (+ i 1)))
    (when
      (!= q-sum sim.total-queued)
      (io.panic "sim_des_events: total queued sum mismatch"))
    (when
      final-drain
      (when
        (or
          (!= sim.heap-len 0)
          (!= sim.in-flight 0)
          (<= sim.total-delivered 0)
          (<= sim.total-dropped 0)
          (<= sim.total-retries 0)
          (<= sim.total-bp-signals 0)
          (<= sim.total-credit-grants 0)
          (<= sim.total-link-flaps 0)
          (<= sim.total-probes 0)
          (<= sim.total-drains 0)
          (<= sim.total-acks 0))
        (io.panic "sim_des_events: epoch drain or activity invariant failed")))))

(define (des-handle-stats-probe
  [sim : (&mut SimState)]
  [nodes : (& nodes (Slice SimNode))]
  [heap : (&mut (Slice HeapEntry))]
  [now : i64]
  [epoch : i32]
  [stride : i32]
  [probe-salt : u64]) : unit
  (set! sim.total-probes (+ sim.total-probes 1))
  (des-verify-invariants sim nodes false)
  (let
    [h : u64
      (bit-xor
        (bit-xor (bit-xor sim.checksum probe-salt) (shl (cast epoch : u64) 32))
        (cast now : u64))]
    [step : i64
      (if (> stride 0)
        (cast stride : i64)
        1)]
    [i : i64 0]
    (while (< i sim.num-nodes)
      (let
        [nd : (& nodes SimNode) (& (array-ref nodes i))]
        (set!
          h
          (des-mix
            h
            (bit-xor
              (bit-xor
                (bit-xor (cast nd.q-len : u64) (shl (cast nd.credits : u64) 8))
                (shl (cast nd.rx-count : u64) 16))
              (shl (cast nd.drop-count : u64) 32)))))
      (set! i (+ i step)))
    (set! sim.checksum h)
    (when
      (> sim.gen-remaining 0)
      (des-schedule
        sim
        heap
        (+ now 2200)
        (StatsProbe epoch stride (+ probe-salt 0x9e3779b97f4a7c15))))))

(define (des-dispatch-event
  [sim : (&mut SimState)]
  [nodes : (&mut (Slice SimNode))]
  [flows : (&mut (Slice FlowState))]
  [heap : (&mut (Slice HeapEntry))]
  [now : i64]
  [ev : Event]) : unit
  (match ev
    [(PacketGenerate
        src-node
        dst-node
        flow-id
        size-bytes
        payload-seed
        birth-time)
      (des-handle-packet-generate
        sim
        nodes
        flows
        heap
        now
        src-node
        dst-node
        flow-id
        size-bytes
        payload-seed
        birth-time)]
    [(PacketArrive node-id from-node size-bytes meta pkt-id birth-time)
      (des-handle-packet-arrive
        sim
        nodes
        heap
        now
        node-id
        from-node
        size-bytes
        meta
        pkt-id
        birth-time)]
    [(LinkTxComplete node-id next-node size-bytes meta pkt-id birth-time)
      (des-handle-link-tx-complete
        sim
        nodes
        heap
        now
        node-id
        next-node
        size-bytes
        meta
        pkt-id
        birth-time)]
    [(QueueDrain node-id budget reason trigger-node)
      (des-handle-queue-drain
        sim
        nodes
        heap
        now
        node-id
        budget
        reason
        trigger-node)]
    [(BackpressureSignal target-node source-node paused q-depth)
      (des-handle-backpressure-signal
        sim
        nodes
        heap
        now
        target-node
        source-node
        paused
        q-depth)]
    [(CreditGrant target-node from-node credits-delta window-seq flow-tag)
      (des-handle-credit-grant
        sim
        nodes
        heap
        now
        target-node
        from-node
        credits-delta
        window-seq
        flow-tag)]
    [(RetryTimer node-id dst-node size-bytes meta pkt-id birth-time)
      (des-handle-retry-timer
        sim
        nodes
        heap
        now
        node-id
        dst-node
        size-bytes
        meta
        pkt-id
        birth-time)]
    [(AckFeedback src-node sink-node status flow-id pkt-id e2e-latency)
      (des-handle-ack-feedback
        sim
        flows
        src-node
        sink-node
        status
        flow-id
        pkt-id
        e2e-latency)]
    [(LinkFlap node-id port-idx degraded extra-delay)
      (des-handle-link-flap
        sim
        nodes
        heap
        now
        node-id
        port-idx
        degraded
        extra-delay)]
    [(StatsProbe epoch stride probe-salt)
      (des-handle-stats-probe
        sim
        (slice-view nodes 0 (length nodes))
        heap
        now
        epoch
        stride
        probe-salt)]))

(define (des-connect-layers
  [nodes : (&mut nodes (Slice SimNode))]
  [a-base : i64]
  [n-a : i64]
  [b-base : i64]
  [n-b : i64]
  [out-deg : i32]
  [base-weight : i32]) : unit
  (let
    [i : i64 0]
    (while (< i n-a)
      (let
        [u : i64 (+ a-base i)]
        [p : i32 0]
        (set! (array-ref nodes u).out-degree out-deg)
        (while (< p out-deg)
          (let
            [v : i64
              (+ b-base (% (+ (* i (cast out-deg : i64)) (cast p : i64)) n-b))]
            [w : i32
              (+
                base-weight
                (cast (bit-and (+ i (* (cast p : i64) 3)) 7) : i32))]
            (let
              [un : (&mut nodes SimNode) (&mut (array-ref nodes u))]
              (set! (array-ref un.out-nodes (cast p : i64)) (cast v : i32))
              (set! (array-ref un.out-weights (cast p : i64)) w))
            (let
              [vn : (&mut nodes SimNode) (&mut (array-ref nodes v))]
              [in-idx : i32 vn.in-degree]
              (when
                (>= in-idx 4)
                (io.panic "sim_des_events: topology in-degree overflow"))
              (set! (array-ref vn.in-nodes (cast in-idx : i64)) (cast u : i32))
              (set! vn.in-degree (+ in-idx 1))))
          (set! p (+ p 1))))
      (set! i (+ i 1)))))

(define (des-reset-node [nd : (&mut SimNode)] [id : i32] [role : i32]) : unit
  (set! nd.node-id id)
  (set! nd.role role)
  (set! nd.state-flags 0)
  (set! nd.paused-ports 0)
  (set! nd.degraded-ports 0)
  (set! nd.q-head 0)
  (set! nd.q-tail 0)
  (set! nd.q-len 0)
  (set! nd.q-max-seen 0)
  (set! nd.out-degree 0)
  (set! nd.in-degree 0)
  (set! nd.rr-cursor (bit-and id 7))
  (set! nd.busy-until 0)
  (set! nd.rx-count 0)
  (set! nd.tx-count 0)
  (set! nd.drop-count 0)
  (set! nd.retry-count 0)
  (set! nd.credit-grants-rx 0)
  (set! nd.bp-pause-rx 0)
  (set! nd.bytes-fwd 0)
  (set! nd.q-delay-sum 0)
  (let
    [k : i64 0]
    (while (< k 4)
      (set! (array-ref nd.out-nodes k) -1)
      (set! (array-ref nd.out-weights k) 0)
      (set! (array-ref nd.in-nodes k) -1)
      (set! k (+ k 1))))
  (cond
    [(= role des-role-source)
      (set! nd.q-cap 12)
      (set! nd.q-high-water 8)
      (set! nd.q-low-water 3)
      (set! nd.max-credits 10)
      (set! nd.link-rate-ticks 3)
      (set! nd.prop-delay-ticks 5)
      (set! nd.retry-backoff 10)]
    [(= role des-role-edge)
      (set! nd.q-cap 10)
      (set! nd.q-high-water 6)
      (set! nd.q-low-water 2)
      (set! nd.max-credits 8)
      (set! nd.link-rate-ticks 5)
      (set! nd.prop-delay-ticks 7)
      (set! nd.retry-backoff 12)]
    [(= role des-role-core)
      (set! nd.q-cap 8)
      (set! nd.q-high-water 5)
      (set! nd.q-low-water 2)
      (set! nd.max-credits 6)
      (set! nd.link-rate-ticks 9)
      (set! nd.prop-delay-ticks 9)
      (set! nd.retry-backoff 14)]
    [(= role des-role-egress)
      (set! nd.q-cap 10)
      (set! nd.q-high-water 6)
      (set! nd.q-low-water 2)
      (set! nd.max-credits 8)
      (set! nd.link-rate-ticks 6)
      (set! nd.prop-delay-ticks 6)
      (set! nd.retry-backoff 12)]
    [else
      (set! nd.q-cap 0)
      (set! nd.q-high-water 0)
      (set! nd.q-low-water 0)
      (set! nd.max-credits 0)
      (set! nd.link-rate-ticks 0)
      (set! nd.prop-delay-ticks 0)
      (set! nd.retry-backoff 12)])
  (set! nd.credits nd.max-credits))

(define (des-init-epoch
  [sim : (&mut SimState)]
  [nodes : (&mut (Slice SimNode))]
  [flows : (&mut flows (Slice FlowState))]
  [heap : (&mut (Slice HeapEntry))]
  [num-nodes : i64]
  [pkts-per-epoch : i64]
  [epoch : i32]) : unit
  (set! sim.clock 0)
  (set! sim.last-seq 0)
  (set! sim.next-seq 1)
  (set! sim.next-pkt-id (+ (* (+ (cast epoch : u64) 1) 1000000) 1))
  (set!
    sim.rng
    (bit-xor 0x243f6a8885a308d3 (* (cast epoch : u64) 0x9e3779b97f4a7c15)))
  (set! sim.heap-len 0)
  (set! sim.heap-cap des-heap-cap)
  (set! sim.num-nodes num-nodes)
  (set! sim.n-src (/ num-nodes 6))
  (set! sim.n-edge (/ num-nodes 4))
  (set! sim.n-core (/ num-nodes 4))
  (set! sim.n-egr (/ num-nodes 6))
  (set!
    sim.n-sink
    (- num-nodes (+ (+ (+ sim.n-src sim.n-edge) sim.n-core) sim.n-egr)))
  (set! sim.edge-base sim.n-src)
  (set! sim.core-base (+ sim.edge-base sim.n-edge))
  (set! sim.egr-base (+ sim.core-base sim.n-core))
  (set! sim.sink-base (+ sim.egr-base sim.n-egr))
  (set! sim.num-flows des-max-flows)
  (set!
    sim.gen-remaining
    (if (> pkts-per-epoch sim.n-src)
      (- pkts-per-epoch sim.n-src)
      0))
  (set! sim.total-sent 0)
  (set! sim.total-delivered 0)
  (set! sim.total-dropped 0)
  (set! sim.in-flight 0)
  (set! sim.total-queued 0)
  (set! sim.in-transit-events 0)
  (set! sim.in-tx-events 0)
  (set! sim.in-retry-events 0)
  (set! sim.total-retries 0)
  (set! sim.total-retry-fires 0)
  (set! sim.total-drains 0)
  (set! sim.total-bp-signals 0)
  (set! sim.total-credit-grants 0)
  (set! sim.total-acks 0)
  (set! sim.total-link-flaps 0)
  (set! sim.total-probes 0)
  (set! sim.events-processed 0)
  (set! sim.epoch epoch)
  (set! sim.window-seq 1)
  (let
    [i : i64 0]
    (while (< i num-nodes)
      (let
        [role : i32
          (cond
            [(< i sim.edge-base) des-role-source]
            [(< i sim.core-base) des-role-edge]
            [(< i sim.egr-base) des-role-core]
            [(< i sim.sink-base) des-role-egress]
            [else des-role-sink])]
        (des-reset-node (&mut (array-ref nodes i)) (cast i : i32) role))
      (set! i (+ i 1))))
  (des-connect-layers nodes 0 sim.n-src sim.edge-base sim.n-edge 3 4)
  (des-connect-layers
    nodes
    sim.edge-base
    sim.n-edge
    sim.core-base
    sim.n-core
    3
    6)
  (des-connect-layers
    nodes
    sim.core-base
    sim.n-core
    sim.egr-base
    sim.n-egr
    2
    10)
  (des-connect-layers nodes sim.egr-base sim.n-egr sim.sink-base sim.n-sink 2 5)
  (let
    [f-per-src-raw : i64 (/ sim.num-flows sim.n-src)]
    [f-per-src : i64
      (if (< f-per-src-raw 1)
        1
        f-per-src-raw)]
    [f : i64 0]
    [s : i64 0]
    (while (< f sim.num-flows)
      (let
        [fl : (&mut flows FlowState) (&mut (array-ref flows f))]
        (set! fl.sent 0)
        (set! fl.acked 0)
        (set! fl.nacked 0)
        (set! fl.ecn-marks 0)
        (set! fl.rtt-sum 0)
        (set! fl.cwnd (+ 12 (cast (bit-and f 7) : i32)))
        (set! fl.inflight-est 0)
        (set! fl.src-node (cast (% (/ f f-per-src) sim.n-src) : i32))
        (set!
          fl.dst-node
          (cast
            (+
              sim.sink-base
              (% (+ (* f 7) (* (cast epoch : i64) 3)) sim.n-sink))
            : i32))
        (set! fl.prio (cast (bit-and (+ f (cast epoch : i64)) 3) : i32))
        (set! fl.base-size (+ 192 (cast (* (bit-and f 7) 96) : i32))))
      (set! f (+ f 1)))
    (while (< s sim.n-src)
      (let
        [start-t : i64 (bit-and (+ (* s 3) (* (cast epoch : i64) 5)) 31)]
        [f-id : i32 (cast (% (* s f-per-src) sim.num-flows) : i32)]
        [fl : (& flows FlowState) (& (array-ref flows (cast f-id : i64)))]
        (des-schedule
          sim
          heap
          start-t
          (PacketGenerate
            (cast s : i32)
            fl.dst-node
            f-id
            fl.base-size
            (bit-xor sim.rng (* (cast s : u64) 131))
            start-t)))
      (set! s (+ s 1))))
  (des-schedule
    sim
    heap
    240
    (LinkFlap
      (cast (+ sim.core-base (% (cast epoch : i64) sim.n-core)) : i32)
      0
      1
      16))
  (des-schedule
    sim
    heap
    1800
    (StatsProbe epoch 4 (bit-xor 0x517cc1b727220a95 (cast epoch : u64)))))

(define (des-run-epoch
  [sim : (&mut SimState)]
  [nodes : (&mut nodes (Slice SimNode))]
  [flows : (&mut flows (Slice FlowState))]
  [heap : (&mut (Slice HeapEntry))]
  [num-nodes : i64]
  [pkts-per-epoch : i64]
  [epoch : i32]) : u64
  (des-init-epoch sim nodes flows heap num-nodes pkts-per-epoch epoch)
  (while (> sim.heap-len 0)
    (let
      [entry : HeapEntry (des-heap-pop sim heap)]
      (when
        (or
          (< entry.time sim.clock)
          (and (= entry.time sim.clock) (<= entry.seq sim.last-seq)))
        (io.panic "sim_des_events: non-monotonic event clock"))
      (set! sim.clock entry.time)
      (set! sim.last-seq entry.seq)
      (set! sim.events-processed (+ sim.events-processed 1))
      (des-dispatch-event sim nodes flows heap entry.time entry.ev)))
  (des-verify-invariants sim (slice-view nodes 0 (length nodes)) true)
  (let
    [acc : u64 sim.checksum]
    [i : i64 0]
    [f : i64 0]
    (set! acc (des-mix acc (cast sim.clock : u64)))
    (set! acc (des-mix acc (cast sim.total-sent : u64)))
    (set! acc (des-mix acc (cast sim.total-delivered : u64)))
    (set! acc (des-mix acc (cast sim.total-dropped : u64)))
    (set! acc (des-mix acc (cast sim.total-retries : u64)))
    (set! acc (des-mix acc (cast sim.total-bp-signals : u64)))
    (set! acc (des-mix acc (cast sim.total-credit-grants : u64)))
    (set! acc (des-mix acc (cast sim.events-processed : u64)))
    (while (< i num-nodes)
      (let
        [nd : (& nodes SimNode) (& (array-ref nodes i))]
        (set!
          acc
          (des-mix
            acc
            (bit-xor
              (bit-xor
                (cast nd.rx-count : u64)
                (shl (cast nd.tx-count : u64) 20))
              (shl (cast nd.q-max-seen : u64) 44))))
        (set!
          acc
          (des-mix
            acc
            (bit-xor (cast nd.bytes-fwd : u64) (cast nd.q-delay-sum : u64)))))
      (set! i (+ i 1)))
    (while (< f sim.num-flows)
      (let
        [fl : (& flows FlowState) (& (array-ref flows f))]
        (set!
          acc
          (des-mix
            acc
            (bit-xor
              (bit-xor
                (bit-xor (cast fl.acked : u64) (shl (cast fl.nacked : u64) 16))
                (shl (cast fl.ecn-marks : u64) 32))
              (cast fl.rtt-sum : u64)))))
      (set! f (+ f 1)))
    (set! sim.checksum acc)
    acc))

(define (des-make-empty-node) : SimNode
  (SimNode
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    (make-array i32 4)
    (make-array i32 4)
    (make-array i32 4)
    (make-array QueuedPkt 32)))

(define (des-make-empty-flow) : FlowState
  (FlowState 0 0 0 0 0 0 0 0 0 0 0))

(define (des-make-empty-heap-entry) : HeapEntry
  (HeapEntry 0 0 (StatsProbe 0 0 0)))

(define (des-make-empty-sim) : SimState
  (SimState
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0
    0))

(define (des-alloc-nodes [n : i64]) : nodevec.Vec
  (let
    [v : nodevec.Vec (nodevec.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (nodevec.push! v (des-make-empty-node))
      (set! i (+ i 1)))
    v))

(define (des-alloc-flows [n : i64]) : flowvec.Vec
  (let
    [v : flowvec.Vec (flowvec.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (flowvec.push! v (des-make-empty-flow))
      (set! i (+ i 1)))
    v))

(define (des-alloc-heap [n : i64]) : heapvec.Vec
  (let
    [v : heapvec.Vec (heapvec.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (heapvec.push! v (des-make-empty-heap-entry))
      (set! i (+ i 1)))
    v))

(define (des-bench [num-nodes : i64] [pkts-per-epoch : i64] [epochs : i64]) : u64
  (when
    (or (< num-nodes 64) (> num-nodes 128) (< pkts-per-epoch 64) (< epochs 1))
    (io.panic "sim_des_events: invalid arguments"))
  (let
    [sim-box : simvec.Vec (simvec.with-capacity 1)]
    [nodes : nodevec.Vec (des-alloc-nodes num-nodes)]
    [flows : flowvec.Vec (des-alloc-flows des-max-flows)]
    [heap : heapvec.Vec (des-alloc-heap des-heap-cap)]
    [ep : i64 0]
    (simvec.push! sim-box (des-make-empty-sim))
    (let
      [sv : (&mut sim-box (Slice SimState)) (simvec.view-mut (&mut sim-box))]
      [nv : (&mut nodes (Slice SimNode)) (nodevec.view-mut (&mut nodes))]
      [fv : (&mut flows (Slice FlowState)) (flowvec.view-mut (&mut flows))]
      [hv : (&mut heap (Slice HeapEntry)) (heapvec.view-mut (&mut heap))]
      (set! (array-ref sv 0).checksum des-hash-basis)
      (while (< ep epochs)
        (let
          [_ : u64
            (des-run-epoch
              (&mut (array-ref sv 0))
              nv
              fv
              hv
              num-nodes
              pkts-per-epoch
              (cast ep : i32))]
          unit)
        (set! ep (+ ep 1)))
      (array-ref sv 0).checksum)))

(define (main) : i64
  (let
    [num-nodes : i64 (string.>int (io.arg 1))]
    [pkts-per-epoch : i64 (string.>int (io.arg 2))]
    [epochs : i64 (string.>int (io.arg 3))]
    (io.println "{}" (des-bench num-nodes pkts-per-epoch epochs))
    0))