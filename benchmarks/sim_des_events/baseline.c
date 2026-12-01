/* benchmarks/sim_des_events/baseline.c - clang C baseline for sim_des_events.
 *
 * Equivalent to benchmarks/sim_des_events/bench.tl: deterministic discrete-event
 * network/queueing simulator over 64-128 arena nodes (sources, edge switches,
 * core routers, egress shapers, sinks) with bounded ring queues, credit-based
 * flow control, backpressure pause/resume signaling, link degradation flaps,
 * retry timers with backoff, closed-loop ACK/ECN feedback, a binary min-heap
 * event scheduler, and a 10-variant tagged Event union dispatched across
 * multi-function handlers. Verifies monotonic event clock, queue/credit bounds,
 * and exact packet conservation invariants, folding stats, timestamps, and
 * packet IDs into a wrapping 64-bit FNV-1a checksum.
 */
#include <inttypes.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#define DES_HASH_BASIS 0xcbf29ce484222325ULL
#define DES_HASH_PRIME 1099511628211ULL

#define DES_NODE_Q_CAP 32
#define DES_HEAP_CAP 4096
#define DES_MAX_FLOWS 128
#define DES_MAX_RETRIES 3

#define DES_ROLE_SOURCE 0
#define DES_ROLE_EDGE 1
#define DES_ROLE_CORE 2
#define DES_ROLE_EGRESS 3
#define DES_ROLE_SINK 4

#define DES_FLAG_LINK_BUSY 1U
#define DES_FLAG_BP_ACTIVE 2U

#define DES_DRAIN_TX_DONE 0
#define DES_DRAIN_CREDIT_WAKE 1
#define DES_DRAIN_BP_CLEAR 2

#define DES_ACK_OK 0
#define DES_ACK_ECN 1
#define DES_ACK_NACK 2

typedef enum {
    EV_PACKET_GENERATE = 0,
    EV_PACKET_ARRIVE = 1,
    EV_LINK_TX_COMPLETE = 2,
    EV_QUEUE_DRAIN = 3,
    EV_BACKPRESSURE_SIGNAL = 4,
    EV_CREDIT_GRANT = 5,
    EV_RETRY_TIMER = 6,
    EV_ACK_FEEDBACK = 7,
    EV_LINK_FLAP = 8,
    EV_STATS_PROBE = 9
} EventTag;

typedef struct {
    int64_t tag;
    union {
        struct {
            int32_t src_node;
            int32_t dst_node;
            int32_t flow_id;
            int32_t size_bytes;
            uint64_t payload_seed;
            int64_t birth_time;
        } packet_generate;
        struct {
            int32_t node_id;
            int32_t from_node;
            int32_t size_bytes;
            uint32_t meta;
            uint64_t pkt_id;
            int64_t birth_time;
        } packet_arrive;
        struct {
            int32_t node_id;
            int32_t next_node;
            int32_t size_bytes;
            uint32_t meta;
            uint64_t pkt_id;
            int64_t birth_time;
        } link_tx_complete;
        struct {
            int32_t node_id;
            int32_t budget;
            int32_t reason;
            int32_t trigger_node;
        } queue_drain;
        struct {
            int32_t target_node;
            int32_t source_node;
            int32_t paused;
            int32_t q_depth;
        } backpressure_signal;
        struct {
            int32_t target_node;
            int32_t from_node;
            int32_t credits_delta;
            int32_t window_seq;
            uint64_t flow_tag;
        } credit_grant;
        struct {
            int32_t node_id;
            int32_t dst_node;
            int32_t size_bytes;
            uint32_t meta;
            uint64_t pkt_id;
            int64_t birth_time;
        } retry_timer;
        struct {
            int32_t src_node;
            int32_t sink_node;
            int32_t status;
            int32_t flow_id;
            uint64_t pkt_id;
            int64_t e2e_latency;
        } ack_feedback;
        struct {
            int32_t node_id;
            int32_t port_idx;
            int32_t degraded;
            int32_t extra_delay;
        } link_flap;
        struct {
            int32_t epoch;
            int32_t stride;
            uint64_t probe_salt;
        } stats_probe;
    } u;
} Event;

typedef struct {
    int64_t time;
    uint64_t seq;
    Event ev;
} HeapEntry;

typedef struct {
    uint64_t pkt_id;
    int64_t birth_time;
    int64_t enq_time;
    int32_t prev_hop;
    int32_t size_bytes;
    uint32_t meta;
    int32_t hop_count;
} QueuedPkt;

typedef struct {
    int32_t node_id;
    int32_t role;
    uint32_t state_flags;
    uint32_t paused_ports;
    uint32_t degraded_ports;
    int32_t q_cap;
    int32_t q_head;
    int32_t q_tail;
    int32_t q_len;
    int32_t q_high_water;
    int32_t q_low_water;
    int32_t q_max_seen;
    int32_t credits;
    int32_t max_credits;
    int32_t link_rate_ticks;
    int32_t prop_delay_ticks;
    int32_t out_degree;
    int32_t in_degree;
    int32_t rr_cursor;
    int32_t retry_backoff;
    int64_t busy_until;
    int64_t rx_count;
    int64_t tx_count;
    int64_t drop_count;
    int64_t retry_count;
    int64_t credit_grants_rx;
    int64_t bp_pause_rx;
    int64_t bytes_fwd;
    int64_t q_delay_sum;
    int32_t out_nodes[4];
    int32_t out_weights[4];
    int32_t in_nodes[4];
    QueuedPkt ring[DES_NODE_Q_CAP];
} SimNode;

typedef struct {
    int64_t sent;
    int64_t acked;
    int64_t nacked;
    int64_t ecn_marks;
    int64_t rtt_sum;
    int32_t cwnd;
    int32_t inflight_est;
    int32_t src_node;
    int32_t dst_node;
    int32_t prio;
    int32_t base_size;
} FlowState;

typedef struct {
    int64_t val;
} TimeSlot;

typedef struct {
    int64_t clock;
    uint64_t last_seq;
    uint64_t next_seq;
    uint64_t next_pkt_id;
    uint64_t rng;
    uint64_t checksum;
    int64_t heap_len;
    int64_t heap_cap;
    int64_t num_nodes;
    int64_t n_src;
    int64_t n_edge;
    int64_t n_core;
    int64_t n_egr;
    int64_t n_sink;
    int64_t edge_base;
    int64_t core_base;
    int64_t egr_base;
    int64_t sink_base;
    int64_t num_flows;
    int64_t gen_remaining;
    int64_t total_sent;
    int64_t total_delivered;
    int64_t total_dropped;
    int64_t in_flight;
    int64_t total_queued;
    int64_t in_transit_events;
    int64_t in_tx_events;
    int64_t in_retry_events;
    int64_t total_retries;
    int64_t total_retry_fires;
    int64_t total_drains;
    int64_t total_bp_signals;
    int64_t total_credit_grants;
    int64_t total_acks;
    int64_t total_link_flaps;
    int64_t total_probes;
    int64_t events_processed;
    int32_t epoch;
    int32_t window_seq;
} SimState;

static void des_fail(const char *msg) {
    fprintf(stderr, "%s\n", msg);
    abort();
}

static uint64_t des_mix(uint64_t h, uint64_t v) {
    return (h ^ v) * DES_HASH_PRIME;
}

static uint64_t des_next_rng(uint64_t state) {
    return state * 6364136223846793005ULL + 1442695040888963407ULL;
}

