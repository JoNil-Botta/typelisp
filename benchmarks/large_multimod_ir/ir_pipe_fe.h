/* benchmarks/large_multimod_ir/ir_pipe_fe.h - Pipeline Bank 1: Frontend Canonicalization & Legalization. */
#ifndef LARGE_MULTIMOD_IR_PIPE_FE_H
#define LARGE_MULTIMOD_IR_PIPE_FE_H

#include "ir_access.h"
#include "ir_buf.h"
#include "ir_types.h"

#define IR_ST_NAME fe00
#define IR_ST_ID 0
#define IR_ST_LOCAL 0
#define IR_ST_SALT 131
#include "ir_tmpl_fe.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME fe01
#define IR_ST_ID 1
#define IR_ST_LOCAL 1
#define IR_ST_SALT 137
#include "ir_tmpl_fe.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME fe02
#define IR_ST_ID 2
#define IR_ST_LOCAL 2
#define IR_ST_SALT 139
#include "ir_tmpl_fe.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME fe03
#define IR_ST_ID 3
#define IR_ST_LOCAL 3
#define IR_ST_SALT 149
#include "ir_tmpl_fe.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME fe04
#define IR_ST_ID 4
#define IR_ST_LOCAL 4
#define IR_ST_SALT 151
#include "ir_tmpl_fe.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME fe05
#define IR_ST_ID 5
#define IR_ST_LOCAL 5
#define IR_ST_SALT 157
#include "ir_tmpl_fe.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME fe06
#define IR_ST_ID 6
#define IR_ST_LOCAL 6
#define IR_ST_SALT 163
#include "ir_tmpl_fe.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME fe07
#define IR_ST_ID 7
#define IR_ST_LOCAL 7
#define IR_ST_SALT 167
#include "ir_tmpl_fe.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME fe08
#define IR_ST_ID 8
#define IR_ST_LOCAL 8
#define IR_ST_SALT 173
#include "ir_tmpl_fe.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME fe09
#define IR_ST_ID 9
#define IR_ST_LOCAL 9
#define IR_ST_SALT 179
#include "ir_tmpl_fe.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME fe10
#define IR_ST_ID 10
#define IR_ST_LOCAL 10
#define IR_ST_SALT 181
#include "ir_tmpl_fe.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME fe11
#define IR_ST_ID 11
#define IR_ST_LOCAL 11
#define IR_ST_SALT 191
#include "ir_tmpl_fe.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME fe12
#define IR_ST_ID 12
#define IR_ST_LOCAL 12
#define IR_ST_SALT 193
#include "ir_tmpl_fe.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME fe13
#define IR_ST_ID 13
#define IR_ST_LOCAL 13
#define IR_ST_SALT 197
#include "ir_tmpl_fe.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME fe14
#define IR_ST_ID 14
#define IR_ST_LOCAL 14
#define IR_ST_SALT 199
#include "ir_tmpl_fe.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME fe15
#define IR_ST_ID 15
#define IR_ST_LOCAL 15
#define IR_ST_SALT 211
#include "ir_tmpl_fe.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME fe16
#define IR_ST_ID 16
#define IR_ST_LOCAL 16
#define IR_ST_SALT 223
#include "ir_tmpl_fe.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME fe17
#define IR_ST_ID 17
#define IR_ST_LOCAL 17
#define IR_ST_SALT 227
#include "ir_tmpl_fe.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME fe18
#define IR_ST_ID 18
#define IR_ST_LOCAL 18
#define IR_ST_SALT 229
#include "ir_tmpl_fe.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME fe19
#define IR_ST_ID 19
#define IR_ST_LOCAL 19
#define IR_ST_SALT 233
#include "ir_tmpl_fe.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME fe20
#define IR_ST_ID 20
#define IR_ST_LOCAL 20
#define IR_ST_SALT 239
#include "ir_tmpl_fe.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME fe21
#define IR_ST_ID 21
#define IR_ST_LOCAL 21
#define IR_ST_SALT 241
#include "ir_tmpl_fe.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME fe22
#define IR_ST_ID 22
#define IR_ST_LOCAL 22
#define IR_ST_SALT 251
#include "ir_tmpl_fe.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME fe23
#define IR_ST_ID 23
#define IR_ST_LOCAL 23
#define IR_ST_SALT 257
#include "ir_tmpl_fe.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME fe24
#define IR_ST_ID 24
#define IR_ST_LOCAL 24
#define IR_ST_SALT 263
#include "ir_tmpl_fe.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME fe25
#define IR_ST_ID 25
#define IR_ST_LOCAL 25
#define IR_ST_SALT 269
#include "ir_tmpl_fe.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME fe26
#define IR_ST_ID 26
#define IR_ST_LOCAL 26
#define IR_ST_SALT 271
#include "ir_tmpl_fe.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME fe27
#define IR_ST_ID 27
#define IR_ST_LOCAL 27
#define IR_ST_SALT 277
#include "ir_tmpl_fe.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME fe28
#define IR_ST_ID 28
#define IR_ST_LOCAL 28
#define IR_ST_SALT 281
#include "ir_tmpl_fe.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

#define IR_ST_NAME fe29
#define IR_ST_ID 29
#define IR_ST_LOCAL 29
#define IR_ST_SALT 283
#include "ir_tmpl_fe.h"
#undef IR_ST_NAME
#undef IR_ST_ID
#undef IR_ST_LOCAL
#undef IR_ST_SALT

static void run_fe_bank(IrModule *m) {
    fe00_run_stage(m);
    fe01_run_stage(m);
    fe02_run_stage(m);
    fe03_run_stage(m);
    fe04_run_stage(m);
    fe05_run_stage(m);
    fe06_run_stage(m);
    fe07_run_stage(m);
    fe08_run_stage(m);
    fe09_run_stage(m);
    fe10_run_stage(m);
    fe11_run_stage(m);
    fe12_run_stage(m);
    fe13_run_stage(m);
    fe14_run_stage(m);
    fe15_run_stage(m);
    fe16_run_stage(m);
    fe17_run_stage(m);
    fe18_run_stage(m);
    fe19_run_stage(m);
    fe20_run_stage(m);
    fe21_run_stage(m);
    fe22_run_stage(m);
    fe23_run_stage(m);
    fe24_run_stage(m);
    fe25_run_stage(m);
    fe26_run_stage(m);
    fe27_run_stage(m);
    fe28_run_stage(m);
    fe29_run_stage(m);
}

#endif
