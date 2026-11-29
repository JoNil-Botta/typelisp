/* benchmarks/ray_bvh_trace/baseline.c - clang C baseline for ray_bvh_trace.
 *
 * Equivalent to benchmarks/ray_bvh_trace/bench.tl: each round builds a
 * deterministic 3D scene of tri_count triangles (72 enclosure triangles plus
 * skewed 8-triangle octahedra with round-dependent bounded motion), builds a
 * flat-array 8-bin SAH BVH (32-byte BvhNode, 48-byte Tri), validates BVH
 * structural invariants, traces img_size x img_size primary rays and 1-bounce
 * reflected rays using an f32 AABB slab test, Moller-Trumbore ray-triangle
 * intersection, and an explicit fixed-size 64-slot traversal stack with
 * near-first ordering, verifies hit/depth and brute-force spot-check
 * invariants, and folds hit IDs and exact IEEE-754 binary32 bit patterns into
 * a wrapping 64-bit FNV-1a checksum.
 */
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#pragma STDC FP_CONTRACT OFF

#define RB_HASH_BASIS 0xcbf29ce484222325ULL
#define RB_HASH_PRIME 1099511628211ULL

static const float RB_TMAX = 1048576.0f;
static const float RB_NEG_TMAX = -1048576.0f;
static const float RB_EPS = 0.0000152587890625f;
static const float RB_DET_EPS = 0.00000095367431640625f;
static const float RB_BOUNCE_BIAS = 0.0009765625f;
static const float RB_SAH_EPS = 0.0000152587890625f;

typedef struct {
    float v0x;
    float v0y;
    float v0z;
    float e1x;
    float e1y;
    float e1z;
    float e2x;
    float e2y;
    float e2z;
    float nx;
    float ny;
    float nz;
} Tri;

typedef struct {
    float min_x;
    float min_y;
    float min_z;
    float max_x;
    float max_y;
    float max_z;
    float cx;
    float cy;
    float cz;
} TriMeta;

typedef struct {
    float min_x;
    float min_y;
    float min_z;
    float max_x;
    float max_y;
    float max_z;
    int32_t left_first;
    int32_t count;
} BvhNode;

typedef struct {
    float t;
    float u;
    float v;
    int32_t tri_id;
} Hit;

typedef struct {
    int32_t node_count;
    int32_t max_depth;
} BuildState;

typedef struct {
    float min_x;
    float min_y;
    float min_z;
    float max_x;
    float max_y;
    float max_z;
    int32_t count;
} SahBin;

static uint64_t rb_mix(uint64_t h, uint64_t v) {
    return (h ^ v) * RB_HASH_PRIME;
}

static uint64_t rb_splitmix(uint64_t x) {
    uint64_t z = x + 0x9e3779b97f4a7c15ULL;
    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9ULL;
    z = (z ^ (z >> 27)) * 0x94d049bb133111ebULL;
    return z ^ (z >> 31);
}

static float rb_f32_min(float a, float b) {
    return a < b ? a : b;
}

static float rb_f32_max(float a, float b) {
    return a > b ? a : b;
}

static float rb_f32_abs(float x) {
    return x < 0.0f ? -x : x;
}

static uint32_t rb_f32_bits(float x) {
    uint32_t bits = 0;
    memcpy(&bits, &x, sizeof bits);
    return bits;
}

static float rb_safe_inv(float d) {
    float ad = rb_f32_abs(d);
    if (ad < RB_DET_EPS) {
        return d < 0.0f ? RB_NEG_TMAX : RB_TMAX;
    }
    return 1.0f / d;
}

static float rb_rng_unit(uint64_t state) {
    int32_t u = (int32_t)((state >> 48) & 1023ULL);
    return (float)u * 0.0009765625f;
}

static float rb_rng_signed(uint64_t state) {
    return (rb_rng_unit(state) * 2.0f) - 1.0f;
}

static float rb_half_area(
    float min_x,
    float min_y,
    float min_z,
    float max_x,
    float max_y,
    float max_z
) {
    float dx = max_x - min_x;
    float dy = max_y - min_y;
    float dz = max_z - min_z;
    return ((dx * dy) + (dy * dz)) + (dz * dx);
}

static void rb_set_tri(
    Tri *tris,
    TriMeta *metas,
    int64_t idx,
    float x0,
    float y0,
    float z0,
    float x1,
    float y1,
    float z1,
    float x2,
    float y2,
    float z2
) {
    float e1x = x1 - x0;
    float e1y = y1 - y0;
    float e1z = z1 - z0;
    float e2x = x2 - x0;
    float e2y = y2 - y0;
    float e2z = z2 - z0;
    float nx = (e1y * e2z) - (e1z * e2y);
    float ny = (e1z * e2x) - (e1x * e2z);
    float nz = (e1x * e2y) - (e1y * e2x);
    float min_x = rb_f32_min(x0, rb_f32_min(x1, x2));
    float min_y = rb_f32_min(y0, rb_f32_min(y1, y2));
    float min_z = rb_f32_min(z0, rb_f32_min(z1, z2));
    float max_x = rb_f32_max(x0, rb_f32_max(x1, x2));
    float max_y = rb_f32_max(y0, rb_f32_max(y1, y2));
    float max_z = rb_f32_max(z0, rb_f32_max(z1, z2));
    tris[idx].v0x = x0;
    tris[idx].v0y = y0;
    tris[idx].v0z = z0;
    tris[idx].e1x = e1x;
    tris[idx].e1y = e1y;
    tris[idx].e1z = e1z;
    tris[idx].e2x = e2x;
    tris[idx].e2y = e2y;
    tris[idx].e2z = e2z;
    tris[idx].nx = nx;
    tris[idx].ny = ny;
    tris[idx].nz = nz;
    metas[idx].min_x = min_x;
    metas[idx].min_y = min_y;
    metas[idx].min_z = min_z;
    metas[idx].max_x = max_x;
    metas[idx].max_y = max_y;
    metas[idx].max_z = max_z;
    metas[idx].cx = (min_x + max_x) * 0.5f;
    metas[idx].cy = (min_y + max_y) * 0.5f;
    metas[idx].cz = (min_z + max_z) * 0.5f;
}

