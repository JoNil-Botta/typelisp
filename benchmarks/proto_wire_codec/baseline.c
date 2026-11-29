/* benchmarks/proto_wire_codec/baseline.c - clang C baseline for proto_wire_codec.
 *
 * Equivalent to benchmarks/proto_wire_codec/bench.tl: allocates reusable
 * batches of nested structured messages (TelemetryEnvelope -> RequestHeader +
 * repeated MetricSample) and reusable wire byte buffers. Each round perturbs
 * the batch deterministically, encodes all messages into a framed protobuf wire
 * stream covering LEB128 u64/i64 varints, ZigZag sint64, fixed64 and IEEE-754
 * f64 (via memcpy), packed repeated i32, length-delimited strings and raw
 * bytes, and nested submessages, decodes into a zeroed destination batch,
 * re-encodes into a second reusable buffer, asserts field-exact and byte-exact
 * roundtrip invariants, and prints a wrapping 64-bit FNV-1a checksum.
 */
#include <inttypes.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define PW_HASH_BASIS 0xcbf29ce484222325ULL
#define PW_HASH_PRIME 1099511628211ULL

#define PW_WT_VARINT 0ULL
#define PW_WT_FIXED64 1ULL
#define PW_WT_LEN 2ULL

#define PW_MAX_STR 32
#define PW_MAX_TOK 32
#define PW_MAX_PAY 40
#define PW_MAX_PACKED 12
#define PW_WIRE_STRIDE 768

typedef struct {
    uint64_t sample_id;
    int64_t delta_ns;
    double value;
    uint64_t flags_mask;
    int32_t bucket_len;
    int32_t sample_tag;
    int32_t buckets[12];
} MetricSample;

typedef struct {
    int64_t seq_num;
    int64_t clock_skew;
    int32_t svc_len;
    int32_t tok_len;
    uint8_t svc[32];
    uint8_t tok[32];
} RequestHeader;

typedef struct {
    uint64_t envelope_id;
    int64_t tenant_offset;
    int64_t priority_bias;
    double cpu_load;
    uint64_t trace_hash;
    RequestHeader header;
    MetricSample sample0;
    MetricSample sample1;
    int32_t code_len;
    int32_t region_len;
    int32_t payload_len;
    int32_t sample_count;
    int32_t codes[12];
    uint8_t region[32];
    uint8_t payload[40];
} TelemetryEnvelope;

typedef struct {
    int64_t pos;
} Cursor;

static uint64_t pw_mix(uint64_t h, uint64_t v) {
    return (h ^ v) * PW_HASH_PRIME;
}

static uint64_t pw_next_rng(uint64_t state) {
    return state * 6364136223846793005ULL + 1442695040888963407ULL;
}

static uint64_t pw_f64_to_bits(double v) {
    uint64_t bits = 0;
    memcpy(&bits, &v, sizeof(bits));
    return bits;
}

static double pw_f64_from_bits(uint64_t bits) {
    double v = 0.0;
    memcpy(&v, &bits, sizeof(v));
    return v;
}

static int64_t pw_u64_to_i64(uint64_t u) {
    int64_t v = 0;
    memcpy(&v, &u, sizeof(v));
    return v;
}

static int32_t pw_u64_to_i32(uint64_t u) {
    uint32_t low = (uint32_t)u;
    int32_t v = 0;
    memcpy(&v, &low, sizeof(v));
    return v;
}

static uint64_t pw_zigzag_encode(int64_t v) {
    uint64_t uv = (uint64_t)v;
    return (uv << 1) ^ (0ULL - (uv >> 63));
}

static int64_t pw_zigzag_decode(uint64_t zz) {
    return pw_u64_to_i64((zz >> 1) ^ (0ULL - (zz & 1ULL)));
}

static int64_t pw_encode_varint(uint8_t *buf, int64_t pos, uint64_t val) {
    uint64_t v = val;
    int64_t p = pos;
    while (v >= 128ULL) {
        buf[p++] = (uint8_t)((v & 127ULL) | 128ULL);
        v >>= 7;
    }
    buf[p++] = (uint8_t)v;
    return p;
}

