// SPDX-License-Identifier: MIT
//
// Integer regression program: 16/32-bit arithmetic, multiplies, conditional
// moves and shifts as cl2000 compiles them at -O4, plus `forms.asm` for the
// instruction forms a short C function does not reliably produce. Results go
// to `int_results`, checked word for word against the host computation in the
// emulator tests. LED4 blinks at 0.5 Hz once the results are ready.
//
// @date: 12.11.2026
// @author: Baptiste Pestourie
//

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

    int_results.checksum = checksum();
    int_results.done = 1UL;

    // Results ready: blink at 0.5 Hz (1 s on, 1 s off).
    for(;;)
    {
        GPIO_togglePin(DEVICE_GPIO_PIN_LED1);
        SysCtl_delay(BOARD_DELAY_COUNTS_PER_MS * 1000UL);
    }
}
