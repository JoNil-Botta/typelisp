/* benchmarks/compress_lz77_huff/baseline.c - clang C baseline for compress_lz77_huff.
 *
 * Equivalent to benchmarks/compress_lz77_huff/bench.tl: generates a deterministic
 * ~64 KB structured byte buffer, runs a DEFLATE-style LZ77 hash-chain match finder
 * and length-limited (<= 12-bit) canonical Huffman encoder/decoder roundtrip over
 * runtime-selected rounds, asserts byte-exact roundtrip and non-trivial compression
 * ratio, and prints a wrapping 64-bit FNV-1a checksum of compressed + decoded bytes.
 */
#include <inttypes.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define LZ_HASH_BASIS 0xcbf29ce484222325ULL
#define LZ_HASH_PRIME 1099511628211ULL

static const uint16_t LZ_LEN_BASE[29] = {
    3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
    35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258
};

static const uint8_t LZ_LEN_EXTRA[29] = {
    0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
    3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0
};

static const uint16_t LZ_DIST_BASE[30] = {
    1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
    257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145,
    8193, 12289, 16385, 24577
};

static const uint8_t LZ_DIST_EXTRA[30] = {
    0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
    7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13
};

static uint64_t lz_mix(uint64_t h, uint64_t v) {
    return (h ^ v) * LZ_HASH_PRIME;
}

static int64_t lz_hash3(const uint8_t *src, int64_t pos) {
    uint32_t v = (((uint32_t)src[pos]) << 16) |
                 (((uint32_t)src[pos + 1]) << 8) |
                 ((uint32_t)src[pos + 2]);
    return (int64_t)((v * 0x1e35a7bdU) >> 20);
}

static int64_t lz_len_code(int64_t mlen) {
    if (mlen == 258) return 28;
    int64_t lo = 0, hi = 27;
    while (lo < hi) {
        int64_t mid = (lo + hi + 1) >> 1;
        if ((int64_t)LZ_LEN_BASE[mid] <= mlen) lo = mid;
        else hi = mid - 1;
    }
    return lo;
}

static int64_t lz_dist_code(int64_t dist) {
    int64_t lo = 0, hi = 29;
    while (lo < hi) {
        int64_t mid = (lo + hi + 1) >> 1;
        if ((int64_t)LZ_DIST_BASE[mid] <= dist) lo = mid;
        else hi = mid - 1;
    }
    return lo;
}

static uint16_t lz_bit_reverse(uint16_t code, int64_t bits) {
    uint16_t rev = 0;
    for (int64_t i = 0; i < bits; i++) {
        rev = (uint16_t)((rev << 1) | (code & 1U));
        code >>= 1;
    }
    return rev;
}

static int64_t lz_heap_push(uint64_t heap[286], int64_t size, uint64_t val) {
    heap[size] = val;
    int64_t i = size;
    while (i > 0) {
        int64_t p = (i - 1) >> 1;
        uint64_t pv = heap[p];
        if (pv > heap[i]) {
            heap[p] = heap[i];
            heap[i] = pv;
            i = p;
        } else {
            break;
        }
    }
    return size + 1;
}

static uint64_t lz_heap_pop(uint64_t heap[286], int64_t size) {
    uint64_t top = heap[0];
    int64_t last = size - 1;
    heap[0] = heap[last];
    int64_t i = 0;
    for (;;) {
        int64_t l = i * 2 + 1;
        int64_t r = l + 1;
        int64_t best = i;
        if (l < last && heap[l] < heap[best]) best = l;
        if (r < last && heap[r] < heap[best]) best = r;
        if (best == i) break;
        uint64_t tmp = heap[i];
        heap[i] = heap[best];
        heap[best] = tmp;
        i = best;
    }
    return top;
}