static uint64_t pw_decode_varint(const uint8_t *buf, int64_t end, Cursor *cur) {
    uint64_t res = 0;
    uint64_t shift = 0;
    while (cur->pos < end) {
        uint8_t b = buf[cur->pos++];
        if (shift == 63ULL && b > 1U) {
            fprintf(stderr, "proto_wire_codec: varint overflow\n");
            abort();
        }
        res |= ((uint64_t)(b & 127U)) << shift;
        if ((b & 128U) == 0U) return res;
        shift += 7ULL;
        if (shift >= 64ULL) {
            fprintf(stderr, "proto_wire_codec: varint too long\n");
            abort();
        }
    }
    fprintf(stderr, "proto_wire_codec: truncated varint\n");
    abort();
}

static int64_t pw_encode_fixed64(uint8_t *buf, int64_t pos, uint64_t val) {
    buf[pos] = (uint8_t)(val & 255ULL);
    buf[pos + 1] = (uint8_t)((val >> 8) & 255ULL);
    buf[pos + 2] = (uint8_t)((val >> 16) & 255ULL);
    buf[pos + 3] = (uint8_t)((val >> 24) & 255ULL);
    buf[pos + 4] = (uint8_t)((val >> 32) & 255ULL);
    buf[pos + 5] = (uint8_t)((val >> 40) & 255ULL);
    buf[pos + 6] = (uint8_t)((val >> 48) & 255ULL);
    buf[pos + 7] = (uint8_t)((val >> 56) & 255ULL);
    return pos + 8;
}

static uint64_t pw_decode_fixed64(const uint8_t *buf, int64_t end, Cursor *cur) {
    int64_t p = cur->pos;
    if (p + 8 > end) {
        fprintf(stderr, "proto_wire_codec: truncated fixed64\n");
        abort();
    }
    cur->pos = p + 8;
    return ((uint64_t)buf[p]) |
           (((uint64_t)buf[p + 1]) << 8) |
           (((uint64_t)buf[p + 2]) << 16) |
           (((uint64_t)buf[p + 3]) << 24) |
           (((uint64_t)buf[p + 4]) << 32) |
           (((uint64_t)buf[p + 5]) << 40) |
           (((uint64_t)buf[p + 6]) << 48) |
           (((uint64_t)buf[p + 7]) << 56);
}

static int64_t pw_encode_tag(uint8_t *buf, int64_t pos, uint64_t field_num, uint64_t wt) {
    return pw_encode_varint(buf, pos, (field_num << 3) | wt);
}

static void pw_skip_unknown(const uint8_t *buf, int64_t end, Cursor *cur, uint64_t wt) {
    if (wt == PW_WT_VARINT) {
        (void)pw_decode_varint(buf, end, cur);
    } else if (wt == PW_WT_FIXED64) {
        (void)pw_decode_fixed64(buf, end, cur);
    } else if (wt == PW_WT_LEN) {
        int64_t slen = (int64_t)pw_decode_varint(buf, end, cur);
        if (slen < 0 || cur->pos + slen > end) {
            fprintf(stderr, "proto_wire_codec: truncated skip field\n");
            abort();
        }
        cur->pos += slen;
    } else {
        fprintf(stderr, "proto_wire_codec: unsupported wire type\n");
        abort();
    }
}

static int64_t pw_encode_bytes_field(uint8_t *buf, int64_t pos, uint64_t field_num,
                                     const uint8_t *src, int64_t slen) {
    int64_t p = pw_encode_tag(buf, pos, field_num, PW_WT_LEN);
    p = pw_encode_varint(buf, p, (uint64_t)slen);
    for (int64_t i = 0; i < slen; i++) buf[p++] = src[i];
    return p;
}

static int32_t pw_decode_bytes_field(const uint8_t *buf, int64_t end, Cursor *cur,
                                     uint8_t *dst, int64_t max_len) {
    int64_t slen = (int64_t)pw_decode_varint(buf, end, cur);
    if (slen < 0 || slen > max_len || cur->pos + slen > end) {
        fprintf(stderr, "proto_wire_codec: invalid bytes length\n");
        abort();
    }
    for (int64_t i = 0; i < slen; i++) dst[i] = buf[cur->pos++];
    return (int32_t)slen;
}

static int64_t pw_encode_packed_i32(uint8_t *buf, int64_t pos, uint64_t field_num,
                                    uint8_t *pack_buf, const int32_t *vals, int64_t count) {
    int64_t plen = 0;
    for (int64_t i = 0; i < count; i++) {
        plen = pw_encode_varint(pack_buf, plen, (uint64_t)(int64_t)vals[i]);
    }
    int64_t p = pw_encode_tag(buf, pos, field_num, PW_WT_LEN);
    p = pw_encode_varint(buf, p, (uint64_t)plen);
    for (int64_t i = 0; i < plen; i++) buf[p++] = pack_buf[i];
    return p;
}

