// SPDX-License-Identifier: MIT
//
// LAUNCHXL-F28P65X bring-up shared by the flash-linked examples.
//
// Replaces C2000Ware's Device_init(), which selects the external crystal as
// PLL source and hangs on this board.
//
// @date: 04.11.2026
// @author: Baptiste Pestourie
//

#ifndef BOARD_H
#define BOARD_H

#include "driverlib.h"
#include "device.h"

// SYSCLK = 10 MHz INTOSC2 * 40 / (1 * 2 * 1) = 200 MHz.
#define BOARD_SYSCLK_HZ  200000000UL
#define BOARD_SYSCLK_CFG (SYSCTL_OSCSRC_OSC2 | SYSCTL_IMULT(40) | SYSCTL_REFDIV(1) | \
                          SYSCTL_ODIV(2) | SYSCTL_SYSDIV(1) | SYSCTL_PLL_ENABLE)
// LSPCLK = SYSCLK / 4 (reset default divider).
#define BOARD_LSPCLK_HZ  (BOARD_SYSCLK_HZ / 4UL)

// Flash wait states and prefetch/cache for 200 MHz, then SYSCLK = 200 MHz.
// Leaves the watchdog as configured by code_start (disabled).
void Board_init(void);

// LED4 (GPIO12, active low) as GPIO output, initially off.
void Board_initLed(void);

#endif // BOARD_H
