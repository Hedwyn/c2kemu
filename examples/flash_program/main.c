// SPDX-License-Identifier: MIT
//
// Flash API reference sequence: erase sector 0 of flash bank 2 (0xC0000),
// blank check it, program one 512-bit block with auto-generated ECC, then
// verify it with Fapi_doVerify and by reading it back.
//
// Every Fapi return code and FSM status is kept in `flash_result` for
// inspection from the debugger. LED4 on steady = pass, fast blink = fail.
//
// @date: 04.11.2026
// @author: Baptiste Pestourie
//

#include "board.h"
#include "FlashTech_F28P65x_C28x.h"

// Flash module controller registers, as in C2000Ware's flash_programming_f28p65x.h.
#define FLASH_WRAPPER_PROGRAM_BASE  0x57000UL   // FLASH0CMD_BASE - 0x1000
#define FlashTech_CPU0_BASE_ADDRESS ((Fapi_FmcRegistersType *)FLASH_WRAPPER_PROGRAM_BASE)

// Sector 0 of bank 2, outside the image (see the shared linker command file).
#define TARGET_SECTOR       0xC0000UL
#define SECTOR_WORDS        0x400UL     // 2 KB sector, in 16-bit words
// 512-bit program unit: 32 16-bit words, 16 32-bit words.
#define BLOCK_WORDS         32U
#define BLOCK_WORDS32       16U

// FSM status after a successful erase or program command.
#define FSM_STATUS_DONE     3U

// Write/erase protection, 1 = protected. CMDWEPROTA: one bit per sector for
// sectors 0..31; CMDWEPROTB: one bit per group of 8 sectors from sector 32.
// Only sector 0 of the active bank is left unprotected. The masks are cleared
// by the FSM after each command, so they are set before every command.
#define WEPROTA_SECTOR0     0xFFFFFFFEUL
#define WEPROTB_ALL         0xFFFFFFFFUL

// SysCtl_delay counts (5 cycles each) for a 100 ms half period at 200 MHz.
#define FAIL_HALF_PERIOD_COUNTS 4000000UL

typedef enum
{
    STEP_INIT = 1,
    STEP_ERASE,
    STEP_BLANK_CHECK,
    STEP_PROGRAM,
    STEP_VERIFY,
    STEP_READBACK,
    STEP_DONE
} Step;

// Results, read by the debugger (and by the emulator tests).
volatile struct
{
    uint16_t step;              // Last step reached (Step); STEP_DONE on pass.
    uint16_t failed;            // 1 if `step` failed.
    Fapi_StatusType init;       // Fapi_initializeAPI
    Fapi_StatusType bank;       // Fapi_setActiveFlashBank
    Fapi_StatusType erase;      // Fapi_issueAsyncCommandWithAddress(Fapi_EraseSector)
    uint32_t erase_fsm;         // Fapi_getFsmStatus after erase
    Fapi_StatusType blank;      // Fapi_doBlankCheck
    uint32_t blank_fail_addr;   // First non-blank address, if any
    Fapi_StatusType program;    // Fapi_issueAutoEcc512ProgrammingCommand
    uint32_t program_fsm;       // Fapi_getFsmStatus after program
    Fapi_StatusType verify;     // Fapi_doVerify
    uint32_t verify_fail_addr;  // First mismatching address, if any
    uint16_t readback_errors;   // Words differing on a CPU read of the block
} flash_result;

// 512-bit aligned source block, as required by the 512-bit program command.
#pragma DATA_ALIGN(block, 32)
static uint16_t block[BLOCK_WORDS];

static void fail(void)
{
    flash_result.failed = 1U;
    for(;;)
    {
        GPIO_togglePin(DEVICE_GPIO_PIN_LED1);
        SysCtl_delay(FAIL_HALF_PERIOD_COUNTS);
    }
}

static void check(Fapi_StatusType status)
{
    if(status != Fapi_Status_Success)
    {
        fail();
    }
}

// Waits for the FSM, then clears a leftover status from a previous command.
static void clearFsmStatus(void)
{
    while(Fapi_checkFsmForReady() != Fapi_Status_FsmReady) {}
    if(Fapi_getFsmStatus() != 0U)
    {
        check(Fapi_issueAsyncCommand(Fapi_ClearStatus));
        while(Fapi_getFsmStatus() != 0U) {}
    }
}