static uint32_t des_pack_meta(int32_t prio, int32_t ttl, int32_t retries,
                              int32_t ecn, int32_t src_node, int32_t dst_node,
                              int32_t flow_id) {
    return ((uint32_t)(prio & 3)) |
           (((uint32_t)(ttl & 15)) << 2) |
           (((uint32_t)(retries & 3)) << 6) |
           (((uint32_t)(ecn & 1)) << 8) |
           (((uint32_t)(src_node & 127)) << 9) |
           (((uint32_t)(dst_node & 127)) << 16) |
           (((uint32_t)(flow_id & 511)) << 23);
}

static int32_t des_meta_prio(uint32_t meta) { return (int32_t)(meta & 3U); }
static int32_t des_meta_ttl(uint32_t meta) { return (int32_t)((meta >> 2) & 15U); }
static int32_t des_meta_retries(uint32_t meta) { return (int32_t)((meta >> 6) & 3U); }
static int32_t des_meta_ecn(uint32_t meta) { return (int32_t)((meta >> 8) & 1U); }
static int32_t des_meta_src(uint32_t meta) { return (int32_t)((meta >> 9) & 127U); }
static int32_t des_meta_dst(uint32_t meta) { return (int32_t)((meta >> 16) & 127U); }
static int32_t des_meta_flow(uint32_t meta) { return (int32_t)((meta >> 23) & 511U); }

static Event des_make_packet_generate(int32_t src_node, int32_t dst_node,
                                      int32_t flow_id, int32_t size_bytes,
                                      uint64_t payload_seed, int64_t birth_time) {
    Event ev;
    ev.tag = EV_PACKET_GENERATE;
    ev.u.packet_generate.src_node = src_node;
    ev.u.packet_generate.dst_node = dst_node;
    ev.u.packet_generate.flow_id = flow_id;
    ev.u.packet_generate.size_bytes = size_bytes;
    ev.u.packet_generate.payload_seed = payload_seed;
    ev.u.packet_generate.birth_time = birth_time;
    return ev;
}

static Event des_make_packet_arrive(int32_t node_id, int32_t from_node,
                                    int32_t size_bytes, uint32_t meta,
                                    uint64_t pkt_id, int64_t birth_time) {
    Event ev;
    ev.tag = EV_PACKET_ARRIVE;
    ev.u.packet_arrive.node_id = node_id;
    ev.u.packet_arrive.from_node = from_node;
    ev.u.packet_arrive.size_bytes = size_bytes;
    ev.u.packet_arrive.meta = meta;
    ev.u.packet_arrive.pkt_id = pkt_id;
    ev.u.packet_arrive.birth_time = birth_time;
    return ev;
}

static Event des_make_link_tx_complete(int32_t node_id, int32_t next_node,
                                       int32_t size_bytes, uint32_t meta,
                                       uint64_t pkt_id, int64_t birth_time) {
    Event ev;
    ev.tag = EV_LINK_TX_COMPLETE;
    ev.u.link_tx_complete.node_id = node_id;
    ev.u.link_tx_complete.next_node = next_node;
    ev.u.link_tx_complete.size_bytes = size_bytes;
    ev.u.link_tx_complete.meta = meta;
    ev.u.link_tx_complete.pkt_id = pkt_id;
    ev.u.link_tx_complete.birth_time = birth_time;
    return ev;
}

static Event des_make_queue_drain(int32_t node_id, int32_t budget,
                                  int32_t reason, int32_t trigger_node) {
    Event ev;
    ev.tag = EV_QUEUE_DRAIN;
    ev.u.queue_drain.node_id = node_id;
    ev.u.queue_drain.budget = budget;
    ev.u.queue_drain.reason = reason;
    ev.u.queue_drain.trigger_node = trigger_node;
    return ev;
}

static Event des_make_backpressure_signal(int32_t target_node, int32_t source_node,
                                          int32_t paused, int32_t q_depth) {
    Event ev;
    ev.tag = EV_BACKPRESSURE_SIGNAL;
    ev.u.backpressure_signal.target_node = target_node;
    ev.u.backpressure_signal.source_node = source_node;
    ev.u.backpressure_signal.paused = paused;
    ev.u.backpressure_signal.q_depth = q_depth;
    return ev;
}

static Event des_make_credit_grant(int32_t target_node, int32_t from_node,
                                   int32_t credits_delta, int32_t window_seq,
                                   uint64_t flow_tag) {
    Event ev;
    ev.tag = EV_CREDIT_GRANT;
    ev.u.credit_grant.target_node = target_node;
    ev.u.credit_grant.from_node = from_node;
    ev.u.credit_grant.credits_delta = credits_delta;
    ev.u.credit_grant.window_seq = window_seq;
    ev.u.credit_grant.flow_tag = flow_tag;
    return ev;
}

static Event des_make_retry_timer(int32_t node_id, int32_t dst_node,
                                  int32_t size_bytes, uint32_t meta,
                                  uint64_t pkt_id, int64_t birth_time) {
    Event ev;
    ev.tag = EV_RETRY_TIMER;
    ev.u.retry_timer.node_id = node_id;
    ev.u.retry_timer.dst_node = dst_node;
    ev.u.retry_timer.size_bytes = size_bytes;
    ev.u.retry_timer.meta = meta;
    ev.u.retry_timer.pkt_id = pkt_id;
    ev.u.retry_timer.birth_time = birth_time;
    return ev;
}

static Event des_make_ack_feedback(int32_t src_node, int32_t sink_node,
                                   int32_t status, int32_t flow_id,
                                   uint64_t pkt_id, int64_t e2e_latency) {
    Event ev;
    ev.tag = EV_ACK_FEEDBACK;
    ev.u.ack_feedback.src_node = src_node;
    ev.u.ack_feedback.sink_node = sink_node;
    ev.u.ack_feedback.status = status;
    ev.u.ack_feedback.flow_id = flow_id;
    ev.u.ack_feedback.pkt_id = pkt_id;
    ev.u.ack_feedback.e2e_latency = e2e_latency;
    return ev;
}

static Event des_make_link_flap(int32_t node_id, int32_t port_idx,
                                int32_t degraded, int32_t extra_delay) {
    Event ev;
    ev.tag = EV_LINK_FLAP;
    ev.u.link_flap.node_id = node_id;
    ev.u.link_flap.port_idx = port_idx;
    ev.u.link_flap.degraded = degraded;
    ev.u.link_flap.extra_delay = extra_delay;
    return ev;
}

static Event des_make_stats_probe(int32_t epoch, int32_t stride, uint64_t probe_salt) {
    Event ev;
    ev.tag = EV_STATS_PROBE;
    ev.u.stats_probe.epoch = epoch;
    ev.u.stats_probe.stride = stride;
    ev.u.stats_probe.probe_salt = probe_salt;
    return ev;
}

static bool des_heap_less(const HeapEntry *a, const HeapEntry *b) {
    return (a->time < b->time) || (a->time == b->time && a->seq < b->seq);
}

static void des_heap_sift_up(HeapEntry *heap, int64_t idx) {
    HeapEntry item = heap[idx];
    while (idx > 0) {
        int64_t parent = (idx - 1) >> 1;
        if (des_heap_less(&item, &heap[parent])) {
            heap[idx] = heap[parent];
            idx = parent;
        } else {
            break;
        }
    }
    heap[idx] = item;
}

static void des_heap_sift_down(HeapEntry *heap, int64_t len, int64_t idx) {
    HeapEntry item = heap[idx];
    for (;;) {
        int64_t left = (idx << 1) + 1;
        if (left >= len) break;
        int64_t best = left;
        int64_t right = left + 1;
        if (right < len && des_heap_less(&heap[right], &heap[left])) {
            best = right;
        }
        if (des_heap_less(&heap[best], &item)) {
            heap[idx] = heap[best];
            idx = best;
        } else {
            break;
        }
    }
    heap[idx] = item;
}

