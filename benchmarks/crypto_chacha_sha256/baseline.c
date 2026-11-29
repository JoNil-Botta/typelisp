/* benchmarks/crypto_chacha_sha256/baseline.c - clang C baseline for crypto_chacha_sha256.
 *
 * Equivalent to benchmarks/crypto_chacha_sha256/bench.tl: verifies RFC 8439
 * Section 2.3.2 ChaCha20 and FIPS 180-4 SHA-256 "abc" test vectors, then
 * encrypts a deterministic heap-allocated byte buffer in rounds with ChaCha20
 * (20 rounds, 16x u32 ARX state) chained with SHA-256 (64-round u32 compression),
 * asserts byte-exact ChaCha20 decrypt roundtrip on the final round, and prints
 * a wrapping 64-bit FNV-1a checksum.
 */
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#define CC_HASH_BASIS 0xcbf29ce484222325ULL
#define CC_HASH_PRIME 1099511628211ULL

static const uint32_t CC_SHA256_K[64] = {
    0x428a2f98U, 0x71374491U, 0xb5c0fbcfU, 0xe9b5dba5U,
    0x3956c25bU, 0x59f111f1U, 0x923f82a4U, 0xab1c5ed5U,
    0xd807aa98U, 0x12835b01U, 0x243185beU, 0x550c7dc3U,
    0x72be5d74U, 0x80deb1feU, 0x9bdc06a7U, 0xc19bf174U,
    0xe49b69c1U, 0xefbe4786U, 0x0fc19dc6U, 0x240ca1ccU,
    0x2de92c6fU, 0x4a7484aaU, 0x5cb0a9dcU, 0x76f988daU,
    0x983e5152U, 0xa831c66dU, 0xb00327c8U, 0xbf597fc7U,
    0xc6e00bf3U, 0xd5a79147U, 0x06ca6351U, 0x14292967U,
    0x27b70a85U, 0x2e1b2138U, 0x4d2c6dfcU, 0x53380d13U,
    0x650a7354U, 0x766a0abbU, 0x81c2c92eU, 0x92722c85U,
    0xa2bfe8a1U, 0xa81a664bU, 0xc24b8b70U, 0xc76c51a3U,
    0xd192e819U, 0xd6990624U, 0xf40e3585U, 0x106aa070U,
    0x19a4c116U, 0x1e376c08U, 0x2748774cU, 0x34b0bcb5U,
    0x391c0cb3U, 0x4ed8aa4aU, 0x5b9cca4fU, 0x682e6ff3U,
    0x748f82eeU, 0x78a5636fU, 0x84c87814U, 0x8cc70208U,
    0x90befffaU, 0xa4506cebU, 0xbef9a3f7U, 0xc67178f2U
};

static uint64_t cc_mix(uint64_t h, uint64_t v) {
    return (h ^ v) * CC_HASH_PRIME;
}

static uint32_t cc_rotl32(uint32_t x, uint32_t n) {
    return (x << n) | (x >> (32U - n));
}

static uint32_t cc_rotr32(uint32_t x, uint32_t n) {
    return (x >> n) | (x << (32U - n));
}

static uint32_t cc_load_le32(const uint8_t *buf, int64_t off) {
    return ((uint32_t)buf[off]) |
           (((uint32_t)buf[off + 1]) << 8) |
           (((uint32_t)buf[off + 2]) << 16) |
           (((uint32_t)buf[off + 3]) << 24);
}

static void cc_xor_le32(uint8_t *buf, int64_t off, uint32_t k) {
    uint32_t cur = ((uint32_t)buf[off]) |
                   (((uint32_t)buf[off + 1]) << 8) |
                   (((uint32_t)buf[off + 2]) << 16) |
                   (((uint32_t)buf[off + 3]) << 24);
    uint32_t v = cur ^ k;
    buf[off] = (uint8_t)(v & 255U);
    buf[off + 1] = (uint8_t)((v >> 8) & 255U);
    buf[off + 2] = (uint8_t)((v >> 16) & 255U);
    buf[off + 3] = (uint8_t)((v >> 24) & 255U);
}

static uint32_t cc_load_be32(const uint8_t *buf, int64_t off) {
    return (((uint32_t)buf[off]) << 24) |
           (((uint32_t)buf[off + 1]) << 16) |
           (((uint32_t)buf[off + 2]) << 8) |
           ((uint32_t)buf[off + 3]);
}

static void cc_store_be32(uint8_t *buf, int64_t off, uint32_t v) {
    buf[off] = (uint8_t)((v >> 24) & 255U);
    buf[off + 1] = (uint8_t)((v >> 16) & 255U);
    buf[off + 2] = (uint8_t)((v >> 8) & 255U);
    buf[off + 3] = (uint8_t)(v & 255U);
}

