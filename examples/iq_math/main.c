// SPDX-License-Identifier: MIT
//
// Fixed-point (IQmath, IQ24) and float sequences of a rate-limited, saturated
// reference: conversion of a small step to IQ (float and double paths),
// _IQmpy, _IQsat, _IQmpyI32, _IQdiv, IQ to float, fabsf, and accumulation of a
// per-call step over a full second of control interrupts. Results go to
// `iq_results`, checked word for word against the host computation in the
// emulator tests.
//
// @date: 26.11.2026
// @author: Baptiste Pestourie
//

#include <math.h>
#include <string.h>
#include "board.h"

#define GLOBAL_Q 24
#include "IQmathLib.h"

// Control interrupts per second of the modelled regulator.
#define RAMP_CALLS 23500U

enum
{
    R_MPY_AB, R_MPY_SMALL, R_MPY_NEG, R_MPY_BIG,
    R_RMPY, R_RSMPY,
    R_FROM_FLOAT_D, R_FROM_FLOAT_F, R_FROM_FLOAT_NEG, R_FROM_FLOAT_SMALL,
    R_TO_FLOAT, R_TO_FLOAT_SMALL,
    R_SAT_POS, R_SAT_NEG, R_SAT_IN,
    R_MPY_I32, R_DIV, R_DIV_SMALL, R_ABS,
    R_FABS_NEG, R_FABS_POS,
    R_SCALE_COUNTS, R_SCALE_VOLT,
    R_RAMP_IQ_1MS, R_RAMP_IQ_1S, R_RAMP_FLOAT_1S, R_RAMP_FLOAT_CONV_1S,
    R_LIMIT_IQ, R_LIMIT_ACTIVE,
    R_COUNT
};

typedef struct
{
    uint32_t value[R_COUNT];
    uint32_t done;
} Results;

volatile Results iq_results;

volatile _iq in_a = _IQ(3.75);
volatile _iq in_b = _IQ(-1.25);
volatile _iq in_big = _IQ(100.0);
volatile _iq in_small = 2553L;        // about 60 / 23500 in IQ24 (rounded down)
volatile float in_step = 60.0f / 23500.0f;
volatile float in_current = 10.0f;
volatile float in_negative = -2.5f;
volatile int16_t in_counts = 2048;
volatile int16_t in_lo = 123;
volatile _iq in_limit = _IQ(10.0);

static uint32_t asU32(float f)
{
    uint32_t u;
    memcpy(&u, &f, sizeof(u));
    return u;
}

void main(void)
{
    _iq ref_iq;
    float ref_float;
    float ref_conv;
    _iq step;
    _iq limit;
    uint16_t i;
    volatile Results *r = &iq_results;

    r->done = 0xFFFFFFFFUL;

    Board_init();
    Board_initLed();

    r->value[R_MPY_AB] = (uint32_t)_IQmpy(in_a, in_b);
    r->value[R_MPY_SMALL] = (uint32_t)_IQmpy(in_a, in_small);
    r->value[R_MPY_NEG] = (uint32_t)_IQmpy(in_b, in_small);
    r->value[R_MPY_BIG] = (uint32_t)_IQmpy(in_big, in_a);
    r->value[R_RMPY] = (uint32_t)_IQrmpy(in_b, in_small);
    r->value[R_RSMPY] = (uint32_t)_IQrsmpy(in_b, in_a);

    r->value[R_FROM_FLOAT_D] = (uint32_t)_IQ(in_step);
    r->value[R_FROM_FLOAT_F] = (uint32_t)(_iq)(in_step * 16777216.0f);
    r->value[R_FROM_FLOAT_NEG] = (uint32_t)_IQ(in_negative);
    r->value[R_FROM_FLOAT_SMALL] = (uint32_t)_IQ(in_step * 0.01f);
    r->value[R_TO_FLOAT] = asU32(_IQtoF(in_a));
    r->value[R_TO_FLOAT_SMALL] = asU32(_IQtoF(in_small));

    r->value[R_SAT_POS] = (uint32_t)_IQsat(in_big, in_limit, -in_limit);
    r->value[R_SAT_NEG] = (uint32_t)_IQsat(-in_big, in_limit, -in_limit);
    r->value[R_SAT_IN] = (uint32_t)_IQsat(in_a, in_limit, -in_limit);
    r->value[R_MPY_I32] = (uint32_t)_IQmpyI32(in_small, in_counts);
    r->value[R_DIV] = (uint32_t)_IQdiv(in_a, in_b);
    r->value[R_DIV_SMALL] = (uint32_t)_IQdiv(in_small, in_a);
    r->value[R_ABS] = (uint32_t)_IQabs(in_b);
    r->value[R_FABS_NEG] = asU32(fabsf(in_negative));
    r->value[R_FABS_POS] = asU32(fabsf(in_current));

    // ADC counts to IQ amperes: (counts * K) with K in IQ.
    r->value[R_SCALE_COUNTS] = (uint32_t)_IQmpyI32(_IQ(0.0012207), in_counts);
    r->value[R_SCALE_VOLT] = (uint32_t)_IQmpy(_IQmpyI32(_IQ(0.0049), in_counts), _IQ(4.8));

    // Slew-limited, saturated reference over a full second of calls.
    step = _IQ(in_step);
    limit = in_limit;
    ref_iq = 0;
    ref_float = 0.0f;
    ref_conv = 0.0f;
    for(i = 0; i < RAMP_CALLS; i++)
    {
        ref_iq = _IQsat(ref_iq + step, limit, -limit);
        ref_float += in_step;
        ref_conv = _IQtoF(_IQsat(_IQ(ref_conv + in_step), limit, -limit));
        if(i == 23U)
        {
            r->value[R_RAMP_IQ_1MS] = (uint32_t)ref_iq;
        }
    }
    r->value[R_RAMP_IQ_1S] = (uint32_t)ref_iq;
    r->value[R_RAMP_FLOAT_1S] = asU32(ref_float);
    r->value[R_RAMP_FLOAT_CONV_1S] = asU32(ref_conv);

    // Limit given in amperes, converted to IQ and compared as the regulator does.
    r->value[R_LIMIT_IQ] = (uint32_t)_IQ(in_current);
    r->value[R_LIMIT_ACTIVE] = (_IQ(in_current) < in_limit) ? 1UL : 0UL;

    r->done = 1UL;

    for(;;)
    {
        GPIO_togglePin(DEVICE_GPIO_PIN_LED1);
        SysCtl_delay(BOARD_DELAY_COUNTS_PER_MS * 1000UL);
    }
}