static int64_t rb_add_quad(
    Tri *tris,
    TriMeta *metas,
    int64_t idx,
    int64_t limit,
    float ax,
    float ay,
    float az,
    float bx,
    float by,
    float bz,
    float cx,
    float cy,
    float cz,
    float dx,
    float dy,
    float dz
) {
    int64_t cur = idx;
    if (cur < limit) {
        rb_set_tri(tris, metas, cur, ax, ay, az, bx, by, bz, cx, cy, cz);
        cur = cur + 1;
    }
    if (cur < limit) {
        rb_set_tri(tris, metas, cur, ax, ay, az, cx, cy, cz, dx, dy, dz);
        cur = cur + 1;
    }
    return cur;
}

static void rb_build_scene(Tri *tris, TriMeta *metas, int64_t tri_count, int64_t round) {
    int64_t idx = 0;
    /* Floor: 4 x 4 quads = 32 triangles at y = -2.25. */
    for (int64_t iz = 0; iz < 4; iz++) {
        float z0 = -2.5f + ((float)iz * 2.0f);
        float z1 = z0 + 2.0f;
        for (int64_t ix = 0; ix < 4; ix++) {
            float x0 = -4.5f + ((float)ix * 2.25f);
            float x1 = x0 + 2.25f;
            float fy = -2.25f;
            idx = rb_add_quad(
                tris, metas, idx, tri_count,
                x0, fy, z0, x1, fy, z0, x1, fy, z1, x0, fy, z1
            );
        }
    }
    /* Back wall: 4 x 3 quads = 24 triangles at z = 5.5. */
    for (int64_t iy = 0; iy < 3; iy++) {
        float y0 = -2.25f + ((float)iy * 2.0f);
        float y1 = y0 + 2.0f;
        for (int64_t ix = 0; ix < 4; ix++) {
            float x0 = -4.5f + ((float)ix * 2.25f);
            float x1 = x0 + 2.25f;
            float bz = 5.5f;
            idx = rb_add_quad(
                tris, metas, idx, tri_count,
                x0, y0, bz, x1, y0, bz, x1, y1, bz, x0, y1, bz
            );
        }
    }
    /* Left and right slightly angled reflector walls: 2 x 2 quads each = 16 triangles. */
    for (int64_t wz = 0; wz < 2; wz++) {
        float z0 = -2.5f + ((float)wz * 4.0f);
        float z1 = z0 + 4.0f;
        float lx0 = -4.5f + ((float)wz * 0.25f);
        float lx1 = lx0 + 0.25f;
        float rx0 = 4.5f - ((float)wz * 0.25f);
        float rx1 = rx0 - 0.25f;
        for (int64_t wy = 0; wy < 2; wy++) {
            float y0 = -2.25f + ((float)wy * 3.0f);
            float y1 = y0 + 3.0f;
            idx = rb_add_quad(
                tris, metas, idx, tri_count,
                lx0, y0, z0, lx1, y0, z1, lx1, y1, z1, lx0, y1, z0
            );
            idx = rb_add_quad(
                tris, metas, idx, tri_count,
                rx0, y0, z0, rx0, y1, z0, rx1, y1, z1, rx1, y0, z1
            );
        }
    }
    /* Remaining triangles: skewed 8-triangle octahedra with round-dependent motion. */
    uint64_t rng = 0x243f6a8885a308d3ULL;
    int64_t oct = 0;
    while (idx < tri_count) {
        rng = rb_splitmix(rng);
        float cx0 = rb_rng_signed(rng) * 3.0f;
        rng = rb_splitmix(rng);
        float cy0 = (rb_rng_signed(rng) * 1.75f) + 0.5f;
        rng = rb_splitmix(rng);
        float cz0 = (rb_rng_signed(rng) * 2.5f) + 1.5f;
        rng = rb_splitmix(rng);
        float rx = 0.25f + (rb_rng_unit(rng) * 0.5f);
        rng = rb_splitmix(rng);
        float ry = 0.25f + (rb_rng_unit(rng) * 0.5f);
        rng = rb_splitmix(rng);
        float rz = 0.25f + (rb_rng_unit(rng) * 0.5f);
        rng = rb_splitmix(rng);
        float skx = rb_rng_signed(rng) * 0.125f;
        rng = rb_splitmix(rng);
        float sky = rb_rng_signed(rng) * 0.125f;
        rng = rb_splitmix(rng);
        float skz = rb_rng_signed(rng) * 0.125f;
        int64_t ph1 = ((round * 3) + oct) & 15;
        int64_t tw1 = ph1 < 8 ? (ph1 - 4) : (12 - ph1);
        int64_t ph2 = ((round * 5) + (oct * 3)) & 15;
        int64_t tw2 = ph2 < 8 ? (ph2 - 4) : (12 - ph2);
        float cx = cx0 + ((float)tw1 * 0.0625f);
        float cy = cy0 + ((float)tw2 * 0.03125f);
        float cz = cz0;
        float pxx = cx + rx, pxy = cy + sky, pxz = cz;
        float nxx = cx - rx, nxy = cy - sky, nxz = cz;
        float pyx = cx + skx, pyy = cy + ry, pyz = cz + skz;
        float nyx = cx - skx, nyy = cy - ry, nyz = cz - skz;
        float pzx = cx, pzy = cy, pzz = cz + rz;
        float nzx = cx, nzy = cy, nzz = cz - rz;

        if (idx < tri_count) {
            rb_set_tri(tris, metas, idx, pyx, pyy, pyz, pxx, pxy, pxz, pzx, pzy, pzz);
            idx = idx + 1;
        }
        if (idx < tri_count) {
            rb_set_tri(tris, metas, idx, pyx, pyy, pyz, pzx, pzy, pzz, nxx, nxy, nxz);
            idx = idx + 1;
        }
        if (idx < tri_count) {
            rb_set_tri(tris, metas, idx, pyx, pyy, pyz, nxx, nxy, nxz, nzx, nzy, nzz);
            idx = idx + 1;
        }
        if (idx < tri_count) {
            rb_set_tri(tris, metas, idx, pyx, pyy, pyz, nzx, nzy, nzz, pxx, pxy, pxz);
            idx = idx + 1;
        }
        if (idx < tri_count) {
            rb_set_tri(tris, metas, idx, nyx, nyy, nyz, pzx, pzy, pzz, pxx, pxy, pxz);
            idx = idx + 1;
        }
        if (idx < tri_count) {
            rb_set_tri(tris, metas, idx, nyx, nyy, nyz, nxx, nxy, nxz, pzx, pzy, pzz);
            idx = idx + 1;
        }
        if (idx < tri_count) {
            rb_set_tri(tris, metas, idx, nyx, nyy, nyz, nzx, nzy, nzz, nxx, nxy, nxz);
            idx = idx + 1;
        }
        if (idx < tri_count) {
            rb_set_tri(tris, metas, idx, nyx, nyy, nyz, pxx, pxy, pxz, nzx, nzy, nzz);
            idx = idx + 1;
        }
        oct = oct + 1;
    }
}

