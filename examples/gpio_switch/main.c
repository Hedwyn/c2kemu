// SPDX-License-Identifier: MIT
//
// Reads a switch and an active-low interlock and mirrors them on the LED: lit
// when the switch is high and the interlock is released (high). Both inputs
// are described by the board file; nothing drives them on a bare device.
//
// @date: 18.11.2026
// @author: Baptiste Pestourie

#include "driverlib.h"
#include "device.h"

#define SWITCH_PIN    7
#define INTERLOCK_PIN 8

static void initInput(uint32_t pin)
{
    GPIO_setPadConfig(pin, GPIO_PIN_TYPE_PULLUP);
    GPIO_setDirectionMode(pin, GPIO_DIR_MODE_IN);
    GPIO_setQualificationMode(pin, GPIO_QUAL_SYNC);
}

void main(void)
{
    SysCtl_disableWatchdog();

    initInput(SWITCH_PIN);
    initInput(INTERLOCK_PIN);

    GPIO_setPadConfig(DEVICE_GPIO_PIN_LED1, GPIO_PIN_TYPE_STD);
    GPIO_setDirectionMode(DEVICE_GPIO_PIN_LED1, GPIO_DIR_MODE_OUT);
    GPIO_setPinConfig(DEVICE_GPIO_CFG_LED1);

    for(;;)
    {
        // LED1 is active low.
        bool lit = GPIO_readPin(SWITCH_PIN) && GPIO_readPin(INTERLOCK_PIN);
        GPIO_writePin(DEVICE_GPIO_PIN_LED1, lit ? 0 : 1);
    }
}

// Required by the driverlib debug build's ASSERT().
void __error__(const char *filename, uint32_t line)
{
    ESTOP0;
}