static void lz_build_lengths(const uint32_t *freqs, int64_t num_syms, uint8_t *lens) {
    uint64_t heap[286];
    uint16_t parent[576];
    uint8_t depth[576];
    uint16_t order[286];
    int32_t bl_count[13] = {0};
    int64_t hsize = 0;
    int64_t active = 0;

    for (int64_t s = 0; s < num_syms; s++) {
        lens[s] = 0;
        uint32_t f = freqs[s];
        if (f > 0) {
            hsize = lz_heap_push(heap, hsize, (((uint64_t)f) << 16) | (uint64_t)s);
            order[active] = (uint16_t)s;
            active++;
        }
    }
    if (active == 0) {
        lens[0] = 1;
        return;
    }
    if (active == 1) {
        lens[order[0]] = 1;
        return;
    }

    int64_t next_node = num_syms;
    while (hsize > 1) {
        uint64_t k1 = lz_heap_pop(heap, hsize--);
        uint64_t k2 = lz_heap_pop(heap, hsize--);
        int64_t n1 = (int64_t)(k1 & 65535ULL);
        int64_t n2 = (int64_t)(k2 & 65535ULL);
        uint64_t fsum = (k1 >> 16) + (k2 >> 16);
        parent[n1] = (uint16_t)next_node;
        parent[n2] = (uint16_t)next_node;
        parent[next_node] = 65535U;
        hsize = lz_heap_push(heap, hsize, (fsum << 16) | (uint64_t)next_node);
        next_node++;
    }

    depth[next_node - 1] = 0;
    for (int64_t idx = next_node - 2; idx >= 0; idx--) {
        if (idx >= num_syms || freqs[idx] > 0) {
            int64_t p = (int64_t)parent[idx];
            if (p != 65535) depth[idx] = (uint8_t)(depth[p] + 1);
        }
    }

    int64_t kraft = 0;
    for (int64_t i = 0; i < active; i++) {
        int64_t sym = (int64_t)order[i];
        int64_t d = (int64_t)depth[sym];
        if (d > 12) d = 12;
        bl_count[d]++;
        kraft += 1LL << (12 - d);
    }
    while (kraft > 4096) {
        for (int64_t b = 11; b > 0; b--) {
            if (bl_count[b] > 0) {
                bl_count[b]--;
                bl_count[b + 1]++;
                kraft -= 1LL << (11 - b);
                break;
            }
        }
    }
    while (kraft < 4096) {
        for (int64_t b = 2; b <= 12; b++) {
            int64_t add = 1LL << (12 - b);
            if (bl_count[b] > 0 && kraft + add <= 4096) {
                bl_count[b]--;
                bl_count[b - 1]++;
                kraft += add;
                break;
            }
        }
    }

    for (int64_t i = 1; i < active; i++) {
        uint16_t key_sym = order[i];
        uint32_t key_f = freqs[key_sym];
        int64_t j = i - 1;
        while (j >= 0) {
            uint16_t cur_sym = order[j];
            uint32_t cur_f = freqs[cur_sym];
            if (cur_f < key_f || (cur_f == key_f && cur_sym > key_sym)) {
                order[j + 1] = cur_sym;
                j--;
            } else {
                break;
            }
        }
        order[j + 1] = key_sym;
    }

    int64_t pos = 0;
    for (int64_t b = 1; b <= 12; b++) {
        for (int32_t k = 0; k < bl_count[b]; k++) {
            lens[order[pos++]] = (uint8_t)b;
        }
    }
}

static void lz_build_canonical(const uint8_t *lens, int64_t num_syms,
                               uint16_t *codes, uint16_t *table, bool fill_table) {
    uint16_t bl_count[13] = {0};
    uint16_t next_code[13] = {0};
    for (int64_t s = 0; s < num_syms; s++) {
        int64_t l = (int64_t)lens[s];
        if (l > 0) bl_count[l]++;
    }
    uint16_t code = 0;
    for (int64_t b = 1; b <= 12; b++) {
        code = (uint16_t)((code + bl_count[b - 1]) << 1);
        next_code[b] = code;
    }
    if (fill_table) {
        for (int64_t t = 0; t < 4096; t++) table[t] = 0;
    }
    for (int64_t s = 0; s < num_syms; s++) {
        int64_t l = (int64_t)lens[s];
        if (l == 0) {
            codes[s] = 0;
        } else {
            uint16_t c = next_code[l]++;
            uint16_t rev = lz_bit_reverse(c, l);
            codes[s] = rev;
            if (fill_table) {
                uint16_t entry = (uint16_t)((s << 4) | l);
                int64_t step = 1LL << l;
                for (int64_t idx = (int64_t)rev; idx < 4096; idx += step) {
                    table[idx] = entry;
                }
            }
        }
    }
}

