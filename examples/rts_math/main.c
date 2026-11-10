// SPDX-License-Identifier: MIT
//
// Runs a fixed set of computations through the compiler and RTS code paths
// that production firmware relies on (FPU32 + TMU0 math, 32/64-bit integer
// helpers, memcpy/memset/memmove, struct copies, function pointers, switch
// tables, bit manipulation) and stores every result in `rts_results`.
//
// Inputs are read from volatile globals so that nothing folds at -O4. The
// results block is meant to be dumped on the LaunchPad and compared word for
// word with the emulator. LED4 blinks at 0.5 Hz once the results are ready.
//
// @date: 04.11.2026
// @author: Baptiste Pestourie
//

#include <math.h>
#include <string.h>
#include "board.h"

// Result slots. Floats are stored as their IEEE-754 bit pattern.
enum
{
    // FPU32 arithmetic and comparisons.
    R_FADD, R_FSUB, R_FMUL, R_FDIV, R_FNEG_DIV, R_FCMP, R_FABS, R_FMIN, R_FMAX,
    // RTS math library.
    R_SQRTF, R_SINF, R_COSF, R_ATAN2F, R_FMODF, R_FLOORF,
    // TMU0 intrinsics.
    R_TMU_DIV, R_TMU_SQRT, R_TMU_SIN, R_TMU_COS, R_TMU_ATAN2, R_TMU_ATAN, R_TMU_QUAD,
    // float <-> integer conversions.
    R_F2I_POS, R_F2I_NEG, R_F2U, R_I2F_POS, R_I2F_NEG, R_U2F, R_F2I16, R_LL2F,
    R_F2LL_LO, R_F2LL_HI,
    // 32-bit integers.
    R_MUL32, R_DIV32, R_MOD32, R_DIVU32, R_MODU32, R_SHR32, R_SHRU32, R_DIV16, R_MOD16,
    // 64-bit integers, low/high words.
    R_MUL64_LO, R_MUL64_HI, R_DIV64_LO, R_DIV64_HI, R_MOD64_LO, R_MOD64_HI,
    R_DIVU64_LO, R_DIVU64_HI, R_MODU64_LO, R_MODU64_HI,
    R_SHL64_LO, R_SHL64_HI, R_SHR64_LO, R_SHR64_HI, R_SHRU64_LO, R_SHRU64_HI,
    R_CMP64, R_ADD64_LO, R_ADD64_HI,
    // Memory and struct copies.
    R_MEMCPY, R_MEMSET, R_MEMMOVE, R_STRUCT,
    // Function pointers and switch tables.
    R_FNPTR, R_SWITCH,
    // Bit manipulation.
    R_CRC32, R_POPCNT, R_BITREV,
    R_COUNT
};

// Results, followed by a checksum (rotate-xor of all slots) and the number of
// completed runs (0xFFFFFFFF until main has filled the block).
typedef struct
{
    uint32_t value[R_COUNT];
    uint32_t checksum;
    uint32_t done;
} Results;

volatile Results rts_results;

// Inputs. Volatile so that the computations below happen at run time.
volatile float in_fa = 3.75f;
volatile float in_fb = -1.25f;
volatile float in_angle = 0.7f;      // radians
volatile float in_turns = 0.15f;     // per-unit angle for the TMU (1.0 = 2*pi)
volatile float in_fneg = -12345.67f;
volatile int32_t in_ia = -1234567;
volatile int32_t in_ib = 89;
volatile uint32_t in_ua = 0xDEADBEEFUL;
volatile int16_t in_sa = -3000;
volatile int16_t in_sb = 7;
volatile int64_t in_la = -0x123456789ALL;
volatile int64_t in_lb = 0x1234567LL;
volatile uint64_t in_ula = 0xFEDCBA9876543210ULL;
volatile uint16_t in_shift = 13;
volatile uint16_t in_selector = 5;

typedef struct
{
    uint16_t tag;
    uint32_t words[20];
    float gain;
} Block;

static Block block_src;
static Block block_dst;
static uint16_t buffer[64];

static uint32_t asU32(float f)
{
    uint32_t u;
    memcpy(&u, &f, sizeof(u));
    return u;
}

// Function-pointer table: each entry combines its arguments differently.
typedef int32_t (*BinaryOp)(int32_t, int32_t);

static int32_t opAdd(int32_t a, int32_t b) { return a + b; }
static int32_t opSub(int32_t a, int32_t b) { return a - b; }
static int32_t opMul(int32_t a, int32_t b) { return a * b; }
static int32_t opXor(int32_t a, int32_t b) { return a ^ b; }

static const BinaryOp binary_ops[] = { opAdd, opSub, opMul, opXor };

