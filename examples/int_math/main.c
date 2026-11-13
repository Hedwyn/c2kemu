// SPDX-License-Identifier: MIT
//
// Integer regression program: 16/32-bit arithmetic, multiplies, conditional
// moves and shifts as cl2000 compiles them at -O4, 16/32/64-bit divisions
// (fast integer division instructions where the device has them), plus
// `forms.asm` for the instruction forms a short C function does not reliably
// produce. Results go
// to `int_results`, checked word for word against the host computation in the
// emulator tests. LED4 blinks at 0.5 Hz once the results are ready.
//
// @date: 12.11.2026
// @author: Baptiste Pestourie
//

#include <stdlib.h>
#include <string.h>
#include "board.h"

// Words written by `forms_run` (forms.asm).
#define FORMS_WORDS 64U

// Result slots of the C part.
enum
{
    R_SUB_INDEXED,  // SUB ACC,loc16 (32-bit minus 16-bit array element)
    R_MUL_BYTE,     // MPYB ACC,T,#8bit (16-bit times a small constant)
    R_MUL_MIXED,    // MPYXU (signed 16-bit times unsigned 16-bit)
    R_MIN_STORE,    // MOV loc16,AX,COND (conditional store)
    R_MAC,          // 16x16 multiply-accumulate loop
    R_OR_HIGH,      // OR ACC,#imm<<shift
    R_MERGE,        // high half kept, low half replaced
    R_REVERSE_SUB,  // 16-bit reverse subtraction
    R_ABS_DIFF,     // |a - b| on 16 bits
    R_SAT_ADD,      // saturating 16-bit add
    // Divisions: C `/` and `%` (truncated), then the Euclidean (E, remainder
    // >= 0) and floored (F, remainder of the denominator's sign) divisions
    // and the signed-by-unsigned ones of the fast integer division
    // intrinsics. 64-bit results take two slots, low half first.
    R_DIV_S32, R_MOD_S32, R_DIV_S32_NEG, R_MOD_S32_NEG,
    R_DIV_U32, R_MOD_U32,
    R_DIV_S16, R_MOD_S16, R_DIV_U16, R_MOD_U16,
    R_DIV_S64, R_DIV_S64_HI, R_MOD_S64, R_MOD_S64_HI,
    R_DIV_S64_NEG, R_DIV_S64_NEG_HI, R_MOD_S64_NEG, R_MOD_S64_NEG_HI,
    R_DIV_U64, R_DIV_U64_HI, R_MOD_U64, R_MOD_U64_HI,
    R_EDIV_S32, R_EMOD_S32, R_FDIV_S32, R_FMOD_S32,
    R_DIV_S64BY32, R_DIV_S64BY32_HI, R_MOD_S64BY32,
    R_EDIV_S64BY32, R_EDIV_S64BY32_HI, R_EMOD_S64BY32,
    R_FDIV_S64BY32, R_FDIV_S64BY32_HI, R_FMOD_S64BY32,
    R_EDIV_S64, R_EDIV_S64_HI, R_EMOD_S64, R_EMOD_S64_HI,
    R_FDIV_S64, R_FDIV_S64_HI, R_FMOD_S64, R_FMOD_S64_HI,
    R_DIV_S32BYU32, R_MOD_S32BYU32,
    R_DIV_S64BYU32, R_DIV_S64BYU32_HI, R_MOD_S64BYU32, R_MOD_S64BYU32_HI,
    R_DIV_S64BYU64, R_DIV_S64BYU64_HI, R_MOD_S64BYU64, R_MOD_S64BYU64_HI,
    R_COUNT
};

typedef struct
{
    uint32_t value[R_COUNT];
    uint16_t forms[FORMS_WORDS];
    uint32_t checksum;
    uint32_t done;
} Results;

volatile Results int_results;