static float rb_meta_centroid(const TriMeta *m, int32_t axis) {
    if (axis == 0) {
        return m->cx;
    }
    if (axis == 1) {
        return m->cy;
    }
    return m->cz;
}

static void rb_subdivide(
    BvhNode *nodes,
    const TriMeta *metas,
    int32_t *tri_idx,
    BuildState *st,
    int32_t node_idx,
    int32_t first,
    int32_t count,
    int32_t depth
) {
    if (depth > st->max_depth) {
        st->max_depth = depth;
    }
    float bmin_x = RB_TMAX, bmin_y = RB_TMAX, bmin_z = RB_TMAX;
    float bmax_x = RB_NEG_TMAX, bmax_y = RB_NEG_TMAX, bmax_z = RB_NEG_TMAX;
    float cmin_x = RB_TMAX, cmin_y = RB_TMAX, cmin_z = RB_TMAX;
    float cmax_x = RB_NEG_TMAX, cmax_y = RB_NEG_TMAX, cmax_z = RB_NEG_TMAX;
    int64_t end = (int64_t)(first + count);
    for (int64_t i = (int64_t)first; i < end; i++) {
        const TriMeta *m = &metas[tri_idx[i]];
        bmin_x = rb_f32_min(bmin_x, m->min_x);
        bmin_y = rb_f32_min(bmin_y, m->min_y);
        bmin_z = rb_f32_min(bmin_z, m->min_z);
        bmax_x = rb_f32_max(bmax_x, m->max_x);
        bmax_y = rb_f32_max(bmax_y, m->max_y);
        bmax_z = rb_f32_max(bmax_z, m->max_z);
        cmin_x = rb_f32_min(cmin_x, m->cx);
        cmin_y = rb_f32_min(cmin_y, m->cy);
        cmin_z = rb_f32_min(cmin_z, m->cz);
        cmax_x = rb_f32_max(cmax_x, m->cx);
        cmax_y = rb_f32_max(cmax_y, m->cy);
        cmax_z = rb_f32_max(cmax_z, m->cz);
    }

    if (count <= 2 || depth >= 24) {
        nodes[node_idx].min_x = bmin_x;
        nodes[node_idx].min_y = bmin_y;
        nodes[node_idx].min_z = bmin_z;
        nodes[node_idx].max_x = bmax_x;
        nodes[node_idx].max_y = bmax_y;
        nodes[node_idx].max_z = bmax_z;
        nodes[node_idx].left_first = first;
        nodes[node_idx].count = count;
        return;
    }

    float ex = cmax_x - cmin_x;
    float ey = cmax_y - cmin_y;
    float ez = cmax_z - cmin_z;
    int32_t axis = 0;
    float extent = ex;
    float cmin = cmin_x;
    int32_t left_count = count / 2;
    if (ey > extent) {
        axis = 1;
        extent = ey;
        cmin = cmin_y;
    }
    if (ez > extent) {
        axis = 2;
        extent = ez;
        cmin = cmin_z;
    }

    if (extent > RB_SAH_EPS) {
        SahBin bins[8];
        float left_area[7];
        int32_t left_cnt[7];
        float right_area[7];
        int32_t right_cnt[7];
        float scale = 8.0f / extent;
        for (int64_t b = 0; b < 8; b++) {
            bins[b].min_x = RB_TMAX;
            bins[b].min_y = RB_TMAX;
            bins[b].min_z = RB_TMAX;
            bins[b].max_x = RB_NEG_TMAX;
            bins[b].max_y = RB_NEG_TMAX;
            bins[b].max_z = RB_NEG_TMAX;
            bins[b].count = 0;
        }
        for (int64_t i = (int64_t)first; i < end; i++) {
            const TriMeta *m = &metas[tri_idx[i]];
            float c = rb_meta_centroid(m, axis);
            int32_t bi = (int32_t)((c - cmin) * scale);
            if (bi < 0) bi = 0;
            if (bi > 7) bi = 7;
            bins[bi].min_x = rb_f32_min(bins[bi].min_x, m->min_x);
            bins[bi].min_y = rb_f32_min(bins[bi].min_y, m->min_y);
            bins[bi].min_z = rb_f32_min(bins[bi].min_z, m->min_z);
            bins[bi].max_x = rb_f32_max(bins[bi].max_x, m->max_x);
            bins[bi].max_y = rb_f32_max(bins[bi].max_y, m->max_y);
            bins[bi].max_z = rb_f32_max(bins[bi].max_z, m->max_z);
            bins[bi].count = bins[bi].count + 1;
        }
        float lmin_x = RB_TMAX, lmin_y = RB_TMAX, lmin_z = RB_TMAX;
        float lmax_x = RB_NEG_TMAX, lmax_y = RB_NEG_TMAX, lmax_z = RB_NEG_TMAX;
        int32_t lsum = 0;
        float rmin_x = RB_TMAX, rmin_y = RB_TMAX, rmin_z = RB_TMAX;
        float rmax_x = RB_NEG_TMAX, rmax_y = RB_NEG_TMAX, rmax_z = RB_NEG_TMAX;
        int32_t rsum = 0;
        for (int64_t s = 0; s < 7; s++) {
            if (bins[s].count > 0) {
                lmin_x = rb_f32_min(lmin_x, bins[s].min_x);
                lmin_y = rb_f32_min(lmin_y, bins[s].min_y);
                lmin_z = rb_f32_min(lmin_z, bins[s].min_z);
                lmax_x = rb_f32_max(lmax_x, bins[s].max_x);
                lmax_y = rb_f32_max(lmax_y, bins[s].max_y);
                lmax_z = rb_f32_max(lmax_z, bins[s].max_z);
                lsum = lsum + bins[s].count;
            }
            left_cnt[s] = lsum;
            left_area[s] = lsum > 0
                ? rb_half_area(lmin_x, lmin_y, lmin_z, lmax_x, lmax_y, lmax_z)
                : 0.0f;

            int64_t rs = 6 - s;
            if (bins[rs + 1].count > 0) {
                rmin_x = rb_f32_min(rmin_x, bins[rs + 1].min_x);
                rmin_y = rb_f32_min(rmin_y, bins[rs + 1].min_y);
                rmin_z = rb_f32_min(rmin_z, bins[rs + 1].min_z);
                rmax_x = rb_f32_max(rmax_x, bins[rs + 1].max_x);
                rmax_y = rb_f32_max(rmax_y, bins[rs + 1].max_y);
                rmax_z = rb_f32_max(rmax_z, bins[rs + 1].max_z);
                rsum = rsum + bins[rs + 1].count;
            }
            right_cnt[rs] = rsum;
            right_area[rs] = rsum > 0
                ? rb_half_area(rmin_x, rmin_y, rmin_z, rmax_x, rmax_y, rmax_z)
                : 0.0f;
        }

        int32_t best_split = -1;
        float best_cost = RB_TMAX;
        for (int64_t p = 0; p < 7; p++) {
            int32_t lc = left_cnt[p];
            int32_t rc = right_cnt[p];
            if (lc > 0 && rc > 0) {
                float cost = ((float)lc * left_area[p]) + ((float)rc * right_area[p]);
                if (cost < best_cost) {
                    best_cost = cost;
                    best_split = (int32_t)p;
                }
            }
        }
        if (best_split >= 0) {
            int64_t lo = (int64_t)first;
            int64_t hi = end - 1;
            while (lo <= hi) {
                const TriMeta *m = &metas[tri_idx[lo]];
                float c = rb_meta_centroid(m, axis);
                int32_t bi = (int32_t)((c - cmin) * scale);
                if (bi < 0) bi = 0;
                if (bi > 7) bi = 7;
                if (bi <= best_split) {
                    lo = lo + 1;
                } else {
                    int32_t tmp = tri_idx[lo];
                    tri_idx[lo] = tri_idx[hi];
                    tri_idx[hi] = tmp;
                    hi = hi - 1;
                }
            }
            int32_t part = (int32_t)lo - first;
            if (part > 0 && part < count) {
                left_count = part;
            }
        }
    }

    int32_t left_idx = st->node_count;
    int32_t right_idx = left_idx + 1;
    st->node_count = left_idx + 2;
    nodes[node_idx].min_x = bmin_x;
    nodes[node_idx].min_y = bmin_y;
    nodes[node_idx].min_z = bmin_z;
    nodes[node_idx].max_x = bmax_x;
    nodes[node_idx].max_y = bmax_y;
    nodes[node_idx].max_z = bmax_z;
    nodes[node_idx].left_first = left_idx;
    nodes[node_idx].count = 0;

    rb_subdivide(nodes, metas, tri_idx, st, left_idx, first, left_count, depth + 1);
    rb_subdivide(
        nodes, metas, tri_idx, st, right_idx, first + left_count, count - left_count, depth + 1
    );
}