static int64_t lz_lz77_encode(const uint8_t *src, int64_t n, uint16_t *head,
                              uint16_t *prev, uint16_t *tok_sym, uint16_t *tok_dist,
                              uint32_t *ll_freq, uint32_t *dist_freq) {
    for (int64_t i = 0; i < 4096; i++) head[i] = 0;
    for (int64_t i = 0; i < 286; i++) ll_freq[i] = 0;
    for (int64_t i = 0; i < 30; i++) dist_freq[i] = 0;

    int64_t pos = 0;
    int64_t tok_cnt = 0;
    while (pos < n) {
        int64_t best_len = 0;
        int64_t best_dist = 0;
        if (pos + 3 <= n) {
            int64_t h = lz_hash3(src, pos);
            int64_t cur = (int64_t)head[h];
            int64_t max_len = n - pos;
            if (max_len > 258) max_len = 258;
            prev[pos & 32767] = head[h];
            head[h] = (uint16_t)(pos + 1);
            for (int64_t chain = 0; cur > 0 && chain < 32; chain++) {
                int64_t cand = cur - 1;
                int64_t dist = pos - cand;
                if (dist <= 0 || dist > 32768) break;
                if (src[cand + best_len] == src[pos + best_len] &&
                    src[cand] == src[pos]) {
                    int64_t mlen = 1;
                    while (mlen < max_len && src[cand + mlen] == src[pos + mlen]) {
                        mlen++;
                    }
                    if (mlen >= 3 && mlen > best_len) {
                        best_len = mlen;
                        best_dist = dist;
                        if (best_len == max_len) break;
                    }
                }
                cur = (int64_t)prev[cand & 32767];
            }
        }
        if (best_len >= 3) {
            int64_t li = lz_len_code(best_len);
            int64_t di = lz_dist_code(best_dist);
            tok_sym[tok_cnt] = (uint16_t)(256 + (best_len - 3));
            tok_dist[tok_cnt] = (uint16_t)best_dist;
            tok_cnt++;
            ll_freq[257 + li]++;
            dist_freq[di]++;
            for (int64_t skip = 1; skip < best_len && pos + skip + 3 <= n; skip++) {
                int64_t p2 = pos + skip;
                int64_t h2 = lz_hash3(src, p2);
                prev[p2 & 32767] = head[h2];
                head[h2] = (uint16_t)(p2 + 1);
            }
            pos += best_len;
        } else {
            int64_t lit = (int64_t)src[pos];
            tok_sym[tok_cnt] = (uint16_t)lit;
            tok_dist[tok_cnt] = 0;
            tok_cnt++;
            ll_freq[lit]++;
            pos++;
        }
    }
    ll_freq[256] = 1;
    return tok_cnt;
}