static int32_t pw_decode_packed_i32(const uint8_t *buf, int64_t end, Cursor *cur,
                                    int32_t *dst, int64_t max_count) {
    int64_t plen = (int64_t)pw_decode_varint(buf, end, cur);
    int64_t sub_end = cur->pos + plen;
    if (plen < 0 || sub_end > end) {
        fprintf(stderr, "proto_wire_codec: invalid packed length\n");
        abort();
    }
    int64_t cnt = 0;
    while (cur->pos < sub_end) {
        uint64_t u = pw_decode_varint(buf, sub_end, cur);
        if (cnt >= max_count) {
            fprintf(stderr, "proto_wire_codec: packed i32 overflow\n");
            abort();
        }
        dst[cnt++] = pw_u64_to_i32(u);
    }
    return (int32_t)cnt;
}

static int64_t pw_encode_sample(const MetricSample *smp, uint8_t *dst, uint8_t *pack_buf) {
    int64_t p = 0;
    p = pw_encode_tag(dst, p, 1, PW_WT_VARINT);
    p = pw_encode_varint(dst, p, smp->sample_id);
    p = pw_encode_tag(dst, p, 2, PW_WT_VARINT);
    p = pw_encode_varint(dst, p, pw_zigzag_encode(smp->delta_ns));
    p = pw_encode_tag(dst, p, 3, PW_WT_FIXED64);
    p = pw_encode_fixed64(dst, p, pw_f64_to_bits(smp->value));
    p = pw_encode_tag(dst, p, 4, PW_WT_FIXED64);
    p = pw_encode_fixed64(dst, p, smp->flags_mask);
    p = pw_encode_packed_i32(dst, p, 5, pack_buf, smp->buckets, (int64_t)smp->bucket_len);
    p = pw_encode_tag(dst, p, 6, PW_WT_VARINT);
    p = pw_encode_varint(dst, p, (uint64_t)(int64_t)smp->sample_tag);
    return p;
}

static void pw_decode_sample(const uint8_t *buf, int64_t end, Cursor *cur, MetricSample *smp) {
    while (cur->pos < end) {
        uint64_t tag = pw_decode_varint(buf, end, cur);
        uint64_t field_num = tag >> 3;
        uint64_t wt = tag & 7ULL;
        if (field_num == 1 && wt == PW_WT_VARINT) {
            smp->sample_id = pw_decode_varint(buf, end, cur);
        } else if (field_num == 2 && wt == PW_WT_VARINT) {
            smp->delta_ns = pw_zigzag_decode(pw_decode_varint(buf, end, cur));
        } else if (field_num == 3 && wt == PW_WT_FIXED64) {
            smp->value = pw_f64_from_bits(pw_decode_fixed64(buf, end, cur));
        } else if (field_num == 4 && wt == PW_WT_FIXED64) {
            smp->flags_mask = pw_decode_fixed64(buf, end, cur);
        } else if (field_num == 5 && wt == PW_WT_LEN) {
            smp->bucket_len = pw_decode_packed_i32(buf, end, cur, smp->buckets, PW_MAX_PACKED);
        } else if (field_num == 6 && wt == PW_WT_VARINT) {
            smp->sample_tag = pw_u64_to_i32(pw_decode_varint(buf, end, cur));
        } else {
            pw_skip_unknown(buf, end, cur, wt);
        }
    }
}

static int64_t pw_encode_header(const RequestHeader *hdr, uint8_t *dst) {
    int64_t p = 0;
    p = pw_encode_tag(dst, p, 1, PW_WT_VARINT);
    p = pw_encode_varint(dst, p, (uint64_t)hdr->seq_num);
    p = pw_encode_bytes_field(dst, p, 2, hdr->svc, (int64_t)hdr->svc_len);
    p = pw_encode_bytes_field(dst, p, 3, hdr->tok, (int64_t)hdr->tok_len);
    p = pw_encode_tag(dst, p, 4, PW_WT_VARINT);
    p = pw_encode_varint(dst, p, pw_zigzag_encode(hdr->clock_skew));
    return p;
}

