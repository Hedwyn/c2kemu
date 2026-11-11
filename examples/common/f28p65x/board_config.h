// SPDX-License-Identifier: MIT
//
// LAUNCHXL-F28P65X clock configuration, used by board.h.
//
// @date: 11.11.2026
// @author: Baptiste Pestourie
//

#ifndef BOARD_CONFIG_H
#define BOARD_CONFIG_H

// SYSCLK = 10 MHz INTOSC2 * 40 / (1 * 2 * 1) = 200 MHz.
// INTOSC2 rather than the crystal: C2000Ware's Device_init() selects the
// external crystal as PLL source and hangs on this board.
#define BOARD_SYSCLK_HZ  200000000UL
#define BOARD_SYSCLK_CFG (SYSCTL_OSCSRC_OSC2 | SYSCTL_IMULT(40) | SYSCTL_REFDIV(1) | \
                          SYSCTL_ODIV(2) | SYSCTL_SYSDIV(1) | SYSCTL_PLL_ENABLE)

#endif // BOARD_CONFIG_H