static void rb_verify_bvh(
    const BvhNode *nodes,
    const int32_t *tri_idx,
    int32_t *seen,
    int64_t tri_count,
    const BuildState *st
) {
    if (st->node_count <= 0 || (int64_t)st->node_count > tri_count * 2) {
        fprintf(stderr, "ray_bvh_trace: invalid node count\n");
        abort();
    }
    if (st->max_depth >= 60) {
        fprintf(stderr, "ray_bvh_trace: bvh depth exceeded stack limit\n");
        abort();
    }
    for (int64_t i = 0; i < tri_count; i++) {
        seen[i] = 0;
    }
    int32_t stack[64];
    int64_t sp = 1;
    int64_t leaf_tris = 0;
    stack[0] = 0;
    while (sp > 0) {
        sp = sp - 1;
        const BvhNode *node = &nodes[stack[sp]];
        if (node->min_x > node->max_x || node->min_y > node->max_y || node->min_z > node->max_z) {
            fprintf(stderr, "ray_bvh_trace: inverted node bounds\n");
            abort();
        }
        if (node->count > 0) {
            int64_t k = (int64_t)node->left_first;
            int64_t end = k + (int64_t)node->count;
            for (; k < end; k++) {
                int64_t tid = (int64_t)tri_idx[k];
                if (tid < 0 || tid >= tri_count) {
                    fprintf(stderr, "ray_bvh_trace: triangle index out of range\n");
                    abort();
                }
                if (seen[tid] != 0) {
                    fprintf(stderr, "ray_bvh_trace: duplicate triangle in bvh\n");
                    abort();
                }
                seen[tid] = 1;
                leaf_tris = leaf_tris + 1;
            }
        } else {
            int64_t lidx = (int64_t)node->left_first;
            int64_t ridx = lidx + 1;
            if (lidx < 0 || ridx >= (int64_t)st->node_count) {
                fprintf(stderr, "ray_bvh_trace: child index out of range\n");
                abort();
            }
            const BvhNode *lc = &nodes[lidx];
            const BvhNode *rc = &nodes[ridx];
            if (lc->min_x < node->min_x || lc->min_y < node->min_y || lc->min_z < node->min_z ||
                lc->max_x > node->max_x || lc->max_y > node->max_y || lc->max_z > node->max_z) {
                fprintf(stderr, "ray_bvh_trace: left child exceeds parent bounds\n");
                abort();
            }
            if (rc->min_x < node->min_x || rc->min_y < node->min_y || rc->min_z < node->min_z ||
                rc->max_x > node->max_x || rc->max_y > node->max_y || rc->max_z > node->max_z) {
                fprintf(stderr, "ray_bvh_trace: right child exceeds parent bounds\n");
                abort();
            }
            stack[sp] = (int32_t)ridx;
            sp = sp + 1;
            stack[sp] = (int32_t)lidx;
            sp = sp + 1;
        }
    }
    if (leaf_tris != tri_count) {
        fprintf(stderr, "ray_bvh_trace: missing leaf triangles\n");
        abort();
    }
    for (int64_t i = 0; i < tri_count; i++) {
        if (seen[i] != 1) {
            fprintf(stderr, "ray_bvh_trace: triangle missing from bvh\n");
            abort();
        }
    }
}

