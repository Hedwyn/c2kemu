// SPDX-License-Identifier: MIT
//
// FPU32 / FPU64 / TMU regression program: 16-bit conversions,
// multiply-accumulate, clamps, per-unit angle conversions and double-precision
// arithmetic and conversions as cl2000 compiles them at -O4 (FPU64 instructions
// on the F28P65x, RTS calls on FPU32 devices), plus `forms.asm` for the
// instruction forms and flag behaviours a short C function does not reliably
// produce. Results go to `float_results`, checked bit for bit
// against the host computation in the emulator tests. LED4 blinks at 0.5 Hz
// once the results are ready.
//
// @date: 12.11.2026
// @author: Baptiste Pestourie
//

#include <string.h>
#include "board.h"

// 32-bit words written by `forms_run` (forms.asm).
#define FORMS_WORDS 121U

// Result slots of the C part.
enum
{
    R_I16_SCALE,    // I16TOF32 RaH,mem16: int16 array element times a gain
    R_U16_SCALE,    // UI16TOF32 RaH,mem16: ADC-style unsigned sample to volts
    R_I16_REG,      // I16TOF32 RaH,RbH: int16 computed in a register
    R_TO_U16,       // F32TOUI16: float to uint16
    R_TO_U16_SAT,   // F32TOUI16: above 65535, saturated
    R_TO_I16,       // F32TOI16: float to int16
    R_MAC,          // float dot product (MPYF32 || ADDF32)
    R_MAC_SUB,      // float multiply / subtract (MPYF32 || SUBF32)
    R_CLAMP_HI,     // MINF32 RaH,#16FHi
    R_CLAMP_LO,     // MAXF32 RaH,#16FHi
    R_TO_RAD,       // MPY2PIF32: per unit to radians
    R_TO_PU,        // DIV2PIF32: radians to per unit
    R_SIN_RAD,      // __sinpuf32 of DIV2PIF32
    R_ARGMAX,       // index of the maximum (MAXF32 || MOV32)
    R_COUNT
};

// Double-precision result slots, two 32-bit words each (low word first).
enum
{
    D_ADD,          // ADDF64
    D_SUB,          // SUBF64
    D_MUL,          // MPYF64
    D_DIV,          // __c28xabi_divd: PREDIVF64, SUBC3F64, POSTDIVF64
    D_DIV2,         // second quotient, rounded up
    D_DOT,          // double dot product
    D_POLY,         // Horner polynomial with constant coefficients
    D_MAX,          // larger of two (MAXF64)
    D_ABS,          // absolute value
    D_NEG,          // negation
    D_FROM_I32,     // I32TOF64
    D_FROM_U32,     // UI32TOF64
    D_FROM_I64,     // I64TOF64
    D_FROM_U64,     // UI64TOF64
    D_FROM_F32,     // F32TOF64
    D_TO_I64,       // F64TOI64
    D_TO_U64,       // F64TOUI64
    D_COUNT
};

// 32-bit results of double operations.
enum
{
    DW_TO_I32,      // F64TOI32
    DW_TO_U32,      // F64TOUI32
    DW_TO_F32,      // F64TOF32
    DW_LESS,        // CMPF64
    DW_COUNT
};

typedef struct
{
    uint32_t value[R_COUNT];
    uint32_t forms[FORMS_WORDS];
    uint32_t dvalue[2U * D_COUNT];
    uint32_t dword[DW_COUNT];
    uint32_t checksum;
    uint32_t done;
} Results;

volatile Results float_results;

// Inputs. Volatile so that the computations happen at run time.
volatile int16_t in_i16[4] = { -1234, 517, 32767, -32768 };
volatile uint16_t in_u16[4] = { 0U, 2048U, 4095U, 65535U };
volatile float in_f[8] = { 1.5f, -2.25f, 3.125f, 0.1f, -7.75f, 1000.5f, 70000.0f, -0.4f };
volatile float in_c[8] = { 0.5f, 0.25f, -1.75f, 3.0f, 0.001f, -0.03125f, 2.5f, 1.0e-3f };
volatile float in_turns = 0.3f;
volatile float in_rad = 2.0f;
volatile uint16_t in_n = 8U;
volatile double in_d[8] = { 1.5, -2.25, 0.1, 3.0, 1.0e10, -7.75, 123456.789, 0.3 };
volatile double in_dc[8] = { 0.5, 0.25, -1.75, 3.0, 0.001, -0.03125, 2.5, 1.0e-3 };
volatile int32_t in_i32 = -123456789L;
volatile uint32_t in_u32 = 4000000000UL;
volatile int64_t in_i64 = -1234567890123456789LL;
volatile uint64_t in_u64 = 18000000000000000000ULL;

extern void forms_run(uint32_t *out);

static uint32_t local_out[FORMS_WORDS];

static uint32_t bits(float f)
{
    union { float f; uint32_t u; } v;
    v.f = f;
    return v.u;
}

static void putDouble(uint16_t slot, double d)
{
    union { double d; uint64_t u; } v;
    v.d = d;
    float_results.dvalue[2U * slot] = (uint32_t)v.u;
    float_results.dvalue[2U * slot + 1U] = (uint32_t)(v.u >> 32);
}

static void putU64(uint16_t slot, uint64_t u)
{
    float_results.dvalue[2U * slot] = (uint32_t)u;
    float_results.dvalue[2U * slot + 1U] = (uint32_t)(u >> 32);
}

static double dotD(const volatile double *x, const volatile double *c, uint16_t n)
{
    double sum = 0.0;
    uint16_t i;
    for(i = 0; i < n; i++)
    {
        sum += x[i] * c[i];
    }
    return sum;
}

static double polyD(double x)
{
    return ((0.5 * x + 1.25) * x - 2.0) * x + 0.75;
}

