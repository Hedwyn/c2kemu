// SPDX-License-Identifier: MIT
//
// Watchdog in interrupt mode: instead of resetting the device, each watchdog
// timeout interrupts through the PIE (WAKE, channel 1.8). The ISR services the
// watchdog, counts the interrupts and toggles LED4. The main loop sleeps in
// IDLE.
//
// @date: 12.11.2026
// @author: Baptiste Pestourie
//

#include "board.h"

// WDCLK = INTOSC1 (10 MHz) / 4096 / 1 = 2441 Hz: the 8-bit counter overflows
// after 256 / 2441 Hz = 105 ms.
#define WD_PREDIVIDER SYSCTL_WD_PREDIV_4096
#define WD_PRESCALER  SYSCTL_WD_PRESCALE_1

// Watchdog interrupts taken.
volatile uint32_t wd_interrupt_count;

static __interrupt void watchdogIsr(void)
{
    SysCtl_serviceWatchdog();
    wd_interrupt_count++;
    GPIO_togglePin(DEVICE_GPIO_PIN_LED1);
    Interrupt_clearACKGroup(INTERRUPT_ACK_GROUP1);
}

void main(void)
{
    Board_init();
    Board_initLed();

    Interrupt_initModule();
    Interrupt_initVectorTable();
    Interrupt_register(INT_WAKE, &watchdogIsr);
    Interrupt_enable(INT_WAKE);

    SysCtl_setWatchdogPredivider(WD_PREDIVIDER);
    SysCtl_setWatchdogPrescaler(WD_PRESCALER);
    SysCtl_setWatchdogMode(SYSCTL_WD_MODE_INTERRUPT);
    SysCtl_serviceWatchdog();
    SysCtl_enableWatchdog();

    EINT;

    for(;;)
    {
        asm(" IDLE");
    }
}
