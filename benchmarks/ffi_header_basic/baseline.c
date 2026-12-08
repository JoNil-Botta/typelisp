/* Calls every export of ffi_header_basic.tl through its generated header. */
#include "ffi_header_basic.h"

#ifdef _WIN32
/* clang's float-use marker for the CRT-free Windows link. */
int _fltused = 0;
#endif

int64_t ffi_header_basic_drive(void);

int64_t ffi_header_basic_drive(void) {
    Vec3 a = {1, 2, 3};
    Vec3 b = {4, 5, 6};
    sample_rec rec;
    int64_t counter_storage[1] = {40};
    Counter *counter = (Counter *)(void *)counter_storage;
    int failures = 0;

    if (fh_add(40, 2) != 42) failures |= 1;
    if (fh_widen(-1, 65535, 4000000000u, -5) != 4000065529ll) failures |= 2;
    if (fh_mix(1.5f, 2.25, 3) != 6.75) failures |= 4;
    if (fh_vec_dot(&a, &b) != 32) failures |= 8;
    fh_rec_fill(&rec, 7);
    if (rec.pos.x != 7 || rec.pos.y != 8 || rec.pos.z != 9 || rec.scale != 2.5 ||
        rec.tags[0] != 1 || rec.tags[3] != 7 || !rec.is_live || rec.next != &rec)
        failures |= 16;
    if (!fh_is_positive(5) || fh_is_positive(-5)) failures |= 32;
    if (fh_counter_bump(counter) != 41 || fh_counter_bump(counter) != 42) failures |= 64;
    if (fh_answer() != 42) failures |= 128;
    if (fh_spill(1, 0.5, -3, 0.25f, 200, -7, 1.125, -300, 1000000, 4000000000u) !=
        40008998559.875)
        failures |= 256;
    return failures == 0 ? 42 : 100 + failures;
}
