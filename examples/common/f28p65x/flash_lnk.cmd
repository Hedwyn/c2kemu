/*
 * Flash linker command file for the F28P65x CPU1 examples (EABI).
 *
 * Derived from C2000Ware's 28p65x_generic_flash_lnk_cpu1.cmd. Differences:
 *  - .TI.ramfunc is copied to RAM by the RTS boot (_c_int00) through the BINIT
 *    table, instead of a memcpy in application code.
 *  - .TI.noinit (variables declared __attribute__((noinit))) gets its own RAM
 *    block, left untouched by the RTS init, so it survives a warm reset.
 *  - With --define=FLASH_API, the flash API library code also runs from RAM.
 *  - --define=APP_ORIGIN=<address> links the image for an application slot at
 *    that bank 0 address instead of 0x80000, as behind a bootloader.
 *
 * Portions derived from C2000Ware (c) Texas Instruments Incorporated, BSD-3-Clause.
 *
 * @date: 04.11.2026
 * @author: Baptiste Pestourie
 * SPDX-License-Identifier: BSD-3-Clause
 */

#ifndef APP_ORIGIN
#define APP_ORIGIN 0x080000
#endif

MEMORY
{
   BEGIN            : origin = APP_ORIGIN, length = 0x000002

   BOOT_RSVD        : origin = 0x000002, length = 0x0001AF     /* Boot ROM stack */
   RAMM0            : origin = 0x0001B1, length = 0x00024F
   RAMM1            : origin = 0x000400, length = 0x000400

   RAMD0            : origin = 0x00C000, length = 0x002000
   RAMD1            : origin = 0x00E000, length = 0x002000

   RAMLS0           : origin = 0x008000, length = 0x000800
   RAMLS1           : origin = 0x008800, length = 0x000800
   RAMLS2           : origin = 0x009000, length = 0x000800
   RAMLS3           : origin = 0x009800, length = 0x000800
   RAMLS4           : origin = 0x00A000, length = 0x000800
   RAMLS5           : origin = 0x00A800, length = 0x000800
   RAMLS6           : origin = 0x00B000, length = 0x000800
   RAMLS7           : origin = 0x00B800, length = 0x000800

   RAMGS0           : origin = 0x010000, length = 0x002000

   FLASH_BANK0      : origin = APP_ORIGIN + 2, length = 0x0A0000 - (APP_ORIGIN + 2)
   FLASH_BANK1      : origin = 0x0A0000, length = 0x020000
   /* Bank 2 is left free for flash_program, which erases and programs it. */

   RESET            : origin = 0x3FFFC0, length = 0x000002
}

SECTIONS
{
   codestart        : > BEGIN
   .text            : >> FLASH_BANK0 | FLASH_BANK1, ALIGN(8)
   .cinit           : > FLASH_BANK0, ALIGN(8)
   .binit           : > FLASH_BANK0, ALIGN(8)
   .switch          : > FLASH_BANK0, ALIGN(8)
   .init_array      : > FLASH_BANK0, ALIGN(8)
   .const           : > FLASH_BANK0, ALIGN(8)
   .reset           : > RESET, TYPE = DSECT

   .stack           : > RAMM1
   .bss             : > RAMLS5
   .bss:output      : > RAMLS3
   .data            : > RAMLS5
   .sysmem          : > RAMLS4
   .TI.noinit       : > RAMLS6

   GROUP
   {
       .TI.ramfunc
#if defined(FLASH_API)
       { -l FAPI_F28P65x_EABI_v3.00.02.lib }
#endif
   } LOAD = FLASH_BANK0, RUN = RAMD0,
     table(BINIT), ALIGN(8)
}