static void des_schedule(SimState *sim, HeapEntry *heap, int64_t ev_time, Event ev) {
    if (ev_time < sim->clock) {
        des_fail("sim_des_events: scheduled event in the past");
    }
    if (sim->heap_len >= sim->heap_cap) {
        des_fail("sim_des_events: event heap overflow");
    }
    uint64_t seq = sim->next_seq;
    sim->next_seq = seq + 1ULL;
    int64_t idx = sim->heap_len;
    sim->heap_len = idx + 1;
    heap[idx].time = ev_time;
    heap[idx].seq = seq;
    heap[idx].ev = ev;
    des_heap_sift_up(heap, idx);
}

static HeapEntry des_heap_pop(SimState *sim, HeapEntry *heap) {
    if (sim->heap_len <= 0) {
        des_fail("sim_des_events: pop from empty heap");
    }
    HeapEntry root = heap[0];
    int64_t new_len = sim->heap_len - 1;
    sim->heap_len = new_len;
    if (new_len > 0) {
        heap[0] = heap[new_len];
        des_heap_sift_down(heap, new_len, 0);
    }
    return root;
}

static void des_ring_push(SimNode *nd, QueuedPkt pkt) {
    if (nd->q_len >= nd->q_cap || nd->q_len >= DES_NODE_Q_CAP) {
        des_fail("sim_des_events: ring queue overflow");
    }
    int32_t tail = nd->q_tail;
    nd->ring[tail] = pkt;
    nd->q_tail = (tail + 1) & (DES_NODE_Q_CAP - 1);
    nd->q_len += 1;
    if (nd->q_len > nd->q_max_seen) {
        nd->q_max_seen = nd->q_len;
    }
}

static QueuedPkt des_ring_pop(SimNode *nd) {
    if (nd->q_len <= 0) {
        des_fail("sim_des_events: ring queue underflow");
    }
    int32_t head = nd->q_head;
    QueuedPkt pkt = nd->ring[head];
    nd->q_head = (head + 1) & (DES_NODE_Q_CAP - 1);
    nd->q_len -= 1;
    return pkt;
}

static int32_t des_select_out_port(const SimNode *nd, uint32_t meta) {
    int32_t deg = nd->out_degree;
    if (deg <= 0) return -1;
    int32_t dst = des_meta_dst(meta);
    int32_t flow = des_meta_flow(meta);
    int32_t start = (dst + flow + nd->rr_cursor) % deg;
    int32_t best_port = -1;
    int32_t best_score = 1000000000;
    for (int32_t off = 0; off < deg; off++) {
        int32_t p = (start + off) % deg;
        uint32_t bit = 1U << (uint32_t)p;
        if ((nd->paused_ports & bit) != 0U) continue;
        int32_t score = nd->out_weights[p] + off * 3;
        if ((nd->degraded_ports & bit) != 0U) {
            score += 64;
        }
        if (score < best_score) {
            best_score = score;
            best_port = p;
        }
    }
    return best_port;
}

static int64_t des_compute_tx_delay(const SimNode *nd, int32_t port,
                                    int32_t size_bytes, int32_t prio) {
    int64_t base = (int64_t)nd->link_rate_ticks;
    int64_t serial = (int64_t)size_bytes / 64;
    int64_t prio_bonus = (prio == 0) ? 0 : (int64_t)prio;
    int64_t delay = base + serial + prio_bonus + (int64_t)(nd->out_weights[port] >> 2);
    if ((nd->degraded_ports & (1U << (uint32_t)port)) != 0U) {
        delay += 14;
    }
    return delay < 2 ? 2 : delay;
}

static void des_emit_backpressure(SimState *sim, SimNode *nodes, HeapEntry *heap,
                                  int64_t now, int32_t node_id, int32_t paused) {
    int32_t in_deg = nodes[node_id].in_degree;
    int32_t q_depth = nodes[node_id].q_len;
    for (int32_t i = 0; i < in_deg; i++) {
        int32_t up = nodes[node_id].in_nodes[i];
        Event bp = des_make_backpressure_signal(up, node_id, paused, q_depth);
        des_schedule(sim, heap, now + 1, bp);
    }
}

static void des_schedule_credit_return(SimState *sim, HeapEntry *heap, int64_t now,
                                       int32_t target_node, int32_t from_node,
                                       uint64_t pkt_id) {
    if (target_node < 0) return;
    int32_t wseq = sim->window_seq;
    sim->window_seq = wseq + 1;
    Event cg = des_make_credit_grant(target_node, from_node, 1, wseq, pkt_id ^ 0x5a5a5a5aULL);
    des_schedule(sim, heap, now + 2, cg);
}

static bool des_try_start_tx(SimState *sim, SimNode *nodes, HeapEntry *heap,
                             int64_t now, int32_t node_id) {
    SimNode *nd = &nodes[node_id];
    if (nd->q_len <= 0) return false;
    if ((nd->state_flags & DES_FLAG_LINK_BUSY) != 0U) return false;
    if (nd->credits <= 0) return false;
    if (nd->out_degree <= 0) return false;

    uint32_t all_mask = (1U << (uint32_t)nd->out_degree) - 1U;
    if ((nd->paused_ports & all_mask) == all_mask) return false;

    QueuedPkt peek = nd->ring[nd->q_head];
    int32_t port = des_select_out_port(nd, peek.meta);
    if (port < 0) return false;

    QueuedPkt pkt = des_ring_pop(nd);
    sim->total_queued -= 1;

    int64_t q_wait = now - pkt.enq_time;
    if (q_wait < 0) {
        des_fail("sim_des_events: negative queue wait");
    }
    nd->q_delay_sum += q_wait;
    nd->rr_cursor = (nd->rr_cursor + 1) & 255;

    int32_t next_node = nd->out_nodes[port];
    int32_t prio = des_meta_prio(pkt.meta);
    int64_t tx_delay = des_compute_tx_delay(nd, port, pkt.size_bytes, prio);
    nd->credits -= 1;
    nd->state_flags |= DES_FLAG_LINK_BUSY;
    nd->busy_until = now + tx_delay;

    bool should_clear_bp = false;
    if ((nd->state_flags & DES_FLAG_BP_ACTIVE) != 0U && nd->q_len <= nd->q_low_water) {
        nd->state_flags &= ~DES_FLAG_BP_ACTIVE;
        should_clear_bp = true;
    }

    int32_t prev_hop = pkt.prev_hop;
    uint64_t pkt_id = pkt.pkt_id;
    int32_t sz = pkt.size_bytes;
    uint32_t meta = pkt.meta;
    int64_t birth = pkt.birth_time;

    sim->in_tx_events += 1;
    Event tx_ev = des_make_link_tx_complete(node_id, next_node, sz, meta, pkt_id, birth);
    des_schedule(sim, heap, now + tx_delay, tx_ev);

    if (prev_hop >= 0) {
        des_schedule_credit_return(sim, heap, now, prev_hop, node_id, pkt_id);
    }
    if (should_clear_bp) {
        des_emit_backpressure(sim, nodes, heap, now, node_id, 0);
    }
    return true;
}

