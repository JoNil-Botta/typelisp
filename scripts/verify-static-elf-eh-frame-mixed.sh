#!/bin/sh
# Called by the static ELF gate with its built compiler, explicit static ELF
# linker and private run directory. Links TypeLisp and C objects after
# section GC and proves .eh_frame/.eh_frame_hdr three ways: the GNU and LLVM
# frame readers accept them, the FDE set and search table match GNU ld's for
# the same inputs, and a C walker unwinds TypeLisp and C frames at run time
# through PT_GNU_EH_FRAME alone. The C sources are written here at run time.
set -eu
TL=$1
LINK=$2
D=$3/eh-frame-mixed
mkdir "$D"
export LC_ALL=C DEBUGINFOD_URLS=
compilers=
for cc in gcc clang; do
    if command -v "$cc" >/dev/null 2>&1; then compilers="${compilers:+$compilers }$cc"; fi
done
if [ -z "$compilers" ]; then
    echo 'eh_frame mixed link: SKIP, neither gcc nor clang is installed.'
    exit 0
fi

cat > "$D/main.tl" <<'TL'
(extern (c-enter [depth : i64]) : i64 (:symbol "c_enter"))
(extern (c-walk) : i64 (:symbol "c_walk"))

;; Only C calls this, so it is always a frame of its own.
(define (reenter [depth : i64])
  (:export-symbol "tl_reenter") : i64
  (+ (c-walk) depth))

(define (outer [depth : i64])
  (:export-symbol "tl_outer") : i64
  (+ (c-enter depth) 1))

(define (main) : i64
  (- (outer 0) 3))
TL

cat > "$D/calls.c" <<'C'
long tl_reenter(long depth);
long c_dead(long depth);

__attribute__((noinline)) static long c_inner(long depth) {
    long r = tl_reenter(depth);
    __asm__ volatile("" : "+r"(r));
    return r + 1;
}

long c_enter(long depth) {
    long r = c_inner(depth);
    __asm__ volatile("" : "+r"(r));
    return r + 1;
}

/* Unreachable after GC: its FDE must not survive. */
long c_dead(long depth) { return c_enter(depth) * 5; }
C

# A freestanding unwinder for the admitted profile: it finds .eh_frame_hdr
# only through PT_GNU_EH_FRAME, checks every search row against the FDE it
# names, and walks each frame with its CFA program from c_walk to _tl_start.
# Status 0 means every expected frame was found in order.
cat > "$D/walk.c" <<'C'
typedef unsigned char u8;
typedef unsigned int u32;
typedef int i32;
typedef unsigned long u64;
typedef long i64;

/* Both linkers place a static non-PIE image here. */
#define IMAGE_BASE 0x400000UL
#define NREG 17
#define STACK 8

long tl_reenter(long depth);
long tl_outer(long depth);
long c_enter(long depth);
extern char _tl_start[];
extern char tl_main[] __asm__("main");

static const u8 *table;
static u32 rows;

static u32 rd32(const u8 *p) { return p[0] | p[1] << 8 | p[2] << 16 | (u32)p[3] << 24; }
static u64 rd64(const u8 *p) { return rd32(p) | (u64)rd32(p + 4) << 32; }
static u64 uleb(const u8 **p) {
    u64 v = 0; int s = 0; u8 b;
    do { b = *(*p)++; v |= (u64)(b & 0x7f) << s; s += 7; } while (b & 0x80);
    return v;
}
static i64 sleb(const u8 **p) {
    i64 v = 0; int s = 0; u8 b;
    do { b = *(*p)++; v |= (i64)(b & 0x7f) << s; s += 7; } while (b & 0x80);
    if (s < 64 && (b & 0x40)) v |= -((i64)1 << s);
    return v;
}

/* A FDE's pc_begin (pcrel|sdata4) and range (udata4) follow its CIE pointer. */
static u64 fde_begin(const u8 *fde) { return (u64)(fde + 8) + (i32)rd32(fde + 8); }