static void pw_decode_header(const uint8_t *buf, int64_t end, Cursor *cur, RequestHeader *hdr) {
    while (cur->pos < end) {
        uint64_t tag = pw_decode_varint(buf, end, cur);
        uint64_t field_num = tag >> 3;
        uint64_t wt = tag & 7ULL;
        if (field_num == 1 && wt == PW_WT_VARINT) {
            hdr->seq_num = pw_u64_to_i64(pw_decode_varint(buf, end, cur));
        } else if (field_num == 2 && wt == PW_WT_LEN) {
            hdr->svc_len = pw_decode_bytes_field(buf, end, cur, hdr->svc, PW_MAX_STR);
        } else if (field_num == 3 && wt == PW_WT_LEN) {
            hdr->tok_len = pw_decode_bytes_field(buf, end, cur, hdr->tok, PW_MAX_TOK);
        } else if (field_num == 4 && wt == PW_WT_VARINT) {
            hdr->clock_skew = pw_zigzag_decode(pw_decode_varint(buf, end, cur));
        } else {
            pw_skip_unknown(buf, end, cur, wt);
        }
    }
}

static int64_t pw_encode_envelope(const TelemetryEnvelope *env, uint8_t *msg_buf,
                                  uint8_t *sub_buf, uint8_t *leaf_buf, uint8_t *pack_buf) {
    int64_t p = 0;
    p = pw_encode_tag(msg_buf, p, 1, PW_WT_VARINT);
    p = pw_encode_varint(msg_buf, p, env->envelope_id);
    p = pw_encode_tag(msg_buf, p, 2, PW_WT_VARINT);
    p = pw_encode_varint(msg_buf, p, (uint64_t)env->tenant_offset);
    p = pw_encode_tag(msg_buf, p, 3, PW_WT_VARINT);
    p = pw_encode_varint(msg_buf, p, pw_zigzag_encode(env->priority_bias));
    p = pw_encode_tag(msg_buf, p, 4, PW_WT_FIXED64);
    p = pw_encode_fixed64(msg_buf, p, pw_f64_to_bits(env->cpu_load));
    p = pw_encode_tag(msg_buf, p, 5, PW_WT_FIXED64);
    p = pw_encode_fixed64(msg_buf, p, env->trace_hash);

    int64_t hlen = pw_encode_header(&env->header, sub_buf);
    p = pw_encode_bytes_field(msg_buf, p, 6, sub_buf, hlen);
    p = pw_encode_packed_i32(msg_buf, p, 7, pack_buf, env->codes, (int64_t)env->code_len);
    p = pw_encode_bytes_field(msg_buf, p, 8, env->region, (int64_t)env->region_len);
    p = pw_encode_bytes_field(msg_buf, p, 9, env->payload, (int64_t)env->payload_len);

    if (env->sample_count >= 1) {
        int64_t slen = pw_encode_sample(&env->sample0, leaf_buf, pack_buf);
        p = pw_encode_bytes_field(msg_buf, p, 10, leaf_buf, slen);
    }
    if (env->sample_count >= 2) {
        int64_t slen = pw_encode_sample(&env->sample1, leaf_buf, pack_buf);
        p = pw_encode_bytes_field(msg_buf, p, 10, leaf_buf, slen);
    }
    return p;
}