static void cc_qr(uint32_t x[16], int64_t ia, int64_t ib, int64_t ic, int64_t id) {
    uint32_t a = x[ia], b = x[ib], c = x[ic], d = x[id];
    a += b; d = cc_rotl32(d ^ a, 16U);
    c += d; b = cc_rotl32(b ^ c, 12U);
    a += b; d = cc_rotl32(d ^ a, 8U);
    c += d; b = cc_rotl32(b ^ c, 7U);
    x[ia] = a; x[ib] = b; x[ic] = c; x[id] = d;
}

static void cc_chacha20_block(const uint32_t key[8], uint32_t counter,
                              const uint32_t nonce[3], uint32_t out[16]) {
    uint32_t init[16] = {
        0x61707865U, 0x3320646eU, 0x79622d32U, 0x6b206574U,
        key[0], key[1], key[2], key[3], key[4], key[5], key[6], key[7],
        counter, nonce[0], nonce[1], nonce[2]
    };
    uint32_t x[16];
    for (int64_t i = 0; i < 16; i++) x[i] = init[i];

    for (int64_t r = 0; r < 10; r++) {
        cc_qr(x, 0, 4, 8, 12);
        cc_qr(x, 1, 5, 9, 13);
        cc_qr(x, 2, 6, 10, 14);
        cc_qr(x, 3, 7, 11, 15);
        cc_qr(x, 0, 5, 10, 15);
        cc_qr(x, 1, 6, 11, 12);
        cc_qr(x, 2, 7, 8, 13);
        cc_qr(x, 3, 4, 9, 14);
    }

    for (int64_t i = 0; i < 16; i++) out[i] = x[i] + init[i];
}

static void cc_chacha20_xor(uint8_t *buf, int64_t n, const uint32_t key[8],
                            uint32_t init_counter, const uint32_t nonce[3]) {
    uint32_t ks[16];
    uint32_t ctr = init_counter;
    int64_t off = 0;
    while (off + 64 <= n) {
        cc_chacha20_block(key, ctr, nonce, ks);
        for (int64_t w = 0; w < 16; w++) {
            cc_xor_le32(buf, off + w * 4, ks[w]);
        }
        ctr += 1U;
        off += 64;
    }
    if (off < n) {
        cc_chacha20_block(key, ctr, nonce, ks);
        int64_t rem = n - off;
        for (int64_t j = 0; j < rem; j++) {
            uint32_t word = ks[j >> 2];
            uint32_t shift = (uint32_t)((j & 3) << 3);
            uint8_t kb = (uint8_t)((word >> shift) & 255U);
            buf[off + j] ^= kb;
        }
    }
}

static void cc_sha256_compress(uint32_t state[8], const uint8_t *block, int64_t off) {
    uint32_t w[64];
    for (int64_t i = 0; i < 16; i++) {
        w[i] = cc_load_be32(block, off + i * 4);
    }
    for (int64_t i = 16; i < 64; i++) {
        uint32_t w15 = w[i - 15];
        uint32_t w2 = w[i - 2];
        uint32_t s0 = cc_rotr32(w15, 7U) ^ cc_rotr32(w15, 18U) ^ (w15 >> 3);
        uint32_t s1 = cc_rotr32(w2, 17U) ^ cc_rotr32(w2, 19U) ^ (w2 >> 10);
        w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }

    uint32_t a = state[0], b = state[1], c = state[2], d = state[3];
    uint32_t e = state[4], f = state[5], g = state[6], h = state[7];
    for (int64_t r = 0; r < 64; r++) {
        uint32_t s1 = cc_rotr32(e, 6U) ^ cc_rotr32(e, 11U) ^ cc_rotr32(e, 25U);
        uint32_t ch = (e & f) ^ ((~e) & g);
        uint32_t t1 = h + s1 + ch + CC_SHA256_K[r] + w[r];
        uint32_t s0 = cc_rotr32(a, 2U) ^ cc_rotr32(a, 13U) ^ cc_rotr32(a, 22U);
        uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
        uint32_t t2 = s0 + maj;
        h = g; g = f; f = e; e = d + t1;
        d = c; c = b; b = a; a = t1 + t2;
    }

    state[0] += a; state[1] += b; state[2] += c; state[3] += d;
    state[4] += e; state[5] += f; state[6] += g; state[7] += h;
}

static void cc_sha256(const uint8_t *data, int64_t n, uint32_t out[8]) {
    out[0] = 0x6a09e667U; out[1] = 0xbb67ae85U;
    out[2] = 0x3c6ef372U; out[3] = 0xa54ff53aU;
    out[4] = 0x510e527fU; out[5] = 0x9b05688cU;
    out[6] = 0x1f83d9abU; out[7] = 0x5be0cd19U;

    int64_t off = 0;
    while (off + 64 <= n) {
        cc_sha256_compress(out, data, off);
        off += 64;
    }

    uint8_t tail[64];
    for (int64_t i = 0; i < 64; i++) tail[i] = 0;
    int64_t rem = n - off;
    for (int64_t i = 0; i < rem; i++) tail[i] = data[off + i];
    tail[rem] = 128U;
    if (rem >= 56) {
        cc_sha256_compress(out, tail, 0);
        for (int64_t i = 0; i < 64; i++) tail[i] = 0;
    }
    uint64_t bits = ((uint64_t)n) << 3;
    cc_store_be32(tail, 56, (uint32_t)(bits >> 32));
    cc_store_be32(tail, 60, (uint32_t)bits);
    cc_sha256_compress(out, tail, 0);
}