static int find_header(void) {
    const u8 *elf = (const u8 *)IMAGE_BASE;
    if (rd32(elf) != 0x464c457f) return 10;
    const u8 *ph = elf + rd64(elf + 32);
    u32 n = elf[56] | elf[57] << 8;
    const u8 *hdr = 0;
    for (u32 i = 0; i < n; i++)
        if (rd32(ph + 56 * i) == 0x6474e550) hdr = (const u8 *)rd64(ph + 56 * i + 16);
    if (!hdr) return 11;
    if (hdr[0] != 1 || hdr[1] != 0x1b || hdr[2] != 0x03 || hdr[3] != 0x3b) return 12;
    const u8 *frame = hdr + 4 + (i32)rd32(hdr + 4);
    rows = rd32(hdr + 8);
    table = hdr + 12;
    if (rows == 0) return 13;
    u64 prior = 0;
    for (u32 i = 0; i < rows; i++) {
        u64 pc = (u64)(hdr + (i32)rd32(table + 8 * i));
        const u8 *fde = hdr + (i32)rd32(table + 8 * i + 4);
        if (i > 0 && pc <= prior) return 14;
        if (fde < frame || rd32(fde + 4) == 0 || fde_begin(fde) != pc) return 15;
        prior = pc;
    }
    return 0;
}

static const u8 *lookup(u64 pc) {
    const u8 *hdr = table - 12;
    u32 lo = 0, hi = rows;
    while (lo < hi) {
        u32 mid = lo + (hi - lo) / 2;
        if ((u64)(hdr + (i32)rd32(table + 8 * mid)) <= pc) lo = mid + 1; else hi = mid;
    }
    if (lo == 0) return 0;
    const u8 *fde = hdr + (i32)rd32(table + 8 * (lo - 1) + 4);
    u64 begin = fde_begin(fde);
    if (pc >= begin + rd32(fde + 12)) return 0;
    return fde;
}

struct state { i64 cfa_reg, cfa_off; i64 rule[NREG]; };

static void copy_state(struct state *to, const struct state *from) {
    to->cfa_reg = from->cfa_reg;
    to->cfa_off = from->cfa_off;
    for (int i = 0; i < NREG; i++) to->rule[i] = from->rule[i];
}

/* A register rule: same value, undefined, or saved at CFA + offset. */
#define SAME 0
#define UNDEF 1
#define SAVED(off) (2 + 4 * (off))

static int run(const u8 *p, const u8 *end, u64 loc, u64 pc, i64 caf, i64 daf,
               struct state *s, const struct state *init, struct state *stack, int *depth) {
    while (p < end) {
        u8 op = *p++;
        u64 reg;
        switch (op >> 6) {
        case 1: loc += (op & 0x3f) * caf; if (loc > pc) return 0; continue;
        case 2: reg = op & 0x3f; if (reg >= NREG) return 20;
            s->rule[reg] = SAVED((i64)uleb(&p) * daf); continue;
        case 3: reg = op & 0x3f; if (reg >= NREG || !init) return 21;
            s->rule[reg] = init->rule[reg]; continue;
        }
        switch (op) {
        case 0x00: break;
        case 0x02: loc += *p++ * caf; if (loc > pc) return 0; break;
        case 0x03: loc += (p[0] | p[1] << 8) * caf; p += 2; if (loc > pc) return 0; break;
        case 0x04: loc += rd32(p) * caf; p += 4; if (loc > pc) return 0; break;
        case 0x05: reg = uleb(&p); if (reg >= NREG) return 22;
            s->rule[reg] = SAVED((i64)uleb(&p) * daf); break;
        case 0x06: reg = uleb(&p); if (reg >= NREG || !init) return 23;
            s->rule[reg] = init->rule[reg]; break;
        case 0x07: reg = uleb(&p); if (reg >= NREG) return 24; s->rule[reg] = UNDEF; break;
        case 0x08: reg = uleb(&p); if (reg >= NREG) return 25; s->rule[reg] = SAME; break;
        case 0x0a: if (*depth >= STACK) return 26; copy_state(&stack[(*depth)++], s); break;
        case 0x0b: if (*depth <= 0) return 27; copy_state(s, &stack[--*depth]); break;
        case 0x0c: s->cfa_reg = uleb(&p); s->cfa_off = uleb(&p); break;
        case 0x0d: s->cfa_reg = uleb(&p); break;
        case 0x0e: s->cfa_off = uleb(&p); break;
        case 0x11: reg = uleb(&p); if (reg >= NREG) return 28;
            s->rule[reg] = SAVED(sleb(&p) * daf); break;
        case 0x12: s->cfa_reg = uleb(&p); s->cfa_off = sleb(&p) * daf; break;
        case 0x13: s->cfa_off = sleb(&p) * daf; break;
        case 0x2e: uleb(&p); break;
        default: return 29;
        }
    }
    return 0;
}

