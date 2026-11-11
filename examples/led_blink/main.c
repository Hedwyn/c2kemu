// SPDX-License-Identifier: MIT
#include "driverlib.h"
#include "device.h"

// SysCtl_delay burns 5 cycles per count: HALF_PERIOD_COUNTS = 500 ms.
#if defined(_LAUNCHXL_F280049C)
// SYSCLK = 20 MHz crystal * 10 / 2 = 100 MHz.
#define SYSCLK_CFG (SYSCTL_OSCSRC_XTAL | SYSCTL_IMULT(10) | SYSCTL_FMULT_NONE | \
                    SYSCTL_SYSDIV(2) | SYSCTL_PLL_ENABLE)
#define HALF_PERIOD_COUNTS 10000000UL
#else
// SYSCLK = 10 MHz INTOSC2 * 40 / (1 * 2 * 1) = 200 MHz.
#define SYSCLK_CFG (SYSCTL_OSCSRC_OSC2 | SYSCTL_IMULT(40) | SYSCTL_REFDIV(1) | \
                    SYSCTL_ODIV(2) | SYSCTL_SYSDIV(1) | SYSCTL_PLL_ENABLE)
#define HALF_PERIOD_COUNTS 20000000UL
#endif

void main(void)
{
    SysCtl_disableWatchdog();
    SysCtl_setClock(SYSCLK_CFG);

    GPIO_setPadConfig(DEVICE_GPIO_PIN_LED1, GPIO_PIN_TYPE_STD);
    GPIO_setDirectionMode(DEVICE_GPIO_PIN_LED1, GPIO_DIR_MODE_OUT);
    GPIO_setPinConfig(DEVICE_GPIO_CFG_LED1);

    for(;;)
    {
        GPIO_togglePin(DEVICE_GPIO_PIN_LED1);
        SysCtl_delay(HALF_PERIOD_COUNTS);
    }
}

// Required by the driverlib debug build's ASSERT().
void __error__(const char *filename, uint32_t line)
{
    ESTOP0;
}
