/*
 * Flash linker command file for the F28004x examples (EABI and COFF ABI).
 *
 * Derived from C2000Ware's 28004x_generic_flash_lnk.cmd. Differences:
 *  - Only flash bank 0 is used, so images also fit the single-bank F280041.
 *    Its last 16 words stay free (errata advisory "Memory: Prefetching Beyond
 *    Valid Memory").
 *  - .TI.ramfunc is copied to RAM by the RTS boot (_c_int00) through the BINIT
 *    table, instead of a memcpy in application code.
 *  - .TI.noinit (variables declared __attribute__((noinit))) gets its own RAM
 *    block, left untouched by the RTS init, so it survives a warm reset.
 *  - With --define=FLASH_API, the flash API library code also runs from RAM.
 *  - COFF ABI builds place the COFF section names (.econst, .ebss, .esysmem,
 *    .pinit) and link the COFF flash API library.
 *
 * Portions derived from C2000Ware (c) Texas Instruments Incorporated, BSD-3-Clause.
 *
 * @date: 11.11.2026
 * @author: Baptiste Pestourie
 * SPDX-License-Identifier: BSD-3-Clause
 */

MEMORY
{
   BEGIN            : origin = 0x080000, length = 0x000002

   BOOT_RSVD        : origin = 0x000002, length = 0x0000F3     /* Boot ROM stack */
   RAMM0            : origin = 0x0000F6, length = 0x00030A
   RAMM1            : origin = 0x000400, length = 0x0003F8

   RAMLS0           : origin = 0x008000, length = 0x000800
   RAMLS1           : origin = 0x008800, length = 0x000800
   RAMLS2           : origin = 0x009000, length = 0x000800
   RAMLS3           : origin = 0x009800, length = 0x000800
   RAMLS4           : origin = 0x00A000, length = 0x000800
   RAMLS5           : origin = 0x00A800, length = 0x000800
   RAMLS6           : origin = 0x00B000, length = 0x000800
   RAMLS7           : origin = 0x00B800, length = 0x000800

   RAMGS0           : origin = 0x00C000, length = 0x002000
   RAMGS1           : origin = 0x00E000, length = 0x002000

   FLASH_BANK0      : origin = 0x080002, length = 0x00FFEE

   RESET            : origin = 0x3FFFC0, length = 0x000002
}

SECTIONS
{
   codestart        : > BEGIN
   .text            : >> FLASH_BANK0, ALIGN(8)
   .cinit           : > FLASH_BANK0, ALIGN(8)
   .binit           : > FLASH_BANK0, ALIGN(8)
   .switch          : > FLASH_BANK0, ALIGN(8)
   .init_array      : > FLASH_BANK0, ALIGN(8)
#if defined(__TI_EABI__)
   .const           : > FLASH_BANK0, ALIGN(8)
#else
   .econst          : > FLASH_BANK0, ALIGN(8)
   .pinit           : > FLASH_BANK0, ALIGN(8)
#endif
   .reset           : > RESET, TYPE = DSECT

   .stack           : > RAMM1
#if defined(__TI_EABI__)
   .bss             : > RAMLS5
   .bss:output      : > RAMLS3
   .data            : > RAMLS5
   .sysmem          : > RAMLS4
#else
   .ebss            : > RAMLS5
   .esysmem         : > RAMLS4
#endif
   .TI.noinit       : > RAMLS6

   GROUP
   {
       .TI.ramfunc
#if defined(FLASH_API) && defined(__TI_EABI__)
       { -l F021_API_F28004x_FPU32_EABI.lib }
#elif defined(FLASH_API)
       { -l F021_API_F28004x_FPU32.lib }
#endif
   } LOAD = FLASH_BANK0, RUN = RAMGS0,
     table(BINIT), ALIGN(8)
}