static float rb_slab_hit(
    const BvhNode *node,
    float ox,
    float oy,
    float oz,
    float inv_dx,
    float inv_dy,
    float inv_dz,
    float best_t
) {
    float tx1 = (node->min_x - ox) * inv_dx;
    float tx2 = (node->max_x - ox) * inv_dx;
    float tmin = rb_f32_min(tx1, tx2);
    float tmax = rb_f32_max(tx1, tx2);

    float ty1 = (node->min_y - oy) * inv_dy;
    float ty2 = (node->max_y - oy) * inv_dy;
    float tmin_y = rb_f32_max(tmin, rb_f32_min(ty1, ty2));
    float tmax_y = rb_f32_min(tmax, rb_f32_max(ty1, ty2));

    float tz1 = (node->min_z - oz) * inv_dz;
    float tz2 = (node->max_z - oz) * inv_dz;
    float tmin_z = rb_f32_max(tmin_y, rb_f32_min(tz1, tz2));
    float tmax_z = rb_f32_min(tmax_y, rb_f32_max(tz1, tz2));

    if (tmax_z >= tmin_z && tmin_z < best_t && tmax_z > 0.0f) {
        return tmin_z > 0.0f ? tmin_z : 0.0f;
    }
    return RB_TMAX;
}

static void rb_intersect_tri(
    const Tri *tri,
    int32_t tri_id,
    float ox,
    float oy,
    float oz,
    float dx,
    float dy,
    float dz,
    Hit *hit
) {
    float hx = (dy * tri->e2z) - (dz * tri->e2y);
    float hy = (dz * tri->e2x) - (dx * tri->e2z);
    float hz = (dx * tri->e2y) - (dy * tri->e2x);
    float det = ((tri->e1x * hx) + (tri->e1y * hy)) + (tri->e1z * hz);
    float adet = rb_f32_abs(det);
    if (adet < RB_DET_EPS) {
        return;
    }
    float inv_det = 1.0f / det;
    float sx = ox - tri->v0x;
    float sy = oy - tri->v0y;
    float sz = oz - tri->v0z;
    float u = (((sx * hx) + (sy * hy)) + (sz * hz)) * inv_det;
    if (u < 0.0f || u > 1.0f) {
        return;
    }
    float qx = (sy * tri->e1z) - (sz * tri->e1y);
    float qy = (sz * tri->e1x) - (sx * tri->e1z);
    float qz = (sx * tri->e1y) - (sy * tri->e1x);
    float v = (((dx * qx) + (dy * qy)) + (dz * qz)) * inv_det;
    if (v < 0.0f || (u + v) > 1.0f) {
        return;
    }
    float t = (((tri->e2x * qx) + (tri->e2y * qy)) + (tri->e2z * qz)) * inv_det;
    if (t > RB_EPS && t < hit->t) {
        hit->t = t;
        hit->u = u;
        hit->v = v;
        hit->tri_id = tri_id;
    }
}

