/* benchmarks/large_multimod_ir/ir_pipe_gvn.h - Pipeline Bank 3: GVN/CSE & Worklist Simplification. */
#ifndef LARGE_MULTIMOD_IR_PIPE_GVN_H
#define LARGE_MULTIMOD_IR_PIPE_GVN_H

#include "ir_access.h"
#include "ir_buf.h"
#include "ir_types.h"

#define IR_ST_NAME gv00
#define IR_ST_ID 60
#define IR_ST_LOCAL 0
#define IR_ST_SALT 479
#include "ir_tmpl_gvn.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME gv01
#define IR_ST_ID 61
#define IR_ST_LOCAL 1
#define IR_ST_SALT 487
#include "ir_tmpl_gvn.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME gv02
#define IR_ST_ID 62
#define IR_ST_LOCAL 2
#define IR_ST_SALT 491
#include "ir_tmpl_gvn.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME gv03
#define IR_ST_ID 63
#define IR_ST_LOCAL 3
#define IR_ST_SALT 499
#include "ir_tmpl_gvn.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME gv04
#define IR_ST_ID 64
#define IR_ST_LOCAL 4
#define IR_ST_SALT 503
#include "ir_tmpl_gvn.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME gv05
#define IR_ST_ID 65
#define IR_ST_LOCAL 5
#define IR_ST_SALT 509
#include "ir_tmpl_gvn.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME gv06
#define IR_ST_ID 66
#define IR_ST_LOCAL 6
#define IR_ST_SALT 521
#include "ir_tmpl_gvn.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME gv07
#define IR_ST_ID 67
#define IR_ST_LOCAL 7
#define IR_ST_SALT 523
#include "ir_tmpl_gvn.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME gv08
#define IR_ST_ID 68
#define IR_ST_LOCAL 8
#define IR_ST_SALT 541
#include "ir_tmpl_gvn.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME gv09
#define IR_ST_ID 69
#define IR_ST_LOCAL 9
#define IR_ST_SALT 547
#include "ir_tmpl_gvn.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME gv10
#define IR_ST_ID 70
#define IR_ST_LOCAL 10
#define IR_ST_SALT 557
#include "ir_tmpl_gvn.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME gv11
#define IR_ST_ID 71
#define IR_ST_LOCAL 11
#define IR_ST_SALT 563
#include "ir_tmpl_gvn.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME gv12
#define IR_ST_ID 72
#define IR_ST_LOCAL 12
#define IR_ST_SALT 569
#include "ir_tmpl_gvn.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME gv13
#define IR_ST_ID 73
#define IR_ST_LOCAL 13
#define IR_ST_SALT 571
#include "ir_tmpl_gvn.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME gv14
#define IR_ST_ID 74
#define IR_ST_LOCAL 14
#define IR_ST_SALT 577
#include "ir_tmpl_gvn.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME gv15
#define IR_ST_ID 75
#define IR_ST_LOCAL 15
#define IR_ST_SALT 587
#include "ir_tmpl_gvn.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME gv16
#define IR_ST_ID 76
#define IR_ST_LOCAL 16
#define IR_ST_SALT 593
#include "ir_tmpl_gvn.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME gv17
#define IR_ST_ID 77
#define IR_ST_LOCAL 17
#define IR_ST_SALT 599
#include "ir_tmpl_gvn.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME gv18
#define IR_ST_ID 78
#define IR_ST_LOCAL 18
#define IR_ST_SALT 601
#include "ir_tmpl_gvn.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME gv19
#define IR_ST_ID 79
#define IR_ST_LOCAL 19
#define IR_ST_SALT 607
#include "ir_tmpl_gvn.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME gv20
#define IR_ST_ID 80
#define IR_ST_LOCAL 20
#define IR_ST_SALT 613
#include "ir_tmpl_gvn.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME gv21
#define IR_ST_ID 81
#define IR_ST_LOCAL 21
#define IR_ST_SALT 617
#include "ir_tmpl_gvn.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME gv22
#define IR_ST_ID 82
#define IR_ST_LOCAL 22
#define IR_ST_SALT 619
#include "ir_tmpl_gvn.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME gv23
#define IR_ST_ID 83
#define IR_ST_LOCAL 23
#define IR_ST_SALT 631
#include "ir_tmpl_gvn.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME gv24
#define IR_ST_ID 84
#define IR_ST_LOCAL 24
#define IR_ST_SALT 641
#include "ir_tmpl_gvn.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME gv25
#define IR_ST_ID 85
#define IR_ST_LOCAL 25
#define IR_ST_SALT 643
#include "ir_tmpl_gvn.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME gv26
#define IR_ST_ID 86
#define IR_ST_LOCAL 26
#define IR_ST_SALT 647
#include "ir_tmpl_gvn.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME gv27
#define IR_ST_ID 87
#define IR_ST_LOCAL 27
#define IR_ST_SALT 653
#include "ir_tmpl_gvn.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME gv28
#define IR_ST_ID 88
#define IR_ST_LOCAL 28
#define IR_ST_SALT 659
#include "ir_tmpl_gvn.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME gv29
#define IR_ST_ID 89
#define IR_ST_LOCAL 29
#define IR_ST_SALT 661
#include "ir_tmpl_gvn.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

static void run_gvn_bank(IrModule *m) {
    gv00_run_stage(m);
    gv01_run_stage(m);
    gv02_run_stage(m);
    gv03_run_stage(m);
    gv04_run_stage(m);
    gv05_run_stage(m);
    gv06_run_stage(m);
    gv07_run_stage(m);
    gv08_run_stage(m);
    gv09_run_stage(m);
    gv10_run_stage(m);
    gv11_run_stage(m);
    gv12_run_stage(m);
    gv13_run_stage(m);
    gv14_run_stage(m);
    gv15_run_stage(m);
    gv16_run_stage(m);
    gv17_run_stage(m);
    gv18_run_stage(m);
    gv19_run_stage(m);
    gv20_run_stage(m);
    gv21_run_stage(m);
    gv22_run_stage(m);
    gv23_run_stage(m);
    gv24_run_stage(m);
    gv25_run_stage(m);
    gv26_run_stage(m);
    gv27_run_stage(m);
    gv28_run_stage(m);
    gv29_run_stage(m);
}

#endif
