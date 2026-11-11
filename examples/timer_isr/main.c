// SPDX-License-Identifier: MIT
//
// LED blink driven by CPU timer interrupts:
//  - CPU Timer 0 (PIE channel 1.7) interrupts every 100 ms, its ISR toggles
//    LED4, i.e. a 200 ms blink period;
//  - CPU Timer 1 (INT13, no PIE group) interrupts every millisecond, its ISR
//    counts milliseconds in `millis`.
// The main loop sleeps in IDLE between interrupts, or spins when `use_idle`
// is cleared: pin timing is the same either way.
//
// @date: 12.11.2026
// @author: Baptiste Pestourie
//

#include "board.h"

#define TIMER0_PERIOD_MS 100UL
#define TICKS_PER_MS     (BOARD_SYSCLK_HZ / 1000UL)

// Milliseconds counted by the Timer 1 ISR.
volatile uint32_t millis;
// Timer 0 interrupts taken.
volatile uint32_t timer0_count;
// Main loop sleeps in IDLE when set, spins otherwise.
volatile uint16_t use_idle = 1U;

static __interrupt void timer0Isr(void)
{
    timer0_count++;
    GPIO_togglePin(DEVICE_GPIO_PIN_LED1);
    Interrupt_clearACKGroup(INTERRUPT_ACK_GROUP1);
}

static __interrupt void timer1Isr(void)
{
    // INT13 does not go through the PIE: no acknowledge.
    millis++;
}

static void initTimer(uint32_t base, uint32_t period_ticks)
{
    CPUTimer_stopTimer(base);
    CPUTimer_setPeriod(base, period_ticks - 1UL);
    CPUTimer_setPreScaler(base, 0U);
    CPUTimer_reloadTimerCounter(base);
    CPUTimer_setEmulationMode(base,
                              CPUTIMER_EMULATIONMODE_STOPAFTERNEXTDECREMENT);
    CPUTimer_clearOverflowFlag(base);
    CPUTimer_enableInterrupt(base);
}

void main(void)
{
    Board_init();
    Board_initLed();

    Interrupt_initModule();
    Interrupt_initVectorTable();
    Interrupt_register(INT_TIMER0, &timer0Isr);
    Interrupt_register(INT_TIMER1, &timer1Isr);

    initTimer(CPUTIMER0_BASE, TIMER0_PERIOD_MS * TICKS_PER_MS);
    initTimer(CPUTIMER1_BASE, TICKS_PER_MS);
    Interrupt_enable(INT_TIMER0);
    Interrupt_enable(INT_TIMER1);
    CPUTimer_startTimer(CPUTIMER0_BASE);
    CPUTimer_startTimer(CPUTIMER1_BASE);

    EINT;

    for(;;)
    {
        if(use_idle != 0U)
        {
            asm(" IDLE");
        }
    }
}