static void des_handle_drop_or_retry(SimState *sim, SimNode *nodes, HeapEntry *heap,
                                     int64_t now, int32_t node_id, int32_t size_bytes,
                                     uint32_t meta, uint64_t pkt_id, int64_t birth_time,
                                     int32_t reason) {
    SimNode *nd = &nodes[node_id];
    nd->drop_count += 1;
    int32_t retries = des_meta_retries(meta);
    int32_t src_node = des_meta_src(meta);
    int32_t dst_node = des_meta_dst(meta);
    int32_t flow_id = des_meta_flow(meta);
    int32_t prio = des_meta_prio(meta);

    int32_t max_retries = (prio == 3) ? 1 : ((prio == 2) ? 2 : DES_MAX_RETRIES);
    sim->checksum = des_mix(sim->checksum, pkt_id ^ ((uint64_t)node_id << 32) ^ (uint64_t)reason);

    if (reason != 2 && retries < max_retries) {
        int32_t next_retries = retries + 1;
        uint32_t new_meta = des_pack_meta(prio, 6, next_retries, 0, src_node, dst_node, flow_id);
        int64_t backoff = (int64_t)((uint32_t)nd->retry_backoff << (uint32_t)next_retries) +
                          (int64_t)((pkt_id + (uint64_t)node_id) & 15ULL);
        sim->total_retries += 1;
        sim->in_retry_events += 1;
        Event rt = des_make_retry_timer(src_node, dst_node, size_bytes, new_meta, pkt_id, birth_time);
        des_schedule(sim, heap, now + backoff, rt);
    } else {
        sim->total_dropped += 1;
        sim->in_flight -= 1;
        int64_t drop_lat = now - birth_time;
        if (drop_lat < 0) {
            des_fail("sim_des_events: negative drop latency");
        }
        Event nack = des_make_ack_feedback(src_node, node_id, DES_ACK_NACK, flow_id, pkt_id, drop_lat);
        des_schedule(sim, heap, now + 3, nack);
    }
}

static void des_enqueue_or_drop(SimState *sim, SimNode *nodes, HeapEntry *heap,
                                int64_t now, int32_t node_id, int32_t prev_hop,
                                int32_t size_bytes, uint32_t meta, uint64_t pkt_id,
                                int64_t birth_time, int32_t hop_count) {
    SimNode *nd = &nodes[node_id];
    if (nd->q_len >= nd->q_cap) {
        des_handle_drop_or_retry(sim, nodes, heap, now, node_id, size_bytes, meta,
                                 pkt_id, birth_time, 0);
        return;
    }

    QueuedPkt pkt;
    pkt.pkt_id = pkt_id;
    pkt.birth_time = birth_time;
    pkt.enq_time = now;
    pkt.prev_hop = prev_hop;
    pkt.size_bytes = size_bytes;
    pkt.meta = meta;
    pkt.hop_count = hop_count;

    des_ring_push(nd, pkt);
    sim->total_queued += 1;

    bool should_set_bp = false;
    if (nd->in_degree > 0 && (nd->state_flags & DES_FLAG_BP_ACTIVE) == 0U &&
        nd->q_len >= nd->q_high_water) {
        nd->state_flags |= DES_FLAG_BP_ACTIVE;
        should_set_bp = true;
    }

    if (should_set_bp) {
        des_emit_backpressure(sim, nodes, heap, now, node_id, 1);
    }
    (void)des_try_start_tx(sim, nodes, heap, now, node_id);
}

static Event des_build_next_gen_event(SimState *sim, const FlowState *flows,
                                      int64_t now, int32_t src_node,
                                      TimeSlot *out_next_time) {
    sim->rng = des_next_rng(sim->rng);
    uint64_t r = sim->rng;
    int64_t f_per_src = sim->num_flows / sim->n_src;
    if (f_per_src < 1) f_per_src = 1;
    int32_t flow_id = (int32_t)((int64_t)src_node * f_per_src +
                                (int64_t)((r >> 20) % (uint64_t)f_per_src));
    if (flow_id >= (int32_t)sim->num_flows) {
        flow_id = src_node % (int32_t)sim->num_flows;
    }
    const FlowState *fl = &flows[flow_id];
    int32_t sz = fl->base_size + (int32_t)((r >> 32) & 511ULL);
    bool burst = (sim->total_sent & 127) < 76;
    int64_t cwnd_term = (fl->cwnd >= 16) ? 0 : (int64_t)(16 - fl->cwnd);
    int64_t gap = burst ? (2 + (int64_t)((r >> 12) & 3ULL) + (cwnd_term >> 3))
                        : (18 + (int64_t)((r >> 12) & 15ULL) + (cwnd_term >> 1));
    out_next_time->val = now + gap;
    return des_make_packet_generate(src_node, fl->dst_node, flow_id, sz, r, now + gap);
}

static void des_handle_packet_generate(SimState *sim, SimNode *nodes, FlowState *flows,
                                       HeapEntry *heap, int64_t now, int32_t src_node,
                                       int32_t dst_node, int32_t flow_id,
                                       int32_t size_bytes, uint64_t payload_seed,
                                       int64_t birth_time) {
    uint64_t pkt_id = sim->next_pkt_id;
    sim->next_pkt_id = pkt_id + 1ULL;
    sim->total_sent += 1;
    sim->in_flight += 1;

    FlowState *fl = &flows[flow_id];
    fl->sent += 1;
    fl->inflight_est += 1;

    uint32_t meta = des_pack_meta(fl->prio, 6, 0, 0, src_node, dst_node, flow_id);
    sim->checksum = des_mix(sim->checksum, pkt_id ^ (payload_seed & 0xffffULL));

    des_enqueue_or_drop(sim, nodes, heap, now, src_node, -1, size_bytes, meta,
                        pkt_id, birth_time, 0);

    if (sim->gen_remaining > 0) {
        sim->gen_remaining -= 1;
        TimeSlot next_time = {now};
        Event next_gen = des_build_next_gen_event(sim, flows, now, src_node, &next_time);
        des_schedule(sim, heap, next_time.val, next_gen);
    }
}

static void des_handle_sink_delivery(SimState *sim, SimNode *nodes, HeapEntry *heap,
                                     int64_t now, int32_t sink_id, int32_t from_node,
                                     int32_t size_bytes, uint32_t meta,
                                     uint64_t pkt_id, int64_t birth_time) {
    SimNode *nd = &nodes[sink_id];
    nd->rx_count += 1;
    nd->bytes_fwd += (int64_t)size_bytes;

    sim->total_delivered += 1;
    sim->in_flight -= 1;

    int64_t e2e = now - birth_time;
    if (e2e < 0) {
        des_fail("sim_des_events: negative end-to-end latency");
    }
    nd->q_delay_sum += e2e;

    int32_t src_node = des_meta_src(meta);
    int32_t flow_id = des_meta_flow(meta);
    int32_t ecn = des_meta_ecn(meta);
    int32_t status = (ecn != 0) ? DES_ACK_ECN : DES_ACK_OK;

    sim->checksum = des_mix(sim->checksum, pkt_id);
    sim->checksum = des_mix(sim->checksum, (uint64_t)e2e ^ ((uint64_t)sink_id << 24) ^ (uint64_t)meta);

    des_schedule_credit_return(sim, heap, now, from_node, sink_id, pkt_id);
    Event ack = des_make_ack_feedback(src_node, sink_id, status, flow_id, pkt_id, e2e);
    des_schedule(sim, heap, now + 4, ack);
}

