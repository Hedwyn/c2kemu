// SPDX-License-Identifier: MIT
//
// LAUNCHXL-F28P65X bring-up shared by the flash-linked examples.
//
// @date: 04.11.2026
// @author: Baptiste Pestourie
//

#include "board.h"

void Board_init(void)
{
    // Flash_initModule runs from RAM (.TI.ramfunc, copied by the RTS boot).
    Flash_initModule(FLASH0CTRL_BASE, FLASH0ECC_BASE, DEVICE_FLASH_WAITSTATES);
    SysCtl_setClock(BOARD_SYSCLK_CFG);
}

void Board_initLed(void)
{
    GPIO_writePin(DEVICE_GPIO_PIN_LED1, 1U);
    GPIO_setPadConfig(DEVICE_GPIO_PIN_LED1, GPIO_PIN_TYPE_STD);
    GPIO_setDirectionMode(DEVICE_GPIO_PIN_LED1, GPIO_DIR_MODE_OUT);
    GPIO_setPinConfig(DEVICE_GPIO_CFG_LED1);
}

// Required by driverlib's ASSERT() (unused in the Release library, kept for
// application code built with DEBUG).
void __error__(const char *filename, uint32_t line)
{
    ESTOP0;
}
