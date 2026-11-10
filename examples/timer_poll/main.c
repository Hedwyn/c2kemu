// SPDX-License-Identifier: MIT
//
// Millisecond time base from CPU Timer2, polled: the main loop watches the
// timer overflow flag (TIF), counts milliseconds and toggles LED4 every
// 500 ms, i.e. a 1 s blink period. No interrupts.
//
// @date: 04.11.2026
// @author: Baptiste Pestourie
//

#include "board.h"

// Timer2 clocked by SYSCLK / 1: 200,000 ticks per millisecond.
#define TICKS_PER_MS   (BOARD_SYSCLK_HZ / 1000UL)
#define HALF_PERIOD_MS 500UL

// Milliseconds since the timer started.
volatile uint32_t millis;

static void initTimer2(void)
{
    CPUTimer_selectClockSource(CPUTIMER2_BASE, CPUTIMER_CLOCK_SOURCE_SYS,
                               CPUTIMER_CLOCK_PRESCALER_1);
    CPUTimer_stopTimer(CPUTIMER2_BASE);
    CPUTimer_setPeriod(CPUTIMER2_BASE, TICKS_PER_MS - 1UL);
    CPUTimer_setPreScaler(CPUTIMER2_BASE, 0U);
    CPUTimer_reloadTimerCounter(CPUTIMER2_BASE);
    CPUTimer_setEmulationMode(CPUTIMER2_BASE,
                              CPUTIMER_EMULATIONMODE_STOPAFTERNEXTDECREMENT);
    CPUTimer_clearOverflowFlag(CPUTIMER2_BASE);
    CPUTimer_startTimer(CPUTIMER2_BASE);
}

void main(void)
{
    uint32_t next_toggle_ms = HALF_PERIOD_MS;

    Board_init();
    Board_initLed();
    initTimer2();

    for(;;)
    {
        if(CPUTimer_getTimerOverflowStatus(CPUTIMER2_BASE))
        {
            CPUTimer_clearOverflowFlag(CPUTIMER2_BASE);
            millis++;
            if(millis == next_toggle_ms)
            {
                next_toggle_ms += HALF_PERIOD_MS;
                GPIO_togglePin(DEVICE_GPIO_PIN_LED1);
            }
        }
    }
}