static void des_handle_packet_arrive(SimState *sim, SimNode *nodes, HeapEntry *heap,
                                     int64_t now, int32_t node_id, int32_t from_node,
                                     int32_t size_bytes, uint32_t meta,
                                     uint64_t pkt_id, int64_t birth_time) {
    sim->in_transit_events -= 1;
    if (sim->in_transit_events < 0) {
        des_fail("sim_des_events: negative in-transit counter");
    }

    SimNode *nd = &nodes[node_id];
    if (nd->role == DES_ROLE_SINK) {
        des_handle_sink_delivery(sim, nodes, heap, now, node_id, from_node,
                                 size_bytes, meta, pkt_id, birth_time);
        return;
    }

    nd->rx_count += 1;
    int32_t ttl = des_meta_ttl(meta);
    if (ttl <= 0) {
        des_schedule_credit_return(sim, heap, now, from_node, node_id, pkt_id);
        des_handle_drop_or_retry(sim, nodes, heap, now, node_id, size_bytes, meta,
                                 pkt_id, birth_time, 2);
        return;
    }

    int32_t prio = des_meta_prio(meta);
    int32_t retries = des_meta_retries(meta);
    int32_t ecn = des_meta_ecn(meta);
    int32_t src_node = des_meta_src(meta);
    int32_t dst_node = des_meta_dst(meta);
    int32_t flow_id = des_meta_flow(meta);

    if (nd->q_len >= nd->q_high_water) {
        ecn = 1;
        if (prio >= 2 && nd->q_len >= nd->q_cap - 2 && ((pkt_id + (uint64_t)node_id) & 3ULL) == 0ULL) {
            des_schedule_credit_return(sim, heap, now, from_node, node_id, pkt_id);
            des_handle_drop_or_retry(sim, nodes, heap, now, node_id, size_bytes, meta,
                                     pkt_id, birth_time, 1);
            return;
        }
    }

    uint32_t next_meta = des_pack_meta(prio, ttl - 1, retries, ecn, src_node, dst_node, flow_id);
    if (nd->q_len >= nd->q_cap) {
        des_schedule_credit_return(sim, heap, now, from_node, node_id, pkt_id);
        des_handle_drop_or_retry(sim, nodes, heap, now, node_id, size_bytes, next_meta,
                                 pkt_id, birth_time, 0);
        return;
    }

    des_enqueue_or_drop(sim, nodes, heap, now, node_id, from_node, size_bytes,
                        next_meta, pkt_id, birth_time, 6 - ttl);
}

static void des_handle_link_tx_complete(SimState *sim, SimNode *nodes, HeapEntry *heap,
                                        int64_t now, int32_t node_id, int32_t next_node,
                                        int32_t size_bytes, uint32_t meta,
                                        uint64_t pkt_id, int64_t birth_time) {
    sim->in_tx_events -= 1;
    if (sim->in_tx_events < 0) {
        des_fail("sim_des_events: negative in-tx counter");
    }

    SimNode *nd = &nodes[node_id];
    nd->state_flags &= ~DES_FLAG_LINK_BUSY;
    nd->tx_count += 1;
    nd->bytes_fwd += (int64_t)size_bytes;

    int64_t prop = (int64_t)nd->prop_delay_ticks + (int64_t)((pkt_id ^ (uint64_t)next_node) & 3ULL);
    sim->in_transit_events += 1;
    Event arr = des_make_packet_arrive(next_node, node_id, size_bytes, meta, pkt_id, birth_time);
    des_schedule(sim, heap, now + prop, arr);

    if (nd->q_len >= 4) {
        Event dr = des_make_queue_drain(node_id, 2, DES_DRAIN_TX_DONE, next_node);
        des_schedule(sim, heap, now, dr);
    } else if (nd->q_len > 0) {
        (void)des_try_start_tx(sim, nodes, heap, now, node_id);
    }
}

static void des_handle_queue_drain(SimState *sim, SimNode *nodes, HeapEntry *heap,
                                   int64_t now, int32_t node_id, int32_t budget,
                                   int32_t reason, int32_t trigger_node) {
    sim->total_drains += 1;
    sim->checksum = des_mix(sim->checksum,
                            ((uint64_t)node_id << 16) ^
                            ((uint64_t)reason << 8) ^
                            (uint64_t)budget ^
                            ((uint64_t)trigger_node << 24));
    if (budget > 0) {
        (void)des_try_start_tx(sim, nodes, heap, now, node_id);
    }
}

static void des_handle_backpressure_signal(SimState *sim, SimNode *nodes, HeapEntry *heap,
                                           int64_t now, int32_t target_node,
                                           int32_t source_node, int32_t paused,
                                           int32_t q_depth) {
    sim->total_bp_signals += 1;
    SimNode *nd = &nodes[target_node];
    int32_t port = -1;
    for (int32_t p = 0; p < nd->out_degree; p++) {
        if (nd->out_nodes[p] == source_node) {
            port = p;
            break;
        }
    }
    if (port < 0) {
        des_fail("sim_des_events: backpressure from unknown downstream port");
    }

    uint32_t bit = 1U << (uint32_t)port;
    if (paused != 0) {
        nd->paused_ports |= bit;
        nd->bp_pause_rx += 1;
    } else {
        nd->paused_ports &= ~bit;
        if (nd->q_len > 0 && (nd->state_flags & DES_FLAG_LINK_BUSY) == 0U) {
            Event dr = des_make_queue_drain(target_node, 1, DES_DRAIN_BP_CLEAR, source_node);
            des_schedule(sim, heap, now + 1, dr);
        }
    }
    sim->checksum = des_mix(sim->checksum,
                            ((uint64_t)target_node << 20) ^
                            ((uint64_t)source_node << 8) ^
                            ((uint64_t)paused << 4) ^
                            (uint64_t)q_depth);
}

static void des_handle_credit_grant(SimState *sim, SimNode *nodes, HeapEntry *heap,
                                    int64_t now, int32_t target_node, int32_t from_node,
                                    int32_t credits_delta, int32_t window_seq,
                                    uint64_t flow_tag) {
    sim->total_credit_grants += 1;
    SimNode *nd = &nodes[target_node];
    nd->credit_grants_rx += 1;
    int32_t old_credits = nd->credits;
    nd->credits += credits_delta;
    if (nd->credits > nd->max_credits) {
        des_fail("sim_des_events: credit overflow");
    }
    sim->checksum = des_mix(sim->checksum,
                            (flow_tag & 0xffffULL) ^
                            ((uint64_t)target_node << 16) ^
                            ((uint64_t)from_node << 24) ^
                            (uint64_t)window_seq);
    if (nd->q_len > 0 && (nd->state_flags & DES_FLAG_LINK_BUSY) == 0U) {
        if (old_credits == 0) {
            Event dr = des_make_queue_drain(target_node, 1, DES_DRAIN_CREDIT_WAKE, from_node);
            des_schedule(sim, heap, now, dr);
        } else {
            (void)des_try_start_tx(sim, nodes, heap, now, target_node);
        }
    }
}

static void des_handle_retry_timer(SimState *sim, SimNode *nodes, HeapEntry *heap,
                                   int64_t now, int32_t node_id, int32_t dst_node,
                                   int32_t size_bytes, uint32_t meta,
                                   uint64_t pkt_id, int64_t birth_time) {
    sim->in_retry_events -= 1;
    if (sim->in_retry_events < 0) {
        des_fail("sim_des_events: negative in-retry counter");
    }
    sim->total_retry_fires += 1;
    nodes[node_id].retry_count += 1;
    sim->checksum = des_mix(sim->checksum, pkt_id ^ ((uint64_t)dst_node << 12) ^ (uint64_t)now);

    des_enqueue_or_drop(sim, nodes, heap, now, node_id, -1, size_bytes, meta,
                        pkt_id, birth_time, 0);
}

