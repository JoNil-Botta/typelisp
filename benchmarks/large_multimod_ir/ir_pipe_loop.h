/* benchmarks/large_multimod_ir/ir_pipe_loop.h - Pipeline Bank 4: Loop Analysis, LICM & IV Rewriting. */
#ifndef LARGE_MULTIMOD_IR_PIPE_LOOP_H
#define LARGE_MULTIMOD_IR_PIPE_LOOP_H

#include "ir_access.h"
#include "ir_buf.h"
#include "ir_types.h"

#define IR_ST_NAME lp00
#define IR_ST_ID 90
#define IR_ST_LOCAL 0
#define IR_ST_SALT 673
#include "ir_tmpl_loop.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME lp01
#define IR_ST_ID 91
#define IR_ST_LOCAL 1
#define IR_ST_SALT 677
#include "ir_tmpl_loop.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME lp02
#define IR_ST_ID 92
#define IR_ST_LOCAL 2
#define IR_ST_SALT 683
#include "ir_tmpl_loop.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME lp03
#define IR_ST_ID 93
#define IR_ST_LOCAL 3
#define IR_ST_SALT 691
#include "ir_tmpl_loop.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME lp04
#define IR_ST_ID 94
#define IR_ST_LOCAL 4
#define IR_ST_SALT 701
#include "ir_tmpl_loop.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME lp05
#define IR_ST_ID 95
#define IR_ST_LOCAL 5
#define IR_ST_SALT 709
#include "ir_tmpl_loop.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME lp06
#define IR_ST_ID 96
#define IR_ST_LOCAL 6
#define IR_ST_SALT 719
#include "ir_tmpl_loop.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME lp07
#define IR_ST_ID 97
#define IR_ST_LOCAL 7
#define IR_ST_SALT 727
#include "ir_tmpl_loop.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME lp08
#define IR_ST_ID 98
#define IR_ST_LOCAL 8
#define IR_ST_SALT 733
#include "ir_tmpl_loop.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME lp09
#define IR_ST_ID 99
#define IR_ST_LOCAL 9
#define IR_ST_SALT 739
#include "ir_tmpl_loop.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME lp10
#define IR_ST_ID 100
#define IR_ST_LOCAL 10
#define IR_ST_SALT 743
#include "ir_tmpl_loop.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME lp11
#define IR_ST_ID 101
#define IR_ST_LOCAL 11
#define IR_ST_SALT 751
#include "ir_tmpl_loop.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME lp12
#define IR_ST_ID 102
#define IR_ST_LOCAL 12
#define IR_ST_SALT 757
#include "ir_tmpl_loop.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME lp13
#define IR_ST_ID 103
#define IR_ST_LOCAL 13
#define IR_ST_SALT 761
#include "ir_tmpl_loop.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME lp14
#define IR_ST_ID 104
#define IR_ST_LOCAL 14
#define IR_ST_SALT 769
#include "ir_tmpl_loop.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME lp15
#define IR_ST_ID 105
#define IR_ST_LOCAL 15
#define IR_ST_SALT 773
#include "ir_tmpl_loop.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME lp16
#define IR_ST_ID 106
#define IR_ST_LOCAL 16
#define IR_ST_SALT 787
#include "ir_tmpl_loop.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME lp17
#define IR_ST_ID 107
#define IR_ST_LOCAL 17
#define IR_ST_SALT 797
#include "ir_tmpl_loop.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME lp18
#define IR_ST_ID 108
#define IR_ST_LOCAL 18
#define IR_ST_SALT 809
#include "ir_tmpl_loop.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME lp19
#define IR_ST_ID 109
#define IR_ST_LOCAL 19
#define IR_ST_SALT 811
#include "ir_tmpl_loop.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME lp20
#define IR_ST_ID 110
#define IR_ST_LOCAL 20
#define IR_ST_SALT 821
#include "ir_tmpl_loop.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME lp21
#define IR_ST_ID 111
#define IR_ST_LOCAL 21
#define IR_ST_SALT 823
#include "ir_tmpl_loop.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME lp22
#define IR_ST_ID 112
#define IR_ST_LOCAL 22
#define IR_ST_SALT 827
#include "ir_tmpl_loop.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME lp23
#define IR_ST_ID 113
#define IR_ST_LOCAL 23
#define IR_ST_SALT 829
#include "ir_tmpl_loop.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME lp24
#define IR_ST_ID 114
#define IR_ST_LOCAL 24
#define IR_ST_SALT 839
#include "ir_tmpl_loop.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME lp25
#define IR_ST_ID 115
#define IR_ST_LOCAL 25
#define IR_ST_SALT 853
#include "ir_tmpl_loop.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME lp26
#define IR_ST_ID 116
#define IR_ST_LOCAL 26
#define IR_ST_SALT 857
#include "ir_tmpl_loop.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME lp27
#define IR_ST_ID 117
#define IR_ST_LOCAL 27
#define IR_ST_SALT 859
#include "ir_tmpl_loop.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME lp28
#define IR_ST_ID 118
#define IR_ST_LOCAL 28
#define IR_ST_SALT 863
#include "ir_tmpl_loop.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME lp29
#define IR_ST_ID 119
#define IR_ST_LOCAL 29
#define IR_ST_SALT 877
#include "ir_tmpl_loop.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

static void run_loop_bank(IrModule *m) {
    lp00_run_stage(m);
    lp01_run_stage(m);
    lp02_run_stage(m);
    lp03_run_stage(m);
    lp04_run_stage(m);
    lp05_run_stage(m);
    lp06_run_stage(m);
    lp07_run_stage(m);
    lp08_run_stage(m);
    lp09_run_stage(m);
    lp10_run_stage(m);
    lp11_run_stage(m);
    lp12_run_stage(m);
    lp13_run_stage(m);
    lp14_run_stage(m);
    lp15_run_stage(m);
    lp16_run_stage(m);
    lp17_run_stage(m);
    lp18_run_stage(m);
    lp19_run_stage(m);
    lp20_run_stage(m);
    lp21_run_stage(m);
    lp22_run_stage(m);
    lp23_run_stage(m);
    lp24_run_stage(m);
    lp25_run_stage(m);
    lp26_run_stage(m);
    lp27_run_stage(m);
    lp28_run_stage(m);
    lp29_run_stage(m);
}

#endif
