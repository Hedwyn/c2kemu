// SPDX-License-Identifier: MIT
//
// LaunchPad bring-up shared by the flash-linked examples.
//
// Replaces C2000Ware's Device_init() with a minimal clock and flash setup.
// The clock configuration of each device is in <device>/board_config.h.
//
// @date: 04.11.2026
// @author: Baptiste Pestourie
//

#ifndef BOARD_H
#define BOARD_H

#include "driverlib.h"
#include "device.h"

// BOARD_SYSCLK_HZ: SYSCLK frequency set by Board_init().
// BOARD_SYSCLK_CFG: SysCtl_setClock() configuration for it.
#include "board_config.h"
// LSPCLK = SYSCLK / 4 (reset default divider).
#define BOARD_LSPCLK_HZ  (BOARD_SYSCLK_HZ / 4UL)
// SysCtl_delay() counts per millisecond: it burns 5 cycles per count.
#define BOARD_DELAY_COUNTS_PER_MS (BOARD_SYSCLK_HZ / 5000UL)

// Flash wait states and prefetch/cache for BOARD_SYSCLK_HZ, then SYSCLK.
// Leaves the watchdog as configured by code_start (disabled).
void Board_init(void);

// Board LED (DEVICE_GPIO_PIN_LED1, active low) as GPIO output, initially off.
void Board_initLed(void);

#endif // BOARD_H