static void enableTargetSector(void)
{
    Fapi_setupBankSectorEnable(FLASH_WRAPPER_PROGRAM_BASE + FLASH_O_CMDWEPROTA, WEPROTA_SECTOR0);
    Fapi_setupBankSectorEnable(FLASH_WRAPPER_PROGRAM_BASE + FLASH_O_CMDWEPROTB, WEPROTB_ALL);
}

static void programFlash(void)
{
    Fapi_FlashStatusWordType status_word;
    uint16_t i;

    flash_result.step = STEP_INIT;
    flash_result.init = Fapi_initializeAPI(FlashTech_CPU0_BASE_ADDRESS,
                                           BOARD_SYSCLK_HZ / 1000000UL);
    check(flash_result.init);
    // Single flash module controller: bank 0 is the active bank for all banks.
    flash_result.bank = Fapi_setActiveFlashBank(Fapi_FlashBank0);
    check(flash_result.bank);

    flash_result.step = STEP_ERASE;
    clearFsmStatus();
    enableTargetSector();
    flash_result.erase = Fapi_issueAsyncCommandWithAddress(Fapi_EraseSector,
                                                           (uint32_t *)TARGET_SECTOR);
    while(Fapi_checkFsmForReady() != Fapi_Status_FsmReady) {}
    flash_result.erase_fsm = Fapi_getFsmStatus();
    check(flash_result.erase);
    if(flash_result.erase_fsm != FSM_STATUS_DONE)
    {
        fail();
    }

    flash_result.step = STEP_BLANK_CHECK;
    flash_result.blank = Fapi_doBlankCheck((uint32_t *)TARGET_SECTOR,
                                           SECTOR_WORDS / 2U, &status_word);
    flash_result.blank_fail_addr = status_word.au32StatusWord[0];
    check(flash_result.blank);

    flash_result.step = STEP_PROGRAM;
    for(i = 0U; i < BLOCK_WORDS; i++)
    {
        block[i] = 0xA500U | i;
    }
    clearFsmStatus();
    enableTargetSector();
    flash_result.program = Fapi_issueAutoEcc512ProgrammingCommand((uint32_t *)TARGET_SECTOR,
                                                                  block, BLOCK_WORDS);
    while(Fapi_checkFsmForReady() == Fapi_Status_FsmBusy) {}
    flash_result.program_fsm = Fapi_getFsmStatus();
    check(flash_result.program);
    if(flash_result.program_fsm != FSM_STATUS_DONE)
    {
        fail();
    }

    flash_result.step = STEP_VERIFY;
    flash_result.verify = Fapi_doVerify((uint32_t *)TARGET_SECTOR, BLOCK_WORDS32,
                                        (uint32_t *)block, &status_word);
    flash_result.verify_fail_addr = status_word.au32StatusWord[0];
    check(flash_result.verify);

    flash_result.step = STEP_READBACK;
    // Reads go through the flash pipeline: flush it after the FSM writes.
    Fapi_flushPipeline();
    for(i = 0U; i < BLOCK_WORDS; i++)
    {
        if(((volatile uint16_t *)TARGET_SECTOR)[i] != block[i])
        {
            flash_result.readback_errors++;
        }
    }
    if(flash_result.readback_errors != 0U)
    {
        fail();
    }

    flash_result.step = STEP_DONE;
}

void main(void)
{
    Board_init();
    Board_initLed();

    // Flash pump ownership and bank 2 allocation to CPU1, then the flash API
    // sequence; the API accesses EALLOW-protected FMC registers.
    EALLOW;
    IPC_claimFlashSemaphore(IPC_FLASHSEM_OWNER_CPU1);
    SysCtl_allocateFlashBank(SYSCTL_FLASH_BANK2, SYSCTL_CPUSEL_CPU1);
    programFlash();
    EDIS;
    IPC_releaseFlashSemaphore();

    GPIO_writePin(DEVICE_GPIO_PIN_LED1, 0U);
    for(;;) {}
}