static void pw_decode_envelope(const uint8_t *buf, int64_t end, Cursor *cur,
                               TelemetryEnvelope *env) {
    env->sample_count = 0;
    while (cur->pos < end) {
        uint64_t tag = pw_decode_varint(buf, end, cur);
        uint64_t field_num = tag >> 3;
        uint64_t wt = tag & 7ULL;
        if (field_num == 1 && wt == PW_WT_VARINT) {
            env->envelope_id = pw_decode_varint(buf, end, cur);
        } else if (field_num == 2 && wt == PW_WT_VARINT) {
            env->tenant_offset = pw_u64_to_i64(pw_decode_varint(buf, end, cur));
        } else if (field_num == 3 && wt == PW_WT_VARINT) {
            env->priority_bias = pw_zigzag_decode(pw_decode_varint(buf, end, cur));
        } else if (field_num == 4 && wt == PW_WT_FIXED64) {
            env->cpu_load = pw_f64_from_bits(pw_decode_fixed64(buf, end, cur));
        } else if (field_num == 5 && wt == PW_WT_FIXED64) {
            env->trace_hash = pw_decode_fixed64(buf, end, cur);
        } else if (field_num == 6 && wt == PW_WT_LEN) {
            int64_t hlen = (int64_t)pw_decode_varint(buf, end, cur);
            int64_t sub_end = cur->pos + hlen;
            if (hlen < 0 || sub_end > end) {
                fprintf(stderr, "proto_wire_codec: invalid header length\n");
                abort();
            }
            pw_decode_header(buf, sub_end, cur, &env->header);
        } else if (field_num == 7 && wt == PW_WT_LEN) {
            env->code_len = pw_decode_packed_i32(buf, end, cur, env->codes, PW_MAX_PACKED);
        } else if (field_num == 8 && wt == PW_WT_LEN) {
            env->region_len = pw_decode_bytes_field(buf, end, cur, env->region, PW_MAX_STR);
        } else if (field_num == 9 && wt == PW_WT_LEN) {
            env->payload_len = pw_decode_bytes_field(buf, end, cur, env->payload, PW_MAX_PAY);
        } else if (field_num == 10 && wt == PW_WT_LEN) {
            int64_t slen = (int64_t)pw_decode_varint(buf, end, cur);
            int64_t sub_end = cur->pos + slen;
            if (slen < 0 || sub_end > end) {
                fprintf(stderr, "proto_wire_codec: invalid sample length\n");
                abort();
            }
            if (env->sample_count == 0) {
                pw_decode_sample(buf, sub_end, cur, &env->sample0);
                env->sample_count = 1;
            } else if (env->sample_count == 1) {
                pw_decode_sample(buf, sub_end, cur, &env->sample1);
                env->sample_count = 2;
            } else {
                fprintf(stderr, "proto_wire_codec: too many samples\n");
                abort();
            }
        } else {
            pw_skip_unknown(buf, end, cur, wt);
        }
    }
}

static int64_t pw_encode_batch(const TelemetryEnvelope *batch, int64_t m, uint8_t *wire,
                               uint8_t *msg_buf, uint8_t *sub_buf, uint8_t *leaf_buf,
                               uint8_t *pack_buf) {
    int64_t wpos = 0;
    for (int64_t i = 0; i < m; i++) {
        int64_t mlen = pw_encode_envelope(&batch[i], msg_buf, sub_buf, leaf_buf, pack_buf);
        wpos = pw_encode_varint(wire, wpos, (uint64_t)mlen);
        for (int64_t k = 0; k < mlen; k++) wire[wpos++] = msg_buf[k];
    }
    return wpos;
}

static void pw_clear_sample(MetricSample *smp) {
    for (int64_t i = 0; i < (int64_t)smp->bucket_len; i++) smp->buckets[i] = 0;
    smp->sample_id = 0;
    smp->delta_ns = 0;
    smp->value = 0.0;
    smp->flags_mask = 0;
    smp->bucket_len = 0;
    smp->sample_tag = 0;
}

static void pw_clear_envelope(TelemetryEnvelope *env) {
    env->envelope_id = 0;
    env->tenant_offset = 0;
    env->priority_bias = 0;
    env->cpu_load = 0.0;
    env->trace_hash = 0;
    env->header.seq_num = 0;
    env->header.clock_skew = 0;
    env->header.svc_len = 0;
    env->header.tok_len = 0;
    pw_clear_sample(&env->sample0);
    pw_clear_sample(&env->sample1);
    env->code_len = 0;
    env->region_len = 0;
    env->payload_len = 0;
    env->sample_count = 0;
}

static void pw_decode_batch(const uint8_t *wire, int64_t wlen, TelemetryEnvelope *batch,
                            int64_t m) {
    Cursor cur = {0};
    for (int64_t i = 0; i < m; i++) {
        int64_t mlen = (int64_t)pw_decode_varint(wire, wlen, &cur);
        int64_t sub_end = cur.pos + mlen;
        if (mlen < 0 || sub_end > wlen) {
            fprintf(stderr, "proto_wire_codec: invalid message frame length\n");
            abort();
        }
        pw_clear_envelope(&batch[i]);
        pw_decode_envelope(wire, sub_end, &cur, &batch[i]);
        if (cur.pos != sub_end) {
            fprintf(stderr, "proto_wire_codec: envelope frame underrun\n");
            abort();
        }
    }
    if (cur.pos != wlen) {
        fprintf(stderr, "proto_wire_codec: trailing wire bytes\n");
        abort();
    }
}