// Dense switch, compiled to a jump table.
static uint32_t dispatch(uint16_t selector, uint32_t x)
{
    switch(selector)
    {
        case 0: return x + 1UL;
        case 1: return x << 3;
        case 2: return x ^ 0x5A5A5A5AUL;
        case 3: return ~x;
        case 4: return x >> 5;
        case 5: return x * 7UL;
        case 6: return x - 0x1000UL;
        case 7: return x | 0x80000001UL;
        default: return 0UL;
    }
}

// Bitwise CRC-32 (IEEE, reflected).
static uint32_t crc32(const uint16_t *data, uint16_t count)
{
    uint32_t crc = 0xFFFFFFFFUL;
    uint16_t i, bit;
    for(i = 0; i < count; i++)
    {
        crc ^= data[i] & 0xFFU;
        for(bit = 0; bit < 8U; bit++)
        {
            crc = (crc >> 1) ^ (0xEDB88320UL & (0UL - (crc & 1UL)));
        }
    }
    return ~crc;
}

static uint16_t popcount32(uint32_t x)
{
    uint16_t count = 0;
    while(x != 0UL)
    {
        x &= x - 1UL;
        count++;
    }
    return count;
}

static uint32_t bitReverse32(uint32_t x)
{
    uint32_t r = 0;
    uint16_t i;
    for(i = 0; i < 32U; i++)
    {
        r = (r << 1) | (x & 1UL);
        x >>= 1;
    }
    return r;
}

static void store64(uint16_t slot, uint64_t v)
{
    rts_results.value[slot] = (uint32_t)v;
    rts_results.value[slot + 1U] = (uint32_t)(v >> 32);
}

static void runFloat(void)
{
    float a = in_fa, b = in_fb;

    rts_results.value[R_FADD] = asU32(a + b);
    rts_results.value[R_FSUB] = asU32(a - b);
    rts_results.value[R_FMUL] = asU32(a * b);
    rts_results.value[R_FDIV] = asU32(a / b);
    rts_results.value[R_FNEG_DIV] = asU32(-in_fneg / a);
    rts_results.value[R_FCMP] = (uint32_t)(a > b) | (uint32_t)(a == b) << 1 |
                                (uint32_t)(b <= in_fneg) << 2 | (uint32_t)(a != in_fa) << 3;
    rts_results.value[R_FABS] = asU32(fabsf(in_fneg));
    rts_results.value[R_FMIN] = asU32(fminf(a, b));
    rts_results.value[R_FMAX] = asU32(fmaxf(a, b));

    rts_results.value[R_SQRTF] = asU32(sqrtf(a));
    rts_results.value[R_SINF] = asU32(sinf(in_angle));
    rts_results.value[R_COSF] = asU32(cosf(in_angle));
    rts_results.value[R_ATAN2F] = asU32(atan2f(b, a));
    rts_results.value[R_FMODF] = asU32(fmodf(in_fneg, a));
    rts_results.value[R_FLOORF] = asU32(floorf(in_fneg));

    rts_results.value[R_TMU_DIV] = asU32(__divf32(a, b));
    rts_results.value[R_TMU_SQRT] = asU32(__sqrt(a));
    rts_results.value[R_TMU_SIN] = asU32(__sinpuf32(in_turns));
    rts_results.value[R_TMU_COS] = asU32(__cospuf32(in_turns));
    rts_results.value[R_TMU_ATAN2] = asU32(__atan2puf32(b, a));
    rts_results.value[R_TMU_ATAN] = asU32(__atanpuf32(__divf32(b, a)));
    {
        float ratio;
        float quadrant = __quadf32(ratio, b, a);
        rts_results.value[R_TMU_QUAD] = asU32(quadrant) ^ asU32(ratio);
    }

    rts_results.value[R_F2I_POS] = (uint32_t)(int32_t)(a * 1000.0f);
    rts_results.value[R_F2I_NEG] = (uint32_t)(int32_t)in_fneg;
    rts_results.value[R_F2U] = (uint32_t)(a * 1.0e6f);
    rts_results.value[R_I2F_POS] = asU32((float)in_ib);
    rts_results.value[R_I2F_NEG] = asU32((float)in_ia);
    rts_results.value[R_U2F] = asU32((float)in_ua);
    rts_results.value[R_F2I16] = (uint32_t)(int32_t)(int16_t)(b * 100.0f);
    rts_results.value[R_LL2F] = asU32((float)in_la);
    store64(R_F2LL_LO, (uint64_t)(int64_t)(in_fneg * 1.0e6f));
}