static void rb_trace_ray(
    const BvhNode *nodes,
    const Tri *tris,
    const int32_t *tri_idx,
    float ox,
    float oy,
    float oz,
    float dx,
    float dy,
    float dz,
    Hit *hit
) {
    float inv_dx = rb_safe_inv(dx);
    float inv_dy = rb_safe_inv(dy);
    float inv_dz = rb_safe_inv(dz);
    hit->t = RB_TMAX;
    hit->u = 0.0f;
    hit->v = 0.0f;
    hit->tri_id = -1;

    if (rb_slab_hit(&nodes[0], ox, oy, oz, inv_dx, inv_dy, inv_dz, hit->t) >= RB_TMAX) {
        return;
    }

    int32_t stack_node[64];
    float stack_dist[64];
    int64_t sp = 0;
    int64_t curr = 0;
    int64_t active = 1;

    while (active != 0) {
        const BvhNode *node = &nodes[curr];
        int64_t need_pop = 0;
        if (node->count > 0) {
            int64_t k = (int64_t)node->left_first;
            int64_t end = k + (int64_t)node->count;
            for (; k < end; k++) {
                int32_t tid = tri_idx[k];
                rb_intersect_tri(&tris[tid], tid, ox, oy, oz, dx, dy, dz, hit);
            }
            need_pop = 1;
        } else {
            int64_t left = (int64_t)node->left_first;
            int64_t right = left + 1;
            float dist_l = rb_slab_hit(&nodes[left], ox, oy, oz, inv_dx, inv_dy, inv_dz, hit->t);
            float dist_r = rb_slab_hit(&nodes[right], ox, oy, oz, inv_dx, inv_dy, inv_dz, hit->t);
            if (dist_l < RB_TMAX && dist_r < RB_TMAX) {
                if (dist_l <= dist_r) {
                    stack_node[sp] = (int32_t)right;
                    stack_dist[sp] = dist_r;
                    sp = sp + 1;
                    curr = left;
                } else {
                    stack_node[sp] = (int32_t)left;
                    stack_dist[sp] = dist_l;
                    sp = sp + 1;
                    curr = right;
                }
            } else if (dist_l < RB_TMAX) {
                curr = left;
            } else if (dist_r < RB_TMAX) {
                curr = right;
            } else {
                need_pop = 1;
            }
        }
        if (need_pop != 0) {
            int64_t found = 0;
            while (sp > 0 && found == 0) {
                sp = sp - 1;
                if (stack_dist[sp] < hit->t) {
                    curr = (int64_t)stack_node[sp];
                    found = 1;
                }
            }
            if (found == 0) {
                active = 0;
            }
        }
    }
}

static void rb_trace_brute(
    const Tri *tris,
    int64_t tri_count,
    float ox,
    float oy,
    float oz,
    float dx,
    float dy,
    float dz,
    Hit *hit
) {
    hit->t = RB_TMAX;
    hit->u = 0.0f;
    hit->v = 0.0f;
    hit->tri_id = -1;
    for (int64_t i = 0; i < tri_count; i++) {
        rb_intersect_tri(&tris[i], (int32_t)i, ox, oy, oz, dx, dy, dz, hit);
    }
}