static int64_t lz_huff_encode(int64_t orig_len, const uint16_t *tok_sym,
                              const uint16_t *tok_dist, int64_t tok_cnt,
                              const uint8_t *ll_len, const uint16_t *ll_code,
                              const uint8_t *d_len, const uint16_t *d_code,
                              uint8_t *comp) {
    uint32_t u_len = (uint32_t)orig_len;
    comp[0] = (uint8_t)(u_len & 255U);
    comp[1] = (uint8_t)((u_len >> 8) & 255U);
    comp[2] = (uint8_t)((u_len >> 16) & 255U);
    comp[3] = (uint8_t)((u_len >> 24) & 255U);
    int64_t out_pos = 4;
    for (int64_t i = 0; i < 286; i += 2) {
        comp[out_pos++] = (uint8_t)(ll_len[i] | (ll_len[i + 1] << 4));
    }
    for (int64_t i = 0; i < 30; i += 2) {
        comp[out_pos++] = (uint8_t)(d_len[i] | (d_len[i + 1] << 4));
    }

    uint64_t bitbuf = 0;
    uint32_t bitcnt = 0;
    for (int64_t i = 0; i < tok_cnt; i++) {
        int64_t sym = (int64_t)tok_sym[i];
        if (sym < 256) {
            bitbuf |= ((uint64_t)ll_code[sym]) << bitcnt;
            bitcnt += (uint32_t)ll_len[sym];
        } else {
            int64_t mlen = (sym - 256) + 3;
            int64_t dist = (int64_t)tok_dist[i];
            int64_t li = lz_len_code(mlen);
            int64_t lsym = 257 + li;
            uint32_t leb = (uint32_t)LZ_LEN_EXTRA[li];
            uint64_t lval = (uint64_t)(mlen - (int64_t)LZ_LEN_BASE[li]);
            int64_t di = lz_dist_code(dist);
            uint32_t deb = (uint32_t)LZ_DIST_EXTRA[di];
            uint64_t dval = (uint64_t)(dist - (int64_t)LZ_DIST_BASE[di]);
            bitbuf |= ((uint64_t)ll_code[lsym]) << bitcnt;
            bitcnt += (uint32_t)ll_len[lsym];
            if (leb > 0) {
                bitbuf |= lval << bitcnt;
                bitcnt += leb;
            }
            bitbuf |= ((uint64_t)d_code[di]) << bitcnt;
            bitcnt += (uint32_t)d_len[di];
            if (deb > 0) {
                bitbuf |= dval << bitcnt;
                bitcnt += deb;
            }
        }
        while (bitcnt >= 8) {
            comp[out_pos++] = (uint8_t)(bitbuf & 255ULL);
            bitbuf >>= 8;
            bitcnt -= 8;
        }
    }
    bitbuf |= ((uint64_t)ll_code[256]) << bitcnt;
    bitcnt += (uint32_t)ll_len[256];
    while (bitcnt >= 8) {
        comp[out_pos++] = (uint8_t)(bitbuf & 255ULL);
        bitbuf >>= 8;
        bitcnt -= 8;
    }
    if (bitcnt > 0) {
        comp[out_pos++] = (uint8_t)(bitbuf & 255ULL);
    }
    return out_pos;
}

