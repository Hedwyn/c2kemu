// SPDX-License-Identifier: MIT
//
// FPU32 / TMU regression program: 16-bit conversions, multiply-accumulate,
// clamps and per-unit angle conversions as cl2000 compiles them at -O4, plus
// `forms.asm` for the instruction forms and flag behaviours a short C function
// does not reliably produce. Results go to `float_results`, checked bit for bit
// against the host computation in the emulator tests. LED4 blinks at 0.5 Hz
// once the results are ready.
//
// @date: 12.11.2026
// @author: Baptiste Pestourie
//

#include <string.h>
#include "board.h"

// 32-bit words written by `forms_run` (forms.asm).
#define FORMS_WORDS 57U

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

typedef struct
{
    uint32_t value[R_COUNT];
    uint32_t forms[FORMS_WORDS];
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

extern void forms_run(uint32_t *out);

static uint32_t local_out[FORMS_WORDS];

static uint32_t bits(float f)
{
    union { float f; uint32_t u; } v;
    v.f = f;
    return v.u;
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

    float_results.checksum = checksum();
    float_results.done = 1UL;

    // Results ready: blink at 0.5 Hz (1 s on, 1 s off).
    for(;;)
    {
        GPIO_togglePin(DEVICE_GPIO_PIN_LED1);
        SysCtl_delay(BOARD_DELAY_COUNTS_PER_MS * 1000UL);
    }
}