// Inputs. Volatile so that the computations happen at run time.
volatile int16_t forms_in[8] = { -3000, 7, (int16_t)0x8001, 1234, 0x7FFF, 3, 0x00FF, 200 };
volatile int16_t in_x[6] = { 120, -45, 3001, -32768, 77, 9 };
volatile int16_t in_c[6] = { -7, 300, 12, 2, -1000, 32767 };
volatile int32_t in_l = 0x00123456L;
volatile uint16_t in_u = 0xBEEFU;
volatile uint16_t in_v = 0x1234U;
volatile uint16_t in_n = 6U;
volatile int32_t div_a = -1000003L;
volatile int32_t div_b = 37L;
volatile int32_t div_c = 1000003L;
volatile int32_t div_bn = -37L;
volatile uint32_t div_ua = 4000000000UL;
volatile uint32_t div_ub = 0x80000001UL;
volatile uint32_t div_uc = 1000UL;
volatile int16_t div_s16a = -30001;
volatile int16_t div_s16b = 7;
volatile uint16_t div_u16a = 65000U;
volatile uint16_t div_u16b = 13U;
volatile int64_t div_lla = -1000000000007LL;
volatile int64_t div_llb = 1000LL;
volatile int64_t div_llc = 123456789012345LL;
volatile int64_t div_llbn = -9876LL;
volatile uint64_t div_ulla = 0xFFFFFFFFFFFFFFF1ULL;
volatile uint64_t div_ullb = 0x100000003ULL;

extern void forms_run(const int16_t *in, uint16_t *out);

// 32-bit aligned: read as 32-bit words by the DMAC/QMACL/IMACL kernels.
#pragma DATA_ALIGN(local_in, 2)
static int16_t local_in[8];
static uint16_t local_out[FORMS_WORDS];

static int32_t subIndexed(int32_t a, const int16_t *p)
{
    return a - p[1];
}

static int32_t mulByte(int16_t x)
{
    return (int32_t)x * 100;
}

static int32_t mulMixed(int16_t x, uint16_t y)
{
    return (int32_t)x * (int32_t)y;
}

static void minStore(uint16_t a, uint16_t b, uint16_t *o)
{
    o[0] = (a < b) ? a : o[0];
}

static int32_t mac(const volatile int16_t *x, const volatile int16_t *c, uint16_t n)
{
    int32_t sum = 0;
    uint16_t i;
    for(i = 0; i < n; i++)
    {
        sum += (int32_t)x[i] * c[i];
    }
    return sum;
}

static uint16_t reverseSub(uint16_t a, uint16_t b)
{
    return b - a;
}

static uint16_t absDiff(int16_t a, int16_t b)
{
    return (a > b) ? (uint16_t)(a - b) : (uint16_t)(b - a);
}

static int16_t satAdd(int16_t a, int16_t b)
{
    int32_t s = (int32_t)a + b;
    if(s > 32767L) { return 32767; }
    if(s < -32768L) { return -32768; }
    return (int16_t)s;
}

// Quotient and remainder of the division intrinsics. Built with
// `--idiv_support=idiv0` (F28P65x), they compile to the fast integer division
// instructions; other devices compute the same in C.
typedef struct
{
    int64_t quot;
    int64_t rem;
} Division;

static Division euclidean32(int32_t n, int32_t d)
{
    Division r;
#if defined(__TMS320C28XX_IDIV__)
    ldiv_t q = __euclidean_div_i32byi32(n, d);
    r.quot = q.quot;
    r.rem = q.rem;
#else
    r.quot = n / d;
    r.rem = n % d;
    if(r.rem < 0) { r.quot += (d > 0) ? -1 : 1; r.rem += (d > 0) ? d : -d; }
#endif
    return r;
}

static Division floored32(int32_t n, int32_t d)
{
    Division r;
#if defined(__TMS320C28XX_IDIV__)
    ldiv_t q = __modulo_div_i32byi32(n, d);
    r.quot = q.quot;
    r.rem = q.rem;
#else
    r.quot = n / d;
    r.rem = n % d;
    if((r.rem != 0) && ((r.rem < 0) != (d < 0))) { r.quot -= 1; r.rem += d; }
#endif
    return r;
}

static Division traditional64by32(int64_t n, int32_t d)
{
    Division r;
#if defined(__TMS320C28XX_IDIV__)
    __llldiv_t q = __traditional_div_i64byi32(n, d);
    r.quot = q.quot;
    r.rem = q.rem;
#else
    r.quot = n / d;
    r.rem = n % d;
#endif
    return r;
}

static Division euclidean64by32(int64_t n, int32_t d)
{
    Division r;
#if defined(__TMS320C28XX_IDIV__)
    __llldiv_t q = __euclidean_div_i64byi32(n, d);
    r.quot = q.quot;
    r.rem = q.rem;
#else
    r.quot = n / d;
    r.rem = n % d;
    if(r.rem < 0) { r.quot += (d > 0) ? -1 : 1; r.rem += (d > 0) ? d : -(int64_t)d; }
#endif
    return r;
}

