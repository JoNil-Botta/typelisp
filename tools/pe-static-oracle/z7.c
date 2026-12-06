/* An ordinary C library compiled with clang-cl /Z7. `point` crosses the
   TPI/IPI merge, `z7_unused` is collected and must leave no debug lines. */
struct point {
    int x;
    int y;
};

static int z7_sum(const struct point *p) { return p->x + p->y; }

__declspec(noinline) int z7_answer(int k) {
    struct point p = {k, 2};
    return z7_sum(&p);
}

int z7_unused(int z) { return z * 3; }