static void pw_assert_sample_eq(const MetricSample *a, const MetricSample *b) {
    if (a->sample_id != b->sample_id ||
        a->delta_ns != b->delta_ns ||
        pw_f64_to_bits(a->value) != pw_f64_to_bits(b->value) ||
        a->flags_mask != b->flags_mask ||
        a->bucket_len != b->bucket_len ||
        a->sample_tag != b->sample_tag) {
        fprintf(stderr, "proto_wire_codec: sample field mismatch\n");
        abort();
    }
    for (int64_t i = 0; i < (int64_t)a->bucket_len; i++) {
        if (a->buckets[i] != b->buckets[i]) {
            fprintf(stderr, "proto_wire_codec: sample bucket mismatch\n");
            abort();
        }
    }
}

static void pw_assert_bytes_eq(const uint8_t *a, const uint8_t *b, int64_t n) {
    for (int64_t i = 0; i < n; i++) {
        if (a[i] != b[i]) {
            fprintf(stderr, "proto_wire_codec: byte slice mismatch\n");
            abort();
        }
    }
}

static void pw_assert_envelope_eq(const TelemetryEnvelope *a, const TelemetryEnvelope *b) {
    if (a->envelope_id != b->envelope_id ||
        a->tenant_offset != b->tenant_offset ||
        a->priority_bias != b->priority_bias ||
        pw_f64_to_bits(a->cpu_load) != pw_f64_to_bits(b->cpu_load) ||
        a->trace_hash != b->trace_hash ||
        a->header.seq_num != b->header.seq_num ||
        a->header.clock_skew != b->header.clock_skew ||
        a->header.svc_len != b->header.svc_len ||
        a->header.tok_len != b->header.tok_len ||
        a->code_len != b->code_len ||
        a->region_len != b->region_len ||
        a->payload_len != b->payload_len ||
        a->sample_count != b->sample_count) {
        fprintf(stderr, "proto_wire_codec: envelope field mismatch\n");
        abort();
    }
    pw_assert_bytes_eq(a->header.svc, b->header.svc, (int64_t)a->header.svc_len);
    pw_assert_bytes_eq(a->header.tok, b->header.tok, (int64_t)a->header.tok_len);
    pw_assert_bytes_eq(a->region, b->region, (int64_t)a->region_len);
    pw_assert_bytes_eq(a->payload, b->payload, (int64_t)a->payload_len);
    for (int64_t i = 0; i < (int64_t)a->code_len; i++) {
        if (a->codes[i] != b->codes[i]) {
            fprintf(stderr, "proto_wire_codec: envelope packed i32 mismatch\n");
            abort();
        }
    }
    if (a->sample_count >= 1) pw_assert_sample_eq(&a->sample0, &b->sample0);
    if (a->sample_count >= 2) pw_assert_sample_eq(&a->sample1, &b->sample1);
}

static int32_t pw_copy_str(uint8_t *dst, const char *s) {
    int64_t n = (int64_t)strlen(s);
    for (int64_t i = 0; i < n; i++) dst[i] = (uint8_t)s[i];
    return (int32_t)n;
}

static uint64_t pw_fill_sample(MetricSample *smp, uint64_t seed, int64_t idx) {
    uint64_t st = pw_next_rng(seed);
    uint64_t st2 = pw_next_rng(st);
    uint64_t st3 = pw_next_rng(st2);
    uint64_t sign = (st & 1ULL) << 63;
    uint64_t exp = (1015ULL + ((st >> 1) & 15ULL)) << 52;
    uint64_t mant = st2 & 0x000fffffffffffffULL;
    int64_t blen = 4 + (int64_t)((st3 >> 40) & 7ULL);

    smp->sample_id = st >> (uint64_t)((idx & 3) * 12);
    if ((idx & 1) == 0) {
        smp->delta_ns = (int64_t)((st2 >> 8) & 0x0000000fffffffffULL);
    } else {
        smp->delta_ns = -(int64_t)(1ULL + ((st2 >> 8) & 0x0000000fffffffffULL));
    }
    smp->value = pw_f64_from_bits(sign | exp | mant);
    smp->flags_mask = st3;
    smp->bucket_len = (int32_t)blen;
    smp->sample_tag = (int32_t)((int64_t)((st3 >> 16) & 1023ULL) - 512);
    for (int64_t k = 0; k < blen; k++) {
        st3 = pw_next_rng(st3);
        int64_t raw = (int64_t)((st3 >> 24) & 65535ULL);
        smp->buckets[k] = ((k & 3) == 0) ? (int32_t)(-(1 + raw)) : (int32_t)raw;
    }
    return st3;
}