static uint64_t rb_render_round(
    const BvhNode *nodes,
    const Tri *tris,
    const int32_t *tri_idx,
    int32_t *hit_id,
    float *hit_t,
    int32_t *bounce_id,
    float *bounce_t,
    float *shade,
    int64_t tri_count,
    int64_t img_size,
    int64_t round,
    int32_t node_count,
    uint64_t acc
) {
    float cam_x = -0.375f + ((float)(round % 7) * 0.125f);
    float cam_y = 0.75f + ((float)((round * 3) % 5) * 0.0625f);
    float cam_z = -7.5f;
    float cam_tilt = (float)((round % 5) - 2) * 0.03125f;
    float inv_size = 1.0f / (float)img_size;
    Hit prim_hit = {RB_TMAX, 0.0f, 0.0f, -1};
    Hit b_hit = {RB_TMAX, 0.0f, 0.0f, -1};

    for (int64_t py = 0; py < img_size; py++) {
        float ndc_y = 1.0f - ((((float)py + 0.5f) * inv_size) * 2.0f);
        float dy = (ndc_y * 0.75f) - 0.125f;
        int64_t row_base = py * img_size;
        for (int64_t px = 0; px < img_size; px++) {
            float ndc_x = ((((float)px + 0.5f) * inv_size) * 2.0f) - 1.0f;
            float dx = (ndc_x * 0.75f) + cam_tilt;
            float dz = 1.5f;
            int64_t pix = row_base + px;

            rb_trace_ray(nodes, tris, tri_idx, cam_x, cam_y, cam_z, dx, dy, dz, &prim_hit);
            if (prim_hit.tri_id < 0) {
                hit_id[pix] = -1;
                hit_t[pix] = 0.0f;
                bounce_id[pix] = -1;
                bounce_t[pix] = 0.0f;
                shade[pix] = 0.0f;
            } else {
                const Tri *tri = &tris[prim_hit.tri_id];
                float hx = cam_x + (prim_hit.t * dx);
                float hy = cam_y + (prim_hit.t * dy);
                float hz = cam_z + (prim_hit.t * dz);
                float nx = tri->nx;
                float ny = tri->ny;
                float nz = tri->nz;
                float dn = ((dx * nx) + (dy * ny)) + (dz * nz);
                float n2 = ((nx * nx) + (ny * ny)) + (nz * nz);
                if (dn > 0.0f) {
                    nx = -nx;
                    ny = -ny;
                    nz = -nz;
                    dn = -dn;
                }
                float r_scale = (2.0f * dn) / n2;
                float rx = dx - (r_scale * nx);
                float ry = dy - (r_scale * ny);
                float rz = dz - (r_scale * nz);
                float max_n = rb_f32_max(
                    rb_f32_abs(nx),
                    rb_f32_max(rb_f32_abs(ny), rb_f32_abs(nz))
                );
                float inv_max_n = 1.0f / max_n;
                float ox2 = hx + ((nx * inv_max_n) * RB_BOUNCE_BIAS);
                float oy2 = hy + ((ny * inv_max_n) * RB_BOUNCE_BIAS);
                float oz2 = hz + ((nz * inv_max_n) * RB_BOUNCE_BIAS);
                float nl = ((nx * 0.5f) + (ny * 1.0f)) + (nz * -0.75f);
                float diff = nl > 0.0f ? ((nl * inv_max_n) * 0.5f) : 0.0f;
                float prim_val = (0.125f + diff) + (0.25f * (prim_hit.u + prim_hit.v));

                hit_id[pix] = prim_hit.tri_id;
                hit_t[pix] = prim_hit.t;

                rb_trace_ray(nodes, tris, tri_idx, ox2, oy2, oz2, rx, ry, rz, &b_hit);
                if (b_hit.tri_id < 0) {
                    bounce_id[pix] = -1;
                    bounce_t[pix] = 0.0f;
                    shade[pix] = prim_val;
                } else {
                    const Tri *btri = &tris[b_hit.tri_id];
                    float bnx = btri->nx;
                    float bny = btri->ny;
                    float bnz = btri->nz;
                    float bdn = ((rx * bnx) + (ry * bny)) + (rz * bnz);
                    if (bdn > 0.0f) {
                        bnx = -bnx;
                        bny = -bny;
                        bnz = -bnz;
                    }
                    float bmax_n = rb_f32_max(
                        rb_f32_abs(bnx),
                        rb_f32_max(rb_f32_abs(bny), rb_f32_abs(bnz))
                    );
                    float binv_max = 1.0f / bmax_n;
                    float bnl = ((bnx * 0.5f) + (bny * 1.0f)) + (bnz * -0.75f);
                    float bdiff = bnl > 0.0f ? ((bnl * binv_max) * 0.25f) : 0.0f;
                    float atten = 1.0f / (1.0f + (0.125f * b_hit.t));
                    bounce_id[pix] = b_hit.tri_id;
                    bounce_t[pix] = b_hit.t;
                    shade[pix] = prim_val + ((0.125f + bdiff) * atten);
                }
            }
        }
    }

    int64_t pixels = img_size * img_size;
    int64_t prim_hits = 0;
    int64_t bounce_hits = 0;
    float min_t = RB_TMAX;
    float max_t = 0.0f;

    for (int64_t p = 0; p < pixels; p++) {
        int32_t hid = hit_id[p];
        float ht = hit_t[p];
        int32_t bid = bounce_id[p];
        float bt = bounce_t[p];
        float sh = shade[p];
        if (hid == -1) {
            if (ht != 0.0f || bid != -1 || bt != 0.0f || sh != 0.0f) {
                fprintf(stderr, "ray_bvh_trace: corrupt miss pixel\n");
                abort();
            }
        } else {
            if (hid < 0 || (int64_t)hid >= tri_count) {
                fprintf(stderr, "ray_bvh_trace: primary hit id out of range\n");
                abort();
            }
            if (!(ht > 2.0f) || !(ht < 16.0f)) {
                fprintf(stderr, "ray_bvh_trace: primary depth out of bounds\n");
                abort();
            }
            if (!(sh >= 0.125f)) {
                fprintf(stderr, "ray_bvh_trace: primary shade below ambient floor\n");
                abort();
            }
            prim_hits = prim_hits + 1;
            min_t = rb_f32_min(min_t, ht);
            max_t = rb_f32_max(max_t, ht);
            if (bid == -1) {
                if (bt != 0.0f) {
                    fprintf(stderr, "ray_bvh_trace: corrupt bounce miss depth\n");
                    abort();
                }
            } else {
                if (bid < 0 || (int64_t)bid >= tri_count) {
                    fprintf(stderr, "ray_bvh_trace: bounce hit id out of range\n");
                    abort();
                }
                if (!(bt > RB_EPS) || !(bt < 32.0f)) {
                    fprintf(stderr, "ray_bvh_trace: bounce depth out of bounds\n");
                    abort();
                }
                bounce_hits = bounce_hits + 1;
            }
        }
    }
    if (prim_hits <= pixels / 4 || prim_hits >= pixels) {
        fprintf(stderr, "ray_bvh_trace: primary hit coverage out of range\n");
        abort();
    }
    if (bounce_hits <= prim_hits / 8) {
        fprintf(stderr, "ray_bvh_trace: bounce hit coverage too low\n");
        abort();
    }
    if (!(min_t < max_t)) {
        fprintf(stderr, "ray_bvh_trace: degenerate depth spread\n");
        abort();
    }

    int64_t stride = pixels / 64;
    int64_t step = stride < 1 ? 1 : stride;
    Hit brute = {RB_TMAX, 0.0f, 0.0f, -1};
    for (int64_t sample_p = (round * 17) % step; sample_p < pixels; sample_p += step) {
        int64_t sy = sample_p / img_size;
        int64_t sx = sample_p % img_size;
        float ndc_y = 1.0f - ((((float)sy + 0.5f) * inv_size) * 2.0f);
        float ndc_x = ((((float)sx + 0.5f) * inv_size) * 2.0f) - 1.0f;
        float dx = (ndc_x * 0.75f) + cam_tilt;
        float dy = (ndc_y * 0.75f) - 0.125f;
        float dz = 1.5f;
        int32_t got_id = hit_id[sample_p];
        float got_t = hit_t[sample_p];
        rb_trace_brute(tris, tri_count, cam_x, cam_y, cam_z, dx, dy, dz, &brute);
        if (brute.tri_id < 0) {
            if (got_id >= 0) {
                fprintf(stderr, "ray_bvh_trace: bvh false hit vs brute force\n");
                abort();
            }
        } else {
            if (got_id < 0) {
                fprintf(stderr, "ray_bvh_trace: bvh missed hit vs brute force\n");
                abort();
            }
            if (rb_f32_abs(brute.t - got_t) > RB_BOUNCE_BIAS) {
                fprintf(stderr, "ray_bvh_trace: bvh depth mismatch vs brute force\n");
                abort();
            }
        }
    }

    uint64_t h = acc;
    h = rb_mix(h, (uint64_t)(uint32_t)node_count);
    h = rb_mix(h, (uint64_t)prim_hits);
    h = rb_mix(h, (uint64_t)bounce_hits);
    for (int64_t p = 0; p < pixels; p++) {
        h = rb_mix(h, (uint64_t)(uint32_t)(hit_id[p] + 1));
        h = rb_mix(h, (uint64_t)rb_f32_bits(hit_t[p]));
        h = rb_mix(h, (uint64_t)(uint32_t)(bounce_id[p] + 1));
        h = rb_mix(h, (uint64_t)rb_f32_bits(bounce_t[p]));
        h = rb_mix(h, (uint64_t)rb_f32_bits(shade[p]));
    }
    return h;
}