static void des_handle_ack_feedback(SimState *sim, FlowState *flows,
                                    int32_t src_node, int32_t sink_node,
                                    int32_t status, int32_t flow_id,
                                    uint64_t pkt_id, int64_t e2e_latency) {
    sim->total_acks += 1;
    FlowState *fl = &flows[flow_id];
    if (fl->inflight_est > 0) {
        fl->inflight_est -= 1;
    }
    if (status == DES_ACK_OK) {
        fl->acked += 1;
        fl->rtt_sum += e2e_latency;
        if (fl->cwnd < 32) fl->cwnd += 1;
    } else if (status == DES_ACK_ECN) {
        fl->acked += 1;
        fl->ecn_marks += 1;
        fl->rtt_sum += e2e_latency;
        fl->cwnd = fl->cwnd > 4 ? (fl->cwnd >> 1) : 2;
    } else {
        fl->nacked += 1;
        fl->cwnd = fl->cwnd > 2 ? (fl->cwnd >> 1) : 1;
    }
    sim->checksum = des_mix(sim->checksum,
                            pkt_id ^
                            ((uint64_t)src_node << 8) ^
                            ((uint64_t)sink_node << 16) ^
                            ((uint64_t)fl->cwnd << 24) ^
                            (uint64_t)status);
}

static void des_handle_link_flap(SimState *sim, SimNode *nodes, HeapEntry *heap,
                                 int64_t now, int32_t node_id, int32_t port_idx,
                                 int32_t degraded, int32_t extra_delay) {
    sim->total_link_flaps += 1;
    SimNode *nd = &nodes[node_id];
    uint32_t bit = 1U << (uint32_t)port_idx;
    if (degraded != 0) {
        if ((nd->degraded_ports & bit) == 0U) {
            nd->degraded_ports |= bit;
            nd->out_weights[port_idx] += extra_delay;
        }
        Event rec = des_make_link_flap(node_id, port_idx, 0, extra_delay);
        des_schedule(sim, heap, now + 180, rec);
    } else {
        if ((nd->degraded_ports & bit) != 0U) {
            nd->degraded_ports &= ~bit;
            nd->out_weights[port_idx] -= extra_delay;
        }
        if (sim->gen_remaining > 0) {
            sim->rng = des_next_rng(sim->rng);
            int64_t span = sim->n_edge + sim->n_core;
            int32_t next_nd = (int32_t)(sim->edge_base +
                                        (int64_t)((sim->rng >> 16) % (uint64_t)span));
            int32_t deg = nodes[next_nd].out_degree;
            int32_t next_port = (int32_t)((sim->rng >> 40) % (uint64_t)deg);
            int32_t delay = 12 + (int32_t)((sim->rng >> 48) & 15ULL);
            Event fl = des_make_link_flap(next_nd, next_port, 1, delay);
            des_schedule(sim, heap, now + 420, fl);
        }
    }
    sim->checksum = des_mix(sim->checksum,
                            ((uint64_t)node_id << 16) ^
                            ((uint64_t)port_idx << 8) ^
                            ((uint64_t)degraded << 4) ^
                            (uint64_t)now);
}

static void des_verify_invariants(const SimState *sim, const SimNode *nodes, bool final_drain) {
    if (sim->total_sent != sim->total_delivered + sim->total_dropped + sim->in_flight) {
        des_fail("sim_des_events: packet conservation invariant failed");
    }
    int64_t parts = sim->total_queued + sim->in_transit_events +
                    sim->in_tx_events + sim->in_retry_events;
    if (sim->in_flight != parts) {
        des_fail("sim_des_events: in-flight decomposition invariant failed");
    }
    int64_t q_sum = 0;
    for (int64_t i = 0; i < sim->num_nodes; i++) {
        const SimNode *nd = &nodes[i];
        if (nd->q_len < 0 || nd->q_len > nd->q_cap || nd->q_cap > DES_NODE_Q_CAP) {
            des_fail("sim_des_events: node queue bounds violated");
        }
        if (nd->q_head < 0 || nd->q_head >= DES_NODE_Q_CAP ||
            nd->q_tail < 0 || nd->q_tail >= DES_NODE_Q_CAP) {
            des_fail("sim_des_events: ring indices out of bounds");
        }
        if (((nd->q_head + nd->q_len) & (DES_NODE_Q_CAP - 1)) != nd->q_tail) {
            des_fail("sim_des_events: ring head/tail/len mismatch");
        }
        if (nd->credits < 0 || nd->credits > nd->max_credits) {
            des_fail("sim_des_events: node credit bounds violated");
        }
        if (final_drain) {
            if (nd->q_len != 0 || nd->credits != nd->max_credits ||
                nd->paused_ports != 0U || nd->degraded_ports != 0U ||
                nd->state_flags != 0U) {
                des_fail("sim_des_events: node not cleanly drained at epoch end");
            }
        }
        q_sum += (int64_t)nd->q_len;
    }
    if (q_sum != sim->total_queued) {
        des_fail("sim_des_events: total queued sum mismatch");
    }
    if (final_drain) {
        if (sim->heap_len != 0 || sim->in_flight != 0 ||
            sim->total_delivered <= 0 || sim->total_dropped <= 0 ||
            sim->total_retries <= 0 || sim->total_bp_signals <= 0 ||
            sim->total_credit_grants <= 0 || sim->total_link_flaps <= 0 ||
            sim->total_probes <= 0 || sim->total_drains <= 0 ||
            sim->total_acks <= 0) {
            des_fail("sim_des_events: epoch drain or activity invariant failed");
        }
    }
}

static void des_handle_stats_probe(SimState *sim, const SimNode *nodes, HeapEntry *heap,
                                   int64_t now, int32_t epoch, int32_t stride,
                                   uint64_t probe_salt) {
    sim->total_probes += 1;
    des_verify_invariants(sim, nodes, false);
    uint64_t h = sim->checksum ^ probe_salt ^ ((uint64_t)epoch << 32) ^ (uint64_t)now;
    int64_t step = stride > 0 ? (int64_t)stride : 1;
    for (int64_t i = 0; i < sim->num_nodes; i += step) {
        const SimNode *nd = &nodes[i];
        h = des_mix(h, (uint64_t)nd->q_len ^ ((uint64_t)nd->credits << 8) ^
                       ((uint64_t)nd->rx_count << 16) ^ ((uint64_t)nd->drop_count << 32));
    }
    sim->checksum = h;
    if (sim->gen_remaining > 0) {
        Event next_p = des_make_stats_probe(epoch, stride, probe_salt + 0x9e3779b97f4a7c15ULL);
        des_schedule(sim, heap, now + 2200, next_p);
    }
}

