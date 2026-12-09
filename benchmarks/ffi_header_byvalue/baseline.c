/* Calls every export of ffi_header_byvalue.tl through its generated header:
 * bool parameters and results, and (:repr c) structs passed and returned by
 * value. Returns 42 when every check holds, else the number of the first
 * failing check. */
#include "ffi_header_byvalue.h"

#ifdef _WIN32
/* clang's float-use marker for the CRT-free Windows link. */
int _fltused = 0;
#endif

int64_t ffi_header_byvalue_drive(void);

int64_t ffi_header_byvalue_drive(void) {
    Vec3 v = {1, -2, 3};
    IntFloat f = {41, 1.25f};
    Rgb c = {10, 20, 30};
    Rgb bright = {200, 200, 10};
    Rgb dim = {1, 2, 3};
    Big big = {1, 2, 3};
    Big big_arg = {2, 3, 4};
    Mixed m = {-7, 2.0};
    Segment s = {{1.0f, 2.0f}, {3.0f, 4.0f}};
    Tagged t = {{1, 2, 3}, {5, 0.25f}, 7};
    Vec3 spill_v = {2, 3, 4};
    Mixed spill_m = {5, 0.25};
    Big spill_b = {6, 7, 8};
    IntFloat spill_f = {9, 0.125f};
    Pair spill_p = {0.5f, 0.25f};
    Vec3 v_out;
    IntFloat f_out;
    Rgb c_out;
    Big big_out;
    Mixed m_out;
    Segment s_out;
    Tagged t_out;

    if (!fb_bool_xor(true, false)) return 1;
    if (fb_bool_xor(true, true)) return 2;
    if (fb_bool_xor(false, false)) return 3;
    if (fb_bool_count(true, false, true, false, true, false, true, true) != 213) return 4;
    if (fb_bool_count(false, true, false, true, false, true, false, false) != 42) return 5;

    v_out = fb_vec3_scale(v, 3);
    if (v_out.x != 3 || v_out.y != -6 || v_out.z != 9) return 6;
    f_out = fb_int_float_step(f);
    if (f_out.i != 42 || f_out.f != 2.5f) return 7;
    c_out = fb_rgb_invert(c, true);
    if (c_out.r != 245 || c_out.g != 20 || c_out.b != 225) return 8;
    c_out = fb_rgb_invert(c, false);
    if (c_out.r != 245 || c_out.g != 235 || c_out.b != 225) return 9;
    if (!fb_rgb_bright(bright)) return 10;
    if (fb_rgb_bright(dim)) return 11;
    big_out = fb_big_shift(big, 100);
    if (big_out.a != 102 || big_out.b != 103 || big_out.c != 101) return 12;
    if (fb_big_sum(1, big_arg, 5) != 54321) return 13;
    m_out = fb_mixed_swap(m);
    if (m_out.n != 2 || m_out.d != -7.0) return 14;
    s_out = fb_segment_flip(s);
    if (s_out.from.x != 3.0f || s_out.from.y != 4.0f || s_out.to.x != 1.0f ||
        s_out.to.y != 2.0f)
        return 15;
    t_out = fb_tagged_bump(t, true);
    if (t_out.tag.r != 2 || t_out.tag.g != 2 || t_out.tag.b != 3 || t_out.value.i != 15 ||
        t_out.value.f != 0.75f || t_out.count != 8)
        return 16;
    t_out = fb_tagged_bump(t, false);
    if (t_out.count != 7) return 17;
    if (fb_spill(1, spill_v, 0.5, spill_m, spill_b, s, spill_f, dim, true, spill_p) != 1062.625)
        return 18;
    if (fb_spill(1, spill_v, 0.5, spill_m, spill_b, s, spill_f, dim, false, spill_p) != 62.625)
        return 19;
    return 42;
}