static int64_t lz_huff_decode(const uint8_t *comp, int64_t comp_len,
                              uint16_t *ll_table, uint16_t *dist_table, uint8_t *dec) {
    int64_t orig_len = (int64_t)(((uint32_t)comp[0]) |
                                 (((uint32_t)comp[1]) << 8) |
                                 (((uint32_t)comp[2]) << 16) |
                                 (((uint32_t)comp[3]) << 24));
    uint8_t ll_len[286];
    uint8_t d_len[30];
    uint16_t tmp_codes[286];
    int64_t in_pos = 4;
    for (int64_t i = 0; i < 286; i += 2) {
        uint8_t packed = comp[in_pos++];
        ll_len[i] = (uint8_t)(packed & 15U);
        ll_len[i + 1] = (uint8_t)(packed >> 4);
    }
    for (int64_t i = 0; i < 30; i += 2) {
        uint8_t packed = comp[in_pos++];
        d_len[i] = (uint8_t)(packed & 15U);
        d_len[i + 1] = (uint8_t)(packed >> 4);
    }
    lz_build_canonical(ll_len, 286, tmp_codes, ll_table, true);
    lz_build_canonical(d_len, 30, tmp_codes, dist_table, true);

    uint64_t bitbuf = 0;
    uint32_t bitcnt = 0;
    int64_t out_pos = 0;
    for (;;) {
        while (bitcnt <= 48 && in_pos < comp_len) {
            bitbuf |= ((uint64_t)comp[in_pos++]) << bitcnt;
            bitcnt += 8;
        }
        uint16_t entry = ll_table[bitbuf & 4095ULL];
        uint32_t nb = (uint32_t)(entry & 15U);
        int64_t sym = (int64_t)(entry >> 4);
        if (nb == 0 || nb > bitcnt) {
            fprintf(stderr, "invalid litlen huffman code\n");
            abort();
        }
        bitbuf >>= nb;
        bitcnt -= nb;
        if (sym < 256) {
            if (out_pos >= orig_len) abort();
            dec[out_pos++] = (uint8_t)sym;
        } else if (sym == 256) {
            break;
        } else {
            int64_t li = sym - 257;
            uint32_t leb = (uint32_t)LZ_LEN_EXTRA[li];
            int64_t lextra = 0;
            if (leb > 0) {
                lextra = (int64_t)(bitbuf & ((1ULL << leb) - 1ULL));
                bitbuf >>= leb;
                bitcnt -= leb;
            }
            int64_t mlen = (int64_t)LZ_LEN_BASE[li] + lextra;
            uint16_t dentry = dist_table[bitbuf & 4095ULL];
            uint32_t dnb = (uint32_t)(dentry & 15U);
            int64_t di = (int64_t)(dentry >> 4);
            if (dnb == 0 || dnb > bitcnt) {
                fprintf(stderr, "invalid dist huffman code\n");
                abort();
            }
            bitbuf >>= dnb;
            bitcnt -= dnb;
            uint32_t deb = (uint32_t)LZ_DIST_EXTRA[di];
            int64_t dextra = 0;
            if (deb > 0) {
                dextra = (int64_t)(bitbuf & ((1ULL << deb) - 1ULL));
                bitbuf >>= deb;
                bitcnt -= deb;
            }
            int64_t dist = (int64_t)LZ_DIST_BASE[di] + dextra;
            if (dist <= 0 || dist > out_pos || out_pos + mlen > orig_len) {
                fprintf(stderr, "invalid lz77 backreference\n");
                abort();
            }
            int64_t src_pos = out_pos - dist;
            for (int64_t k = 0; k < mlen; k++) {
                dec[out_pos + k] = dec[src_pos + k];
            }
            out_pos += mlen;
        }
    }
    return out_pos;
}

static int64_t lz_push_str_bounded(uint8_t *dst, int64_t pos, int64_t n, const char *s) {
    int64_t slen = (int64_t)strlen(s);
    for (int64_t i = 0; i < slen && pos < n; i++) {
        dst[pos++] = (uint8_t)s[i];
    }
    return pos;
}

static void lz_fill_corpus(uint8_t *dst, int64_t n) {
    static const char *routes[4] = {
        "/api/v2/metrics/ingest ",
        "/api/v2/traces/query ",
        "/api/v2/logs/compact ",
        "/api/v2/health/status "
    };
    uint64_t state = 0x6a09e667f3bcc908ULL;
    int64_t pos = 0;
    int64_t rec = 0;
    while (pos < n) {
        state = state * 6364136223846793005ULL + 1442695040888963407ULL;
        uint64_t r = state >> 32;
        int64_t ri = (int64_t)(r & 3ULL);
        int64_t per = 1 + (rec & 3);
        int64_t rlen = 10 + (int64_t)((r >> 4) & 15ULL);
        int64_t base = 65 + (int64_t)((r >> 8) & 31ULL);
        pos = lz_push_str_bounded(dst, pos, n, "REC host=worker-0");
        if (pos < n) dst[pos++] = (uint8_t)(48 + (rec & 7));
        pos = lz_push_str_bounded(dst, pos, n, " path=");
        pos = lz_push_str_bounded(dst, pos, n, routes[ri]);
        pos = lz_push_str_bounded(dst, pos, n, "run=");
        for (int64_t k = 0; k < rlen && pos < n; k++) {
            dst[pos++] = (uint8_t)(base + (k % per));
        }
        pos = lz_push_str_bounded(dst, pos, n, " bin=");
        for (int64_t k = 0; k < 16 && pos < n; k++) {
            state = state * 6364136223846793005ULL + 1442695040888963407ULL;
            dst[pos++] = (uint8_t)((state >> 48) & 255ULL);
        }
        if (pos < n) dst[pos++] = 10U;
        rec++;
    }
}