static void des_dispatch_event(SimState *sim, SimNode *nodes, FlowState *flows,
                               HeapEntry *heap, int64_t now, Event ev) {
    switch (ev.tag) {
    case EV_PACKET_GENERATE:
        des_handle_packet_generate(sim, nodes, flows, heap, now,
                                   ev.u.packet_generate.src_node,
                                   ev.u.packet_generate.dst_node,
                                   ev.u.packet_generate.flow_id,
                                   ev.u.packet_generate.size_bytes,
                                   ev.u.packet_generate.payload_seed,
                                   ev.u.packet_generate.birth_time);
        break;
    case EV_PACKET_ARRIVE:
        des_handle_packet_arrive(sim, nodes, heap, now,
                                 ev.u.packet_arrive.node_id,
                                 ev.u.packet_arrive.from_node,
                                 ev.u.packet_arrive.size_bytes,
                                 ev.u.packet_arrive.meta,
                                 ev.u.packet_arrive.pkt_id,
                                 ev.u.packet_arrive.birth_time);
        break;
    case EV_LINK_TX_COMPLETE:
        des_handle_link_tx_complete(sim, nodes, heap, now,
                                    ev.u.link_tx_complete.node_id,
                                    ev.u.link_tx_complete.next_node,
                                    ev.u.link_tx_complete.size_bytes,
                                    ev.u.link_tx_complete.meta,
                                    ev.u.link_tx_complete.pkt_id,
                                    ev.u.link_tx_complete.birth_time);
        break;
    case EV_QUEUE_DRAIN:
        des_handle_queue_drain(sim, nodes, heap, now,
                               ev.u.queue_drain.node_id,
                               ev.u.queue_drain.budget,
                               ev.u.queue_drain.reason,
                               ev.u.queue_drain.trigger_node);
        break;
    case EV_BACKPRESSURE_SIGNAL:
        des_handle_backpressure_signal(sim, nodes, heap, now,
                                       ev.u.backpressure_signal.target_node,
                                       ev.u.backpressure_signal.source_node,
                                       ev.u.backpressure_signal.paused,
                                       ev.u.backpressure_signal.q_depth);
        break;
    case EV_CREDIT_GRANT:
        des_handle_credit_grant(sim, nodes, heap, now,
                                ev.u.credit_grant.target_node,
                                ev.u.credit_grant.from_node,
                                ev.u.credit_grant.credits_delta,
                                ev.u.credit_grant.window_seq,
                                ev.u.credit_grant.flow_tag);
        break;
    case EV_RETRY_TIMER:
        des_handle_retry_timer(sim, nodes, heap, now,
                               ev.u.retry_timer.node_id,
                               ev.u.retry_timer.dst_node,
                               ev.u.retry_timer.size_bytes,
                               ev.u.retry_timer.meta,
                               ev.u.retry_timer.pkt_id,
                               ev.u.retry_timer.birth_time);
        break;
    case EV_ACK_FEEDBACK:
        des_handle_ack_feedback(sim, flows,
                                ev.u.ack_feedback.src_node,
                                ev.u.ack_feedback.sink_node,
                                ev.u.ack_feedback.status,
                                ev.u.ack_feedback.flow_id,
                                ev.u.ack_feedback.pkt_id,
                                ev.u.ack_feedback.e2e_latency);
        break;
    case EV_LINK_FLAP:
        des_handle_link_flap(sim, nodes, heap, now,
                             ev.u.link_flap.node_id,
                             ev.u.link_flap.port_idx,
                             ev.u.link_flap.degraded,
                             ev.u.link_flap.extra_delay);
        break;
    case EV_STATS_PROBE:
        des_handle_stats_probe(sim, nodes, heap, now,
                               ev.u.stats_probe.epoch,
                               ev.u.stats_probe.stride,
                               ev.u.stats_probe.probe_salt);
        break;
    default:
        des_fail("sim_des_events: unknown event tag");
    }
}

static void des_connect_layers(SimNode *nodes, int64_t a_base, int64_t n_a,
                               int64_t b_base, int64_t n_b, int32_t out_deg,
                               int32_t base_weight) {
    for (int64_t i = 0; i < n_a; i++) {
        int64_t u = a_base + i;
        nodes[u].out_degree = out_deg;
        for (int32_t p = 0; p < out_deg; p++) {
            int64_t v = b_base + ((i * (int64_t)out_deg + (int64_t)p) % n_b);
            nodes[u].out_nodes[p] = (int32_t)v;
            nodes[u].out_weights[p] = base_weight + (int32_t)((i + (int64_t)p * 3) & 7);
            int32_t in_idx = nodes[v].in_degree;
            if (in_idx >= 4) {
                des_fail("sim_des_events: topology in-degree overflow");
            }
            nodes[v].in_nodes[in_idx] = (int32_t)u;
            nodes[v].in_degree = in_idx + 1;
        }
    }
}

static void des_reset_node(SimNode *nd, int32_t id, int32_t role) {
    nd->node_id = id;
    nd->role = role;
    nd->state_flags = 0U;
    nd->paused_ports = 0U;
    nd->degraded_ports = 0U;
    nd->q_head = 0;
    nd->q_tail = 0;
    nd->q_len = 0;
    nd->q_max_seen = 0;
    nd->out_degree = 0;
    nd->in_degree = 0;
    nd->rr_cursor = id & 7;
    nd->busy_until = 0;
    nd->rx_count = 0;
    nd->tx_count = 0;
    nd->drop_count = 0;
    nd->retry_count = 0;
    nd->credit_grants_rx = 0;
    nd->bp_pause_rx = 0;
    nd->bytes_fwd = 0;
    nd->q_delay_sum = 0;
    for (int32_t k = 0; k < 4; k++) {
        nd->out_nodes[k] = -1;
        nd->out_weights[k] = 0;
        nd->in_nodes[k] = -1;
    }

    if (role == DES_ROLE_SOURCE) {
        nd->q_cap = 12;
        nd->q_high_water = 8;
        nd->q_low_water = 3;
        nd->max_credits = 10;
        nd->link_rate_ticks = 3;
        nd->prop_delay_ticks = 5;
        nd->retry_backoff = 10;
    } else if (role == DES_ROLE_EDGE) {
        nd->q_cap = 10;
        nd->q_high_water = 6;
        nd->q_low_water = 2;
        nd->max_credits = 8;
        nd->link_rate_ticks = 5;
        nd->prop_delay_ticks = 7;
        nd->retry_backoff = 12;
    } else if (role == DES_ROLE_CORE) {
        nd->q_cap = 8;
        nd->q_high_water = 5;
        nd->q_low_water = 2;
        nd->max_credits = 6;
        nd->link_rate_ticks = 9;
        nd->prop_delay_ticks = 9;
        nd->retry_backoff = 14;
    } else if (role == DES_ROLE_EGRESS) {
        nd->q_cap = 10;
        nd->q_high_water = 6;
        nd->q_low_water = 2;
        nd->max_credits = 8;
        nd->link_rate_ticks = 6;
        nd->prop_delay_ticks = 6;
        nd->retry_backoff = 12;
    } else {
        nd->q_cap = 0;
        nd->q_high_water = 0;
        nd->q_low_water = 0;
        nd->max_credits = 0;
        nd->link_rate_ticks = 0;
        nd->prop_delay_ticks = 0;
        nd->retry_backoff = 12;
    }
    nd->credits = nd->max_credits;
}