static double maxD(double a, double b)
{
    return (a > b) ? a : b;
}

static double absD(double a)
{
    return (a < 0.0) ? -a : a;
}

static float i16Scale(const volatile int16_t *p, float gain)
{
    return (float)p[1] * gain;
}

static float u16Scale(const volatile uint16_t *p)
{
    return (float)p[2] * (3.3f / 4096.0f);
}

static float i16Reg(int16_t a, int16_t b)
{
    return (float)(int16_t)(a + b);
}

static float dot(const volatile float *x, const volatile float *c, uint16_t n)
{
    float sum = 0.0f;
    uint16_t i;
    for(i = 0; i < n; i++)
    {
        sum += x[i] * c[i];
    }
    return sum;
}

static float mulSub(const volatile float *x, const volatile float *c, uint16_t n)
{
    float prod = 1.0f;
    float diff = 0.0f;
    uint16_t i;
    for(i = 0; i < n; i++)
    {
        prod *= c[i] + 1.0f;
        diff = x[i] - diff;
    }
    return prod + diff;
}

static float clampHi(float x)
{
    return __fmin(x, 2.5f);
}

static float clampLo(float x)
{
    return __fmax(x, -1.5f);
}

static uint16_t argMax(const volatile float *x, uint16_t n)
{
    float best = x[0];
    uint16_t best_i = 0;
    uint16_t i;
    for(i = 1; i < n; i++)
    {
        if(x[i] > best)
        {
            best = x[i];
            best_i = i;
        }
    }
    return best_i;
}

static uint32_t checksum(void)
{
    uint32_t c = 0;
    uint16_t i;
    for(i = 0; i < R_COUNT; i++)
    {
        c = ((c << 5) | (c >> 27)) ^ float_results.value[i];
    }
    for(i = 0; i < FORMS_WORDS; i++)
    {
        c = ((c << 5) | (c >> 27)) ^ float_results.forms[i];
    }
    for(i = 0; i < 2U * D_COUNT; i++)
    {
        c = ((c << 5) | (c >> 27)) ^ float_results.dvalue[i];
    }
    for(i = 0; i < DW_COUNT; i++)
    {
        c = ((c << 5) | (c >> 27)) ^ float_results.dword[i];
    }
    return c;
}

void main(void)
{
    uint16_t i;

    float_results.done = 0xFFFFFFFFUL;

    Board_init();
    Board_initLed();

    memset(local_out, 0, sizeof(local_out));
    forms_run(local_out);
    for(i = 0; i < FORMS_WORDS; i++)
    {
        float_results.forms[i] = local_out[i];
    }

    float_results.value[R_I16_SCALE] = bits(i16Scale(in_i16, in_f[1]));
    float_results.value[R_U16_SCALE] = bits(u16Scale(in_u16));
    float_results.value[R_I16_REG] = bits(i16Reg(in_i16[0], in_i16[2]));
    float_results.value[R_TO_U16] = (uint16_t)in_f[5];
    float_results.value[R_TO_U16_SAT] = (uint16_t)__fmin(in_f[6], 65535.0f);
    float_results.value[R_TO_I16] = (uint16_t)(int16_t)in_f[4];
    float_results.value[R_MAC] = bits(dot(in_f, in_c, in_n));
    float_results.value[R_MAC_SUB] = bits(mulSub(in_f, in_c, in_n));
    float_results.value[R_CLAMP_HI] = bits(clampHi(in_f[2]));
    float_results.value[R_CLAMP_LO] = bits(clampLo(in_f[1]));
    float_results.value[R_TO_RAD] = bits(__mpy2pif32(in_turns));
    float_results.value[R_TO_PU] = bits(__div2pif32(in_rad));
    float_results.value[R_SIN_RAD] = bits(__sinpuf32(__div2pif32(in_rad)));
    float_results.value[R_ARGMAX] = argMax(in_f, in_n);

    putDouble(D_ADD, in_d[0] + in_d[2]);
    putDouble(D_SUB, in_d[2] - in_d[7]);
    putDouble(D_MUL, in_d[6] * in_d[2]);
    putDouble(D_DIV, in_d[6] / in_d[3]);
    putDouble(D_DIV2, in_d[0] / in_d[2]);
    putDouble(D_DOT, dotD(in_d, in_dc, in_n));
    putDouble(D_POLY, polyD(in_d[2]));
    putDouble(D_MAX, maxD(in_d[1], in_d[5]));
    putDouble(D_ABS, absD(in_d[5]));
    putDouble(D_NEG, -in_d[6]);
    putDouble(D_FROM_I32, (double)in_i32);
    putDouble(D_FROM_U32, (double)in_u32);
    putDouble(D_FROM_I64, (double)in_i64);
    putDouble(D_FROM_U64, (double)in_u64);
    putDouble(D_FROM_F32, (double)in_f[3]);
    putU64(D_TO_I64, (uint64_t)(int64_t)(in_d[4] * -3.0));
    putU64(D_TO_U64, (uint64_t)(in_d[4] * 1.0e8));
    float_results.dword[DW_TO_I32] = (uint32_t)(int32_t)in_d[5];
    float_results.dword[DW_TO_U32] = (uint32_t)in_d[6];
    float_results.dword[DW_TO_F32] = bits((float)in_d[6]);
    float_results.dword[DW_LESS] = (in_d[2] < in_d[7]) ? 1UL : 2UL;

    float_results.checksum = checksum();
    float_results.done = 1UL;

    // Results ready: blink at 0.5 Hz (1 s on, 1 s off).
    for(;;)
    {
        GPIO_togglePin(DEVICE_GPIO_PIN_LED1);
        SysCtl_delay(BOARD_DELAY_COUNTS_PER_MS * 1000UL);
    }
}