static uint64_t lz_bench(int64_t n, int64_t rounds) {
    uint8_t *src = (uint8_t *)calloc((size_t)n, sizeof(uint8_t));
    uint8_t *comp = (uint8_t *)calloc((size_t)(n + n / 2 + 512), sizeof(uint8_t));
    uint8_t *dec = (uint8_t *)calloc((size_t)n, sizeof(uint8_t));
    uint16_t *head = (uint16_t *)calloc(4096, sizeof(uint16_t));
    uint16_t *prev = (uint16_t *)calloc(32768, sizeof(uint16_t));
    uint16_t *tok_sym = (uint16_t *)calloc((size_t)n, sizeof(uint16_t));
    uint16_t *tok_dist = (uint16_t *)calloc((size_t)n, sizeof(uint16_t));
    uint16_t *ll_table = (uint16_t *)calloc(4096, sizeof(uint16_t));
    uint16_t *dist_table = (uint16_t *)calloc(4096, sizeof(uint16_t));
    if (!src || !comp || !dec || !head || !prev || !tok_sym || !tok_dist ||
        !ll_table || !dist_table) abort();

    uint32_t ll_freq[286], dist_freq[30];
    uint8_t ll_len[286], d_len[30];
    uint16_t ll_code[286], d_code[30];
    uint64_t acc = LZ_HASH_BASIS;

    lz_fill_corpus(src, n);

    for (int64_t round = 0; round < rounds; round++) {
        for (int64_t p = (round * 19) & 255; p < n; p += 256) {
            src[p] = (uint8_t)((int64_t)src[p] ^ ((round + p) & 15));
        }
        int64_t tok_cnt = lz_lz77_encode(src, n, head, prev, tok_sym, tok_dist,
                                         ll_freq, dist_freq);
        lz_build_lengths(ll_freq, 286, ll_len);
        lz_build_lengths(dist_freq, 30, d_len);
        lz_build_canonical(ll_len, 286, ll_code, ll_table, false);
        lz_build_canonical(d_len, 30, d_code, dist_table, false);
        int64_t comp_len = lz_huff_encode(n, tok_sym, tok_dist, tok_cnt,
                                          ll_len, ll_code, d_len, d_code, comp);
        if (comp_len * 100 >= n * 65) {
            fprintf(stderr, "compression ratio below threshold\n");
            abort();
        }
        int64_t dec_len = lz_huff_decode(comp, comp_len, ll_table, dist_table, dec);
        if (dec_len != n) {
            fprintf(stderr, "decoded length mismatch\n");
            abort();
        }
        acc = lz_mix(acc, (uint64_t)comp_len);
        for (int64_t i = 0; i < comp_len; i++) {
            acc = lz_mix(acc, (uint64_t)comp[i]);
        }
        for (int64_t i = 0; i < n; i++) {
            uint8_t b = dec[i];
            if (b != src[i]) {
                fprintf(stderr, "lz77 huffman roundtrip mismatch\n");
                abort();
            }
            acc = lz_mix(acc, (uint64_t)b);
        }
    }

    free(src); free(comp); free(dec);
    free(head); free(prev);
    free(tok_sym); free(tok_dist);
    free(ll_table); free(dist_table);
    return acc;
}

int main(int argc, char **argv) {
    int64_t n = argc > 1 ? strtoll(argv[1], 0, 10) : 0;
    int64_t rounds = argc > 2 ? strtoll(argv[2], 0, 10) : 0;
    printf("%" PRIu64 "\n", lz_bench(n, rounds));
    return 0;
}