/* Apply the row of `fde` at `pc` to regs (indexed by DWARF number). */
static int step(const u8 *fde, u64 pc, u64 *regs) {
    const u8 *cie = fde + 4 - rd32(fde + 4);
    const u8 *cie_end = cie + 4 + rd32(cie);
    const u8 *p = cie + 8;
    if (rd32(cie + 4) != 0 || *p++ != 1) return 30;
    if (p[0] != 'z' || p[1] != 'R' || p[2] != 0) return 31;
    p += 3;
    i64 caf = (i64)uleb(&p), daf = sleb(&p);
    u64 ra = *p++;
    uleb(&p);
    if (*p++ != 0x1b || ra != 16) return 32;
    struct state init, s, stack[STACK];
    int depth = 0, err;
    init.cfa_reg = 7; init.cfa_off = 0;
    for (int i = 0; i < NREG; i++) init.rule[i] = SAME;
    u64 begin = fde_begin(fde);
    if ((err = run(p, cie_end, begin, pc, caf, daf, &init, 0, stack, &depth))) return err;
    copy_state(&s, &init);
    const u8 *q = fde + 16;
    u64 aug = uleb(&q);
    q += aug;
    if ((err = run(q, fde + 4 + rd32(fde), begin, pc, caf, daf, &s, &init, stack, &depth))) return err;
    if (s.cfa_reg != 7 && s.cfa_reg != 6) return 33;
    u64 cfa = regs[s.cfa_reg] + s.cfa_off;
    u64 next[NREG];
    for (int i = 0; i < NREG; i++) {
        i64 r = s.rule[i];
        if (r == SAME) next[i] = regs[i];
        else if (r == UNDEF) next[i] = 0;
        else next[i] = *(u64 *)(cfa + (r - 2) / 4);
    }
    if (s.rule[16] == SAME || s.rule[16] == UNDEF) return 34;
    for (int i = 0; i < NREG; i++) regs[i] = next[i];
    regs[7] = cfa;
    return 0;
}

long c_walk(void);

/* The innermost frames in order; frame 2 is the static c_inner, which is
   checked only by its neighbours. TypeLisp may inline `outer` into `main`.
   Kept out of arrays so that no constant pool section is emitted. */
static int expected(int frame, u64 begin) {
    switch (frame) {
    case 0: return begin == (u64)c_walk;
    case 1: return begin == (u64)tl_reenter;
    case 3: return begin == (u64)c_enter;
    case 4: return begin == (u64)tl_outer || begin == (u64)tl_main;
    }
    return 1;
}

__attribute__((noinline)) long c_walk(void) {
    u64 regs[NREG];
    for (int i = 0; i < NREG; i++) regs[i] = 0;
    int err = find_header();
    if (err) return err;
    __asm__ volatile("lea 0(%%rip), %0\n\tmov %%rsp, %1\n\tmov %%rbp, %2"
                     : "=r"(regs[16]), "=r"(regs[7]), "=r"(regs[6]));
    u64 pc = regs[16];
    for (int frame = 0; frame < 64; frame++) {
        const u8 *fde = lookup(pc);
        if (!fde) {
            /* The walk ends with main's return address inside _tl_start. */
            if (frame < 5 || pc < (u64)_tl_start || pc >= (u64)_tl_start + 512) return 40 + frame;
            return 0;
        }
        u64 begin = fde_begin(fde);
        if (!expected(frame, begin)) return 100 + frame;
        if ((err = step(fde, pc, regs))) return err;
        /* A return address names the call; look up the byte before it. */
        pc = regs[16] - 1;
        regs[16] = pc;
    }
    return 99;
}
C