static void runInteger(void)
{
    int32_t ia = in_ia, ib = in_ib;
    uint32_t ua = in_ua;
    int16_t sa = in_sa, sb = in_sb;
    uint16_t shift = in_shift;

    rts_results.value[R_MUL32] = (uint32_t)(ia * ib);
    rts_results.value[R_DIV32] = (uint32_t)(ia / ib);
    rts_results.value[R_MOD32] = (uint32_t)(ia % ib);
    rts_results.value[R_DIVU32] = ua / (uint32_t)ib;
    rts_results.value[R_MODU32] = ua % (uint32_t)ib;
    rts_results.value[R_SHR32] = (uint32_t)(ia >> shift);
    rts_results.value[R_SHRU32] = ua >> shift;
    rts_results.value[R_DIV16] = (uint32_t)(int32_t)(int16_t)(sa / sb);
    rts_results.value[R_MOD16] = (uint32_t)(int32_t)(int16_t)(sa % sb);
}

static void runInteger64(void)
{
    int64_t la = in_la, lb = in_lb;
    uint64_t ula = in_ula;
    uint16_t shift = in_shift;

    store64(R_MUL64_LO, (uint64_t)(la * lb));
    store64(R_DIV64_LO, (uint64_t)(la / lb));
    store64(R_MOD64_LO, (uint64_t)(la % lb));
    store64(R_DIVU64_LO, ula / (uint64_t)lb);
    store64(R_MODU64_LO, ula % (uint64_t)lb);
    store64(R_SHL64_LO, (uint64_t)la << (shift + 20U));
    store64(R_SHR64_LO, (uint64_t)(la >> (shift + 20U)));
    store64(R_SHRU64_LO, ula >> (shift + 20U));
    rts_results.value[R_CMP64] = (uint32_t)(la < lb) | (uint32_t)(ula > (uint64_t)lb) << 1 |
                                 (uint32_t)(la == -lb) << 2 | (uint32_t)(ula <= (uint64_t)la) << 3;
    store64(R_ADD64_LO, ula + (uint64_t)la - (uint64_t)lb);
}

static void runMemory(void)
{
    uint16_t i;
    uint32_t sum = 0;

    for(i = 0; i < 64U; i++)
    {
        buffer[i] = (uint16_t)(i * in_shift);
    }
    memmove(&buffer[3], &buffer[0], 40U);         // overlapping, forward
    memmove(&buffer[0], &buffer[10], 30U);        // overlapping, backward
    for(i = 0; i < 64U; i++)
    {
        sum = sum * 31UL + buffer[i];
    }
    rts_results.value[R_MEMMOVE] = sum;

    memset(buffer, (int)in_selector, sizeof(buffer));
    sum = 0;
    for(i = 0; i < 64U; i++)
    {
        sum += buffer[i];
    }
    rts_results.value[R_MEMSET] = sum;

    block_src.tag = in_shift;
    for(i = 0; i < 20U; i++)
    {
        block_src.words[i] = in_ua ^ ((uint32_t)i << 24);
    }
    block_src.gain = in_fa;
    memcpy(&block_dst, &block_src, sizeof(Block));
    rts_results.value[R_MEMCPY] = block_dst.words[19] + block_dst.tag;

    block_src.tag++;
    block_dst = block_src;                        // struct assignment
    rts_results.value[R_STRUCT] = block_dst.words[7] ^ asU32(block_dst.gain) ^ block_dst.tag;
}

static void runDispatch(void)
{
    int32_t acc = in_ib;
    uint32_t x = in_ua;
    uint16_t i;

    for(i = 0; i < 8U; i++)
    {
        acc = binary_ops[(i + in_selector) & 3U](acc, in_ia >> i);
        x = dispatch((uint16_t)((i + in_selector) & 7U), x);
    }
    rts_results.value[R_FNPTR] = (uint32_t)acc;
    rts_results.value[R_SWITCH] = x;
}

static void runBits(void)
{
    uint16_t i;
    for(i = 0; i < 64U; i++)
    {
        buffer[i] = (uint16_t)(in_ua >> (i & 15U)) & 0xFFU;
    }
    rts_results.value[R_CRC32] = crc32(buffer, 64U);
    rts_results.value[R_POPCNT] = popcount32(in_ua);
    rts_results.value[R_BITREV] = bitReverse32(in_ua);
}

static uint32_t checksum(void)
{
    uint32_t c = 0;
    uint16_t i;
    for(i = 0; i < R_COUNT; i++)
    {
        c = ((c << 5) | (c >> 27)) ^ rts_results.value[i];
    }
    return c;
}

void main(void)
{
    rts_results.done = 0xFFFFFFFFUL;

    Board_init();
    Board_initLed();

    runFloat();
    runInteger();
    runInteger64();
    runMemory();
    runDispatch();
    runBits();
    rts_results.checksum = checksum();
    rts_results.done = 1UL;

    // Results ready: blink at 0.5 Hz (1 s on, 1 s off). SysCtl_delay burns 5
    // cycles per count at 200 MHz.
    for(;;)
    {
        GPIO_togglePin(DEVICE_GPIO_PIN_LED1);
        SysCtl_delay(40000000UL);
    }
}