static void des_init_epoch(SimState *sim, SimNode *nodes, FlowState *flows,
                           HeapEntry *heap, int64_t num_nodes,
                           int64_t pkts_per_epoch, int32_t epoch) {
    sim->clock = 0;
    sim->last_seq = 0ULL;
    sim->next_seq = 1ULL;
    sim->next_pkt_id = ((uint64_t)epoch + 1ULL) * 1000000ULL + 1ULL;
    sim->rng = 0x243f6a8885a308d3ULL ^ ((uint64_t)epoch * 0x9e3779b97f4a7c15ULL);
    sim->heap_len = 0;
    sim->heap_cap = DES_HEAP_CAP;
    sim->num_nodes = num_nodes;
    sim->n_src = num_nodes / 6;
    sim->n_edge = num_nodes / 4;
    sim->n_core = num_nodes / 4;
    sim->n_egr = num_nodes / 6;
    sim->n_sink = num_nodes - (sim->n_src + sim->n_edge + sim->n_core + sim->n_egr);
    sim->edge_base = sim->n_src;
    sim->core_base = sim->edge_base + sim->n_edge;
    sim->egr_base = sim->core_base + sim->n_core;
    sim->sink_base = sim->egr_base + sim->n_egr;
    sim->num_flows = DES_MAX_FLOWS;
    sim->gen_remaining = pkts_per_epoch > sim->n_src ? (pkts_per_epoch - sim->n_src) : 0;
    sim->total_sent = 0;
    sim->total_delivered = 0;
    sim->total_dropped = 0;
    sim->in_flight = 0;
    sim->total_queued = 0;
    sim->in_transit_events = 0;
    sim->in_tx_events = 0;
    sim->in_retry_events = 0;
    sim->total_retries = 0;
    sim->total_retry_fires = 0;
    sim->total_drains = 0;
    sim->total_bp_signals = 0;
    sim->total_credit_grants = 0;
    sim->total_acks = 0;
    sim->total_link_flaps = 0;
    sim->total_probes = 0;
    sim->events_processed = 0;
    sim->epoch = epoch;
    sim->window_seq = 1;

    for (int64_t i = 0; i < num_nodes; i++) {
        int32_t role = DES_ROLE_SINK;
        if (i < sim->edge_base) role = DES_ROLE_SOURCE;
        else if (i < sim->core_base) role = DES_ROLE_EDGE;
        else if (i < sim->egr_base) role = DES_ROLE_CORE;
        else if (i < sim->sink_base) role = DES_ROLE_EGRESS;
        des_reset_node(&nodes[i], (int32_t)i, role);
    }

    des_connect_layers(nodes, 0, sim->n_src, sim->edge_base, sim->n_edge, 3, 4);
    des_connect_layers(nodes, sim->edge_base, sim->n_edge, sim->core_base, sim->n_core, 3, 6);
    des_connect_layers(nodes, sim->core_base, sim->n_core, sim->egr_base, sim->n_egr, 2, 10);
    des_connect_layers(nodes, sim->egr_base, sim->n_egr, sim->sink_base, sim->n_sink, 2, 5);

    int64_t f_per_src = sim->num_flows / sim->n_src;
    if (f_per_src < 1) f_per_src = 1;
    for (int64_t f = 0; f < sim->num_flows; f++) {
        FlowState *fl = &flows[f];
        fl->sent = 0;
        fl->acked = 0;
        fl->nacked = 0;
        fl->ecn_marks = 0;
        fl->rtt_sum = 0;
        fl->cwnd = 12 + (int32_t)(f & 7);
        fl->inflight_est = 0;
        fl->src_node = (int32_t)((f / f_per_src) % sim->n_src);
        fl->dst_node = (int32_t)(sim->sink_base + ((f * 7 + (int64_t)epoch * 3) % sim->n_sink));
        fl->prio = (int32_t)((f + (int64_t)epoch) & 3);
        fl->base_size = 192 + (int32_t)((f & 7) * 96);
    }

    for (int64_t s = 0; s < sim->n_src; s++) {
        int64_t start_t = (s * 3 + (int64_t)epoch * 5) & 31;
        int32_t f_id = (int32_t)((s * f_per_src) % sim->num_flows);
        Event ev = des_make_packet_generate((int32_t)s, flows[f_id].dst_node, f_id,
                                            flows[f_id].base_size,
                                            sim->rng ^ ((uint64_t)s * 131ULL), start_t);
        des_schedule(sim, heap, start_t, ev);
    }

    Event flap = des_make_link_flap((int32_t)(sim->core_base + ((int64_t)epoch % sim->n_core)),
                                    0, 1, 16);
    des_schedule(sim, heap, 240, flap);

    Event probe = des_make_stats_probe(epoch, 4, 0x517cc1b727220a95ULL ^ (uint64_t)epoch);
    des_schedule(sim, heap, 1800, probe);
}

static uint64_t des_run_epoch(SimState *sim, SimNode *nodes, FlowState *flows,
                              HeapEntry *heap, int64_t num_nodes,
                              int64_t pkts_per_epoch, int32_t epoch) {
    des_init_epoch(sim, nodes, flows, heap, num_nodes, pkts_per_epoch, epoch);

    while (sim->heap_len > 0) {
        HeapEntry entry = des_heap_pop(sim, heap);
        if (entry.time < sim->clock ||
            (entry.time == sim->clock && entry.seq <= sim->last_seq)) {
            des_fail("sim_des_events: non-monotonic event clock");
        }
        sim->clock = entry.time;
        sim->last_seq = entry.seq;
        sim->events_processed += 1;
        des_dispatch_event(sim, nodes, flows, heap, entry.time, entry.ev);
    }

    des_verify_invariants(sim, nodes, true);

    uint64_t acc = sim->checksum;
    acc = des_mix(acc, (uint64_t)sim->clock);
    acc = des_mix(acc, (uint64_t)sim->total_sent);
    acc = des_mix(acc, (uint64_t)sim->total_delivered);
    acc = des_mix(acc, (uint64_t)sim->total_dropped);
    acc = des_mix(acc, (uint64_t)sim->total_retries);
    acc = des_mix(acc, (uint64_t)sim->total_bp_signals);
    acc = des_mix(acc, (uint64_t)sim->total_credit_grants);
    acc = des_mix(acc, (uint64_t)sim->events_processed);
    for (int64_t i = 0; i < num_nodes; i++) {
        const SimNode *nd = &nodes[i];
        acc = des_mix(acc, (uint64_t)nd->rx_count ^ ((uint64_t)nd->tx_count << 20) ^
                           ((uint64_t)nd->q_max_seen << 44));
        acc = des_mix(acc, (uint64_t)nd->bytes_fwd ^ (uint64_t)nd->q_delay_sum);
    }
    for (int64_t f = 0; f < sim->num_flows; f++) {
        const FlowState *fl = &flows[f];
        acc = des_mix(acc, (uint64_t)fl->acked ^ ((uint64_t)fl->nacked << 16) ^
                           ((uint64_t)fl->ecn_marks << 32) ^ (uint64_t)fl->rtt_sum);
    }
    sim->checksum = acc;
    return acc;
}

static uint64_t des_bench(int64_t num_nodes, int64_t pkts_per_epoch, int64_t epochs) {
    if (num_nodes < 64 || num_nodes > 128 || pkts_per_epoch < 64 || epochs < 1) {
        des_fail("sim_des_events: invalid arguments");
    }
    SimState *sim = (SimState *)calloc(1, sizeof(SimState));
    SimNode *nodes = (SimNode *)calloc((size_t)num_nodes, sizeof(SimNode));
    FlowState *flows = (FlowState *)calloc(DES_MAX_FLOWS, sizeof(FlowState));
    HeapEntry *heap = (HeapEntry *)calloc(DES_HEAP_CAP, sizeof(HeapEntry));
    if (!sim || !nodes || !flows || !heap) {
        abort();
    }

    sim->checksum = DES_HASH_BASIS;
    for (int64_t ep = 0; ep < epochs; ep++) {
        (void)des_run_epoch(sim, nodes, flows, heap, num_nodes, pkts_per_epoch, (int32_t)ep);
    }
    uint64_t result = sim->checksum;

    free(heap);
    free(flows);
    free(nodes);
    free(sim);
    return result;
}

int main(int argc, char **argv) {
    int64_t num_nodes = argc > 1 ? strtoll(argv[1], 0, 10) : 0;
    int64_t pkts_per_epoch = argc > 2 ? strtoll(argv[2], 0, 10) : 0;
    int64_t epochs = argc > 3 ? strtoll(argv[3], 0, 10) : 0;
    printf("%" PRIu64 "\n", des_bench(num_nodes, pkts_per_epoch, epochs));
    return 0;
}