GNU_LD=$(command -v ld.bfd || command -v ld || true)
# Hex address of section $2 in $1; "[ n]" and "[nn]" split differently.
section_addr() {
    readelf -WS "$1" | awk -v name="$2" '{
        sub(/^ *\[ *[0-9]+\] +/, "")
        if ($1 == name && $2 == "PROGBITS") print $3
    }'
}
text_base() { section_addr "$1" .text; }
# FDE pc ranges, relative to .text, sorted.
fde_set() {
    base=$((0x$(text_base "$1")))
    readelf --debug-dump=frames "$1" | awk -v base="$base" '
        function hex(s,    i,n) {
            for (i=1; i<=length(s); i++) n=16*n+index("0123456789abcdef",substr(s,i,1))-1
            return n
        }
        $4 == "FDE" { split(substr($6,4),pc,/[.][.]/); print hex(pc[1])-base, hex(pc[2])-base }
    ' | sort -n
}
# .eh_frame_hdr rows as (initial location relative to .text, range of the
# FDE the row names). Record padding may differ between linkers.
header_rows() {
    objcopy -O binary --only-section=.eh_frame_hdr "$1" "$1.hdr"
    objcopy -O binary --only-section=.eh_frame "$1" "$1.frame"
    hdr=$((0x$(section_addr "$1" .eh_frame_hdr)))
    frame=$((0x$(section_addr "$1" .eh_frame)))
    base=$((0x$(text_base "$1")))
    od -An -tx4 -v "$1.hdr" | tr -s ' ' '\n' | sed '/^$/d' | awk -v hdr="$hdr" -v base="$base" -v frame="$frame" '
        function s32(h,    n,i) {
            for (i=1; i<=length(h); i++) n=16*n+index("0123456789abcdef",substr(h,i,1))-1
            return n >= 2147483648 ? n - 4294967296 : n
        }
        NR == 1 { if ($1 != "3b031b01") { print "bad header", $1; exit 1 } }
        NR == 3 { count = s32($1) }
        NR > 3 && NR % 2 == 0 { pc = hdr + s32($1) - base }
        NR > 3 && NR % 2 == 1 { print pc, hdr + s32($1) - frame; n++ }
        END { if (n != count) { print "row count mismatch"; exit 1 } }
    ' > "$1.rows"
    while read -r pc off; do
        printf '%s %s\n' "$pc" "$(od -An -tu4 -j $((off + 12)) -N4 "$1.frame" | tr -d ' ')"
    done < "$1.rows"
}

for cc in $compilers; do
    for level in 0 2; do
        stem="$D/$cc-$level"
        "$TL" compile "$D/main.tl" --debug --opt-level "$level" --no-prebuilt-stdlib --stdlib-root stdlib -o "$stem.s"
        "$TL" assemble "$stem.s" -o "$stem.tl.o"
        # Plain `cc -c` output: GCC adds .note.gnu.property by default.
        for part in calls walk; do
            "$cc" -c -O"$level" -fno-pie -ffreestanding -fno-builtin -fno-stack-protector -mgeneral-regs-only \
                -fasynchronous-unwind-tables -ffunction-sections "$D/$part.c" -o "$stem.$part.o"
        done
        set -- "$stem.tl.o" "$stem.calls.o" "$stem.walk.o"
        "$LINK" "$@" -o "$stem"
        "$LINK" "$@" -o "$stem.repeat"
        cmp "$stem" "$stem.repeat"
        status=0
        "$stem" || status=$?
        if [ "$status" != 0 ]; then
            echo "eh_frame mixed link: $cc -O$level walker status $status" >&2
            exit 1
        fi
        readelf --debug-dump=frames "$stem" > "$stem.frames" 2> "$stem.frames.err"
        test ! -s "$stem.frames.err"
        llvm-dwarfdump --eh-frame "$stem" > "$stem.dwarfdump" 2>&1
        if grep -Eiq 'error|warning' "$stem.dwarfdump"; then exit 1; fi
        readelf -Wl "$stem" | grep -Eq '^ +GNU_EH_FRAME .* R +0x4$'
        readelf -WS "$stem" | grep -Eq '\.eh_frame_hdr +PROGBITS .* A +0 +0 +4$'
        if readelf -Ws "$stem" | grep -Eq ' c_dead$'; then exit 1; fi
        if [ -n "$GNU_LD" ]; then
            "$GNU_LD" -static -e _tl_start --gc-sections -z start-stop-gc --eh-frame-hdr "$@" -o "$stem.gnu"
            "$stem.gnu"
            fde_set "$stem.gnu" > "$stem.gnu.fdes"
            fde_set "$stem" > "$stem.fdes"
            cmp "$stem.gnu.fdes" "$stem.fdes"
            header_rows "$stem.gnu" > "$stem.gnu.hdr-rows"
            header_rows "$stem" > "$stem.hdr-rows"
            cmp "$stem.gnu.hdr-rows" "$stem.hdr-rows"
        fi
        if command -v gdb >/dev/null 2>&1; then
            gdb -nx -q -batch -ex 'break c_walk' -ex run -ex bt "$stem" > "$stem.gdb" 2>&1
            for frame in c_walk reenter c_inner c_enter main; do grep -Eq "^#[0-9]+ .*$frame" "$stem.gdb"; done
        fi
    done
done
echo "eh_frame mixed link: ok ($compilers)"
