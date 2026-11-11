// SPDX-License-Identifier: MIT
//
// LAUNCHXL-F280049C clock configuration, used by board.h.
//
// @date: 11.11.2026
// @author: Baptiste Pestourie
//

#ifndef BOARD_CONFIG_H
#define BOARD_CONFIG_H

// SYSCLK = 20 MHz crystal * 10 / (1 * 2) = 100 MHz (C2000Ware's
// DEVICE_SETCLOCK_CFG for this LaunchPad).
#define BOARD_SYSCLK_HZ  100000000UL
#define BOARD_SYSCLK_CFG (SYSCTL_OSCSRC_XTAL | SYSCTL_IMULT(10) | SYSCTL_FMULT_NONE | \
                          SYSCTL_SYSDIV(2) | SYSCTL_PLL_ENABLE)

#endif // BOARD_CONFIG_H