static uint64_t pw_init_batch(TelemetryEnvelope *batch, int64_t m) {
    static const char *svcs[4] = {
        "ingest-gateway", "billing-ledger", "trace-collector", "auth-verifier"
    };
    static const char *regions[4] = {
        "us-east-1a", "eu-west-1b", "ap-south-1c", "us-west-2d"
    };
    uint64_t st = 0x243f6a8885a308d3ULL;
    for (int64_t i = 0; i < m; i++) {
        st = pw_next_rng(st);
        TelemetryEnvelope *env = &batch[i];
        uint64_t r0 = st;
        uint64_t r1 = pw_next_rng(r0);
        uint64_t r2 = pw_next_rng(r1);
        int64_t clen = 4 + (int64_t)((r2 >> 44) & 7ULL);
        int64_t tlen = 8 + (int64_t)((r2 >> 36) & 15ULL);
        int64_t plen = 12 + (int64_t)((r2 >> 28) & 23ULL);
        st = r2;

        env->envelope_id = r0 >> (uint64_t)((i & 3) * 14);
        if ((i & 2) == 0) {
            env->tenant_offset = (int64_t)((r1 >> 16) & 0x000000ffffffULL);
        } else {
            env->tenant_offset = -(int64_t)(1ULL + ((r1 >> 16) & 0x000000ffffffULL));
        }
        if ((i & 1) == 0) {
            env->priority_bias = (int64_t)((r1 >> 4) & 0x000fffffULL);
        } else {
            env->priority_bias = -(int64_t)(1ULL + ((r1 >> 4) & 0x000fffffULL));
        }
        env->cpu_load = (double)((int64_t)((r2 >> 12) & 16383ULL) - 8192) * 0.0078125;
        env->trace_hash = r0 ^ r2;
        env->header.seq_num = ((i & 3) == 0) ? -(i + 1000) : (i * 97 + 17);
        env->header.clock_skew = (int64_t)((r1 >> 24) & 4095ULL) - 2048;
        env->header.svc_len = pw_copy_str(env->header.svc, svcs[i & 3]);
        env->header.tok_len = (int32_t)tlen;
        for (int64_t k = 0; k < tlen; k++) {
            st = pw_next_rng(st);
            env->header.tok[k] = (uint8_t)((st >> 48) & 255ULL);
        }
        env->code_len = (int32_t)clen;
        for (int64_t k = 0; k < clen; k++) {
            st = pw_next_rng(st);
            int64_t v = (int64_t)((st >> 32) & 4095ULL);
            env->codes[k] = ((k & 3) == 1) ? (int32_t)(-(1 + v)) : (int32_t)(200 + v);
        }
        env->region_len = pw_copy_str(env->region, regions[(i >> 2) & 3]);
        env->payload_len = (int32_t)plen;
        for (int64_t k = 0; k < plen; k++) {
            st = pw_next_rng(st);
            env->payload[k] = (uint8_t)((st >> 40) & 255ULL);
        }
        env->sample_count = ((i & 3) == 3) ? 1 : 2;
        st = pw_fill_sample(&env->sample0, st, i * 2);
        if (env->sample_count >= 2) {
            st = pw_fill_sample(&env->sample1, st, i * 2 + 1);
        } else {
            pw_clear_sample(&env->sample1);
        }
    }
    return st;
}