static void cc_self_test(void) {
    static const uint32_t key[8] = {
        0x03020100U, 0x07060504U, 0x0b0a0908U, 0x0f0e0d0cU,
        0x13121110U, 0x17161514U, 0x1b1a1918U, 0x1f1e1d1cU
    };
    static const uint32_t nonce[3] = {0x09000000U, 0x4a000000U, 0x00000000U};
    static const uint32_t exp_cc[16] = {
        0xe4e7f110U, 0x15593bd1U, 0x1fdd0f50U, 0xc47120a3U,
        0xc7f4d1c7U, 0x0368c033U, 0x9aaa2204U, 0x4e6cd4c3U,
        0x466482d2U, 0x09aa9f07U, 0x05d7c214U, 0xa2028bd9U,
        0xd19c12b5U, 0xb94e16deU, 0xe883d0cbU, 0x4e3c50a2U
    };
    static const uint8_t abc[3] = {97U, 98U, 99U};
    static const uint32_t exp_sha[8] = {
        0xba7816bfU, 0x8f01cfeaU, 0x414140deU, 0x5dae2223U,
        0xb00361a3U, 0x96177a9cU, 0xb410ff61U, 0xf20015adU
    };

    uint32_t blk[16];
    cc_chacha20_block(key, 1U, nonce, blk);
    for (int64_t i = 0; i < 16; i++) {
        if (blk[i] != exp_cc[i]) {
            fprintf(stderr, "chacha20 rfc8439 vector mismatch\n");
            abort();
        }
    }

    uint32_t dig[8];
    cc_sha256(abc, 3, dig);
    for (int64_t i = 0; i < 8; i++) {
        if (dig[i] != exp_sha[i]) {
            fprintf(stderr, "sha256 fips180-4 vector mismatch\n");
            abort();
        }
    }
}

static uint64_t cc_bench(int64_t buf_len, int64_t rounds) {
    cc_self_test();
    uint8_t *buf = (uint8_t *)calloc((size_t)buf_len, sizeof(uint8_t));
    uint8_t *snap = (uint8_t *)calloc((size_t)buf_len, sizeof(uint8_t));
    if (!buf || !snap) abort();

    uint32_t key[8] = {
        0x243f6a88U, 0x85a308d3U, 0x13198a2eU, 0x03707344U,
        0xa4093822U, 0x299f31d0U, 0x082efa98U, 0xec4e6c89U
    };
    uint32_t nonce[3] = {0x452821e6U, 0x38d01377U, 0xbe5466cfU};
    uint32_t digest[8];
    uint64_t state = 0x9e3779b97f4a7c15ULL;
    uint64_t acc = CC_HASH_BASIS;

    for (int64_t i = 0; i < buf_len; i++) {
        state = state * 6364136223846793005ULL + 1442695040888963407ULL;
        buf[i] = (uint8_t)(state >> 56);
    }

    for (int64_t round = 0; round < rounds; round++) {
        if (round == rounds - 1) {
            for (int64_t i = 0; i < buf_len; i++) snap[i] = buf[i];
        }
        uint32_t ctr = (uint32_t)(round + 1);
        cc_chacha20_xor(buf, buf_len, key, ctr, nonce);
        cc_sha256(buf, buf_len, digest);
        for (int64_t i = 0; i < 8; i++) {
            acc = cc_mix(acc, (uint64_t)digest[i]);
        }
        int64_t step = buf_len >= 32 ? buf_len / 8 : 4;
        for (int64_t pos = 0; pos + 4 <= buf_len; pos += step) {
            acc = cc_mix(acc, (uint64_t)cc_load_le32(buf, pos));
        }
        if (round == rounds - 1) {
            cc_chacha20_xor(buf, buf_len, key, ctr, nonce);
            for (int64_t i = 0; i < buf_len; i++) {
                if (buf[i] != snap[i]) {
                    fprintf(stderr, "chacha20 roundtrip mismatch\n");
                    abort();
                }
            }
        } else {
            for (int64_t i = 0; i < 8; i++) key[i] = digest[i];
            nonce[0] = digest[0] ^ (uint32_t)round;
            nonce[1] = digest[3] + 0x9e3779b9U;
            nonce[2] = digest[7] ^ 0x85ebca6bU;
        }
    }

    free(buf);
    free(snap);
    return acc;
}

int main(int argc, char **argv) {
    int64_t buf_len = argc > 1 ? strtoll(argv[1], 0, 10) : 0;
    int64_t rounds = argc > 2 ? strtoll(argv[2], 0, 10) : 0;
    printf("%" PRIu64 "\n", cc_bench(buf_len, rounds));
    return 0;
}
