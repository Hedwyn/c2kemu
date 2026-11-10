// SPDX-License-Identifier: MIT
//
// led_blink linked to flash: boots from 0x80000, the RTS boot copies the RAM
// functions (SysCtl_delay, Flash_initModule) through the BINIT table, then
// LED4 toggles every 500 ms.
//
// @date: 04.11.2026
// @author: Baptiste Pestourie
//

#include "board.h"

// SysCtl_delay burns 5 cycles per count: 20,000,000 counts = 500 ms at 200 MHz.
#define HALF_PERIOD_COUNTS 20000000UL

void main(void)
{
    Board_init();
    Board_initLed();

    for(;;)
    {
        GPIO_togglePin(DEVICE_GPIO_PIN_LED1);
        SysCtl_delay(HALF_PERIOD_COUNTS);
    }
}