static Division floored64by32(int64_t n, int32_t d)
{
    Division r;
#if defined(__TMS320C28XX_IDIV__)
    __llldiv_t q = __modulo_div_i64byi32(n, d);
    r.quot = q.quot;
    r.rem = q.rem;
#else
    r.quot = n / d;
    r.rem = n % d;
    if((r.rem != 0) && ((r.rem < 0) != (d < 0))) { r.quot -= 1; r.rem += d; }
#endif
    return r;
}

static Division euclidean64(int64_t n, int64_t d)
{
    Division r;
#if defined(__TMS320C28XX_IDIV__)
    lldiv_t q = __euclidean_div_i64byi64(n, d);
    r.quot = q.quot;
    r.rem = q.rem;
#else
    r.quot = n / d;
    r.rem = n % d;
    if(r.rem < 0) { r.quot += (d > 0) ? -1 : 1; r.rem += (d > 0) ? d : -d; }
#endif
    return r;
}

static Division floored64(int64_t n, int64_t d)
{
    Division r;
#if defined(__TMS320C28XX_IDIV__)
    lldiv_t q = __modulo_div_i64byi64(n, d);
    r.quot = q.quot;
    r.rem = q.rem;
#else
    r.quot = n / d;
    r.rem = n % d;
    if((r.rem != 0) && ((r.rem < 0) != (d < 0))) { r.quot -= 1; r.rem += d; }
#endif
    return r;
}

// Signed numerator, unsigned denominator, truncated.
static Division traditional32byu32(int32_t n, uint32_t d)
{
    Division r;
#if defined(__TMS320C28XX_IDIV__)
    ldiv_t q = __traditional_div_i32byu32(n, d);
    r.quot = q.quot;
    r.rem = q.rem;
#else
    r.quot = (int64_t)n / (int64_t)d;
    r.rem = (int64_t)n % (int64_t)d;
#endif
    return r;
}

static Division traditional64byu32(int64_t n, uint32_t d)
{
    Division r;
#if defined(__TMS320C28XX_IDIV__)
    lldiv_t q = __traditional_div_i64byu32(n, d);
    r.quot = q.quot;
    r.rem = q.rem;
#else
    r.quot = n / (int64_t)d;
    r.rem = n % (int64_t)d;
#endif
    return r;
}

static Division traditional64byu64(int64_t n, uint64_t d)
{
    Division r;
#if defined(__TMS320C28XX_IDIV__)
    lldiv_t q = __traditional_div_i64byu64(n, d);
    r.quot = q.quot;
    r.rem = q.rem;
#else
    uint64_t magnitude = (n < 0) ? (uint64_t)0 - (uint64_t)n : (uint64_t)n;
    r.quot = (int64_t)(magnitude / d);
    r.rem = (int64_t)(magnitude % d);
    if(n < 0) { r.quot = -r.quot; r.rem = -r.rem; }
#endif
    return r;
}

static void store64(uint16_t slot, int64_t v)
{
    int_results.value[slot] = (uint32_t)v;
    int_results.value[slot + 1U] = (uint32_t)((uint64_t)v >> 32);
}