static void pw_perturb_batch(TelemetryEnvelope *batch, int64_t m, int64_t round) {
    uint64_t ru = (uint64_t)round;
    for (int64_t i = 0; i < m; i++) {
        TelemetryEnvelope *env = &batch[i];
        uint64_t iu = (uint64_t)i;
        int64_t delta = ((round * 31 + i * 17) & 1023) - 512;
        env->envelope_id += ru * 131ULL + iu + 1ULL;
        env->tenant_offset = pw_u64_to_i64((uint64_t)env->tenant_offset + (uint64_t)delta);
        env->priority_bias = pw_u64_to_i64(0ULL - ((uint64_t)env->priority_bias + (uint64_t)delta));
        env->cpu_load += (double)delta * 0.0078125;
        env->trace_hash ^= (ru + iu + 1ULL) * 0x9e3779b97f4a7c15ULL;
        env->header.seq_num = pw_u64_to_i64((uint64_t)env->header.seq_num + (uint64_t)(delta - 7));
        env->header.clock_skew = pw_u64_to_i64(0ULL - ((uint64_t)env->header.clock_skew + 13ULL));
        if (env->header.tok_len > 0) {
            int64_t ti = (round + i) % (int64_t)env->header.tok_len;
            env->header.tok[ti] ^= (uint8_t)((round + 29) & 255);
        }
        if (env->code_len > 0) {
            int64_t ci = (round + i) % (int64_t)env->code_len;
            env->codes[ci] = pw_u64_to_i32((uint64_t)(uint32_t)env->codes[ci] + (uint64_t)(uint32_t)(int32_t)delta);
        }
        if (env->payload_len > 0) {
            int64_t pi = (round * 3 + i) % (int64_t)env->payload_len;
            env->payload[pi] ^= (uint8_t)((i + 73) & 255);
        }
        env->sample0.sample_id += ru + 7ULL;
        env->sample0.delta_ns = pw_u64_to_i64((uint64_t)env->sample0.delta_ns - (uint64_t)delta);
        env->sample0.value = pw_f64_from_bits(
            pw_f64_to_bits(env->sample0.value) ^
            (((ru + 1ULL) * 0x0000123456789abcULL) & 0x000fffffffffffffULL));
        if (env->sample_count >= 2) {
            env->sample1.flags_mask ^= ru + iu * 17ULL;
            if (env->sample1.bucket_len > 0) {
                int64_t bi = (round + i) % (int64_t)env->sample1.bucket_len;
                env->sample1.buckets[bi] = pw_u64_to_i32(0ULL - (uint64_t)(uint32_t)env->sample1.buckets[bi]);
            }
        }
    }
}

static uint64_t pw_bench(int64_t m, int64_t rounds) {
    TelemetryEnvelope *src = (TelemetryEnvelope *)calloc((size_t)m, sizeof(TelemetryEnvelope));
    TelemetryEnvelope *dec = (TelemetryEnvelope *)calloc((size_t)m, sizeof(TelemetryEnvelope));
    uint8_t *wire = (uint8_t *)calloc((size_t)(m * PW_WIRE_STRIDE), sizeof(uint8_t));
    uint8_t *wire2 = (uint8_t *)calloc((size_t)(m * PW_WIRE_STRIDE), sizeof(uint8_t));
    uint8_t *msg_buf = (uint8_t *)calloc(1024, sizeof(uint8_t));
    uint8_t *sub_buf = (uint8_t *)calloc(512, sizeof(uint8_t));
    uint8_t *leaf_buf = (uint8_t *)calloc(512, sizeof(uint8_t));
    uint8_t *pack_buf = (uint8_t *)calloc(256, sizeof(uint8_t));
    if (!src || !dec || !wire || !wire2 || !msg_buf || !sub_buf || !leaf_buf || !pack_buf) {
        abort();
    }

    (void)pw_init_batch(src, m);

    uint64_t acc = PW_HASH_BASIS;
    for (int64_t round = 0; round < rounds; round++) {
        pw_perturb_batch(src, m, round);
        int64_t wlen = pw_encode_batch(src, m, wire, msg_buf, sub_buf, leaf_buf, pack_buf);
        pw_decode_batch(wire, wlen, dec, m);
        for (int64_t i = 0; i < m; i++) {
            pw_assert_envelope_eq(&src[i], &dec[i]);
        }
        int64_t wlen2 = pw_encode_batch(dec, m, wire2, msg_buf, sub_buf, leaf_buf, pack_buf);
        if (wlen != wlen2) {
            fprintf(stderr, "proto_wire_codec: wire length mismatch\n");
            abort();
        }
        acc = pw_mix(acc, (uint64_t)wlen);
        for (int64_t i = 0; i < wlen; i++) {
            uint8_t b = wire[i];
            if (b != wire2[i]) {
                fprintf(stderr, "proto_wire_codec: wire byte roundtrip mismatch\n");
                abort();
            }
            acc = pw_mix(acc, (uint64_t)b);
        }
    }

    free(src);
    free(dec);
    free(wire);
    free(wire2);
    free(msg_buf);
    free(sub_buf);
    free(leaf_buf);
    free(pack_buf);
    return acc;
}

int main(int argc, char **argv) {
    int64_t m = argc > 1 ? strtoll(argv[1], 0, 10) : 0;
    int64_t rounds = argc > 2 ? strtoll(argv[2], 0, 10) : 0;
    printf("%" PRIu64 "\n", pw_bench(m, rounds));
    return 0;
}