static uint64_t rb_bench(int64_t tri_count, int64_t img_size, int64_t rounds) {
    if (tri_count < 128 || img_size < 16 || rounds < 1) {
        fprintf(stderr, "ray_bvh_trace: invalid arguments\n");
        abort();
    }
    int64_t pixels = img_size * img_size;
    int64_t max_nodes = tri_count * 2;
    Tri *tris = (Tri *)calloc((size_t)tri_count, sizeof(Tri));
    TriMeta *metas = (TriMeta *)calloc((size_t)tri_count, sizeof(TriMeta));
    BvhNode *nodes = (BvhNode *)calloc((size_t)max_nodes, sizeof(BvhNode));
    int32_t *tri_idx = (int32_t *)calloc((size_t)tri_count, sizeof(int32_t));
    int32_t *seen = (int32_t *)calloc((size_t)tri_count, sizeof(int32_t));
    int32_t *hit_id = (int32_t *)calloc((size_t)pixels, sizeof(int32_t));
    float *hit_t = (float *)calloc((size_t)pixels, sizeof(float));
    int32_t *bounce_id = (int32_t *)calloc((size_t)pixels, sizeof(int32_t));
    float *bounce_t = (float *)calloc((size_t)pixels, sizeof(float));
    float *shade = (float *)calloc((size_t)pixels, sizeof(float));
    if (!tris || !metas || !nodes || !tri_idx || !seen ||
        !hit_id || !hit_t || !bounce_id || !bounce_t || !shade) {
        abort();
    }

    uint64_t acc = RB_HASH_BASIS;
    for (int64_t round = 0; round < rounds; round++) {
        rb_build_scene(tris, metas, tri_count, round);
        for (int64_t i = 0; i < tri_count; i++) {
            tri_idx[i] = (int32_t)i;
        }
        BuildState st = {1, 0};
        rb_subdivide(nodes, metas, tri_idx, &st, 0, 0, (int32_t)tri_count, 0);
        rb_verify_bvh(nodes, tri_idx, seen, tri_count, &st);
        acc = rb_render_round(
            nodes, tris, tri_idx,
            hit_id, hit_t, bounce_id, bounce_t, shade,
            tri_count, img_size, round, st.node_count, acc
        );
    }

    free(tris);
    free(metas);
    free(nodes);
    free(tri_idx);
    free(seen);
    free(hit_id);
    free(hit_t);
    free(bounce_id);
    free(bounce_t);
    free(shade);
    return acc;
}

int main(int argc, char **argv) {
    int64_t tri_count = argc > 1 ? strtoll(argv[1], 0, 10) : 0;
    int64_t img_size = argc > 2 ? strtoll(argv[2], 0, 10) : 0;
    int64_t rounds = argc > 3 ? strtoll(argv[3], 0, 10) : 0;
    printf("%" PRIu64 "\n", rb_bench(tri_count, img_size, rounds));
    return 0;
}