static void storeDivisions(void)
{
    Division q;

    int_results.value[R_DIV_S32] = (uint32_t)(div_a / div_b);
    int_results.value[R_MOD_S32] = (uint32_t)(div_a % div_b);
    int_results.value[R_DIV_S32_NEG] = (uint32_t)(div_c / div_bn);
    int_results.value[R_MOD_S32_NEG] = (uint32_t)(div_c % div_bn);
    int_results.value[R_DIV_U32] = div_ua / div_ub;
    int_results.value[R_MOD_U32] = div_ua % div_ub;
    int_results.value[R_DIV_S16] = (uint16_t)(div_s16a / div_s16b);
    int_results.value[R_MOD_S16] = (uint16_t)(div_s16a % div_s16b);
    int_results.value[R_DIV_U16] = div_u16a / div_u16b;
    int_results.value[R_MOD_U16] = div_u16a % div_u16b;
    store64(R_DIV_S64, div_lla / div_llb);
    store64(R_MOD_S64, div_lla % div_llb);
    store64(R_DIV_S64_NEG, div_llc / div_llbn);
    store64(R_MOD_S64_NEG, div_llc % div_llbn);
    store64(R_DIV_U64, (int64_t)(div_ulla / div_ullb));
    store64(R_MOD_U64, (int64_t)(div_ulla % div_ullb));

    q = euclidean32(div_a, div_b);
    int_results.value[R_EDIV_S32] = (uint32_t)q.quot;
    int_results.value[R_EMOD_S32] = (uint32_t)q.rem;
    q = floored32(div_c, div_bn);
    int_results.value[R_FDIV_S32] = (uint32_t)q.quot;
    int_results.value[R_FMOD_S32] = (uint32_t)q.rem;
    q = traditional64by32(div_lla, div_b);
    store64(R_DIV_S64BY32, q.quot);
    int_results.value[R_MOD_S64BY32] = (uint32_t)q.rem;
    q = euclidean64by32(div_lla, div_b);
    store64(R_EDIV_S64BY32, q.quot);
    int_results.value[R_EMOD_S64BY32] = (uint32_t)q.rem;
    q = floored64by32(div_llc, div_bn);
    store64(R_FDIV_S64BY32, q.quot);
    int_results.value[R_FMOD_S64BY32] = (uint32_t)q.rem;
    q = euclidean64(div_lla, div_llb);
    store64(R_EDIV_S64, q.quot);
    store64(R_EMOD_S64, q.rem);
    q = floored64(div_llc, div_llbn);
    store64(R_FDIV_S64, q.quot);
    store64(R_FMOD_S64, q.rem);
    q = traditional32byu32(div_a, div_uc);
    int_results.value[R_DIV_S32BYU32] = (uint32_t)q.quot;
    int_results.value[R_MOD_S32BYU32] = (uint32_t)q.rem;
    q = traditional64byu32(div_lla, div_uc);
    store64(R_DIV_S64BYU32, q.quot);
    store64(R_MOD_S64BYU32, q.rem);
    q = traditional64byu64(div_lla, div_ullb);
    store64(R_DIV_S64BYU64, q.quot);
    store64(R_MOD_S64BYU64, q.rem);
}

static uint32_t checksum(void)
{
    uint32_t c = 0;
    uint16_t i;
    for(i = 0; i < R_COUNT; i++)
    {
        c = ((c << 5) | (c >> 27)) ^ int_results.value[i];
    }
    for(i = 0; i < FORMS_WORDS; i++)
    {
        c = ((c << 5) | (c >> 27)) ^ int_results.forms[i];
    }
    return c;
}

void main(void)
{
    uint16_t i;
    uint16_t slot;

    int_results.done = 0xFFFFFFFFUL;

    Board_init();
    Board_initLed();

    for(i = 0; i < 8U; i++)
    {
        local_in[i] = forms_in[i];
    }
    memset(local_out, 0, sizeof(local_out));
    forms_run(local_in, local_out);
    for(i = 0; i < FORMS_WORDS; i++)
    {
        int_results.forms[i] = local_out[i];
    }

    int_results.value[R_SUB_INDEXED] = (uint32_t)subIndexed(in_l, local_in);
    int_results.value[R_MUL_BYTE] = (uint32_t)mulByte(in_x[2]);
    int_results.value[R_MUL_MIXED] = (uint32_t)mulMixed(in_x[1], in_u);
    slot = 0xAAAAU;
    minStore(in_v, in_u, &slot);
    int_results.value[R_MIN_STORE] = slot;
    int_results.value[R_MAC] = (uint32_t)mac(in_x, in_c, in_n);
    int_results.value[R_OR_HIGH] = (uint32_t)in_l | 0x00068000UL;
    int_results.value[R_MERGE] = ((uint32_t)in_l & 0xFFFF0000UL) | in_u;
    int_results.value[R_REVERSE_SUB] = reverseSub(in_u, in_v);
    int_results.value[R_ABS_DIFF] = absDiff(in_x[1], in_x[2]);
    int_results.value[R_SAT_ADD] = (uint16_t)satAdd(in_c[5], in_x[0]);
    storeDivisions();

    int_results.checksum = checksum();
    int_results.done = 1UL;

    // Results ready: blink at 0.5 Hz (1 s on, 1 s off).
    for(;;)
    {
        GPIO_togglePin(DEVICE_GPIO_PIN_LED1);
        SysCtl_delay(BOARD_DELAY_COUNTS_PER_MS * 1000UL);
    }
}
