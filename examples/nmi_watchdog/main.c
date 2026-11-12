// SPDX-License-Identifier: MIT
//
// NMI and NMI watchdog, exercised with a software-forced NMI flag (clock fail
// flag, forced through NMIFLGFRC):
//  - first boot (power-on): the NMI handler clears the flags, nothing else
//    happens (variant "handled"); then a second forced NMI is left uncleared
//    by the handler (variant "unhandled"), and the NMI watchdog resets the
//    device NMIWDPRD SYSCLK cycles after the flag was set;
//  - second boot (NMI watchdog reset): records the reset cause and the NMI
//    shadow flags, turns the LED on and stops.
//
// A boot record in RAM left untouched by the RTS init (.TI.noinit) survives
// the warm reset.
//
// @date: 12.11.2026
// @author: Baptiste Pestourie
//

#include "board.h"

#define BOOT_RECORD_MAGIC 0x4E4D4957UL // "NMIW"
// NMI watchdog period, in SYSCLK cycles.
#define NMI_WD_PERIOD     20000U

typedef struct
{
    uint32_t magic;
    // Boots since the last power-on, this one included.
    uint32_t boot_count;
    // NMIs taken since the last power-on.
    uint32_t nmi_count;
    // Boots caused by an NMI watchdog reset.
    uint32_t nmiwd_reset_count;
    // Raw RESC register of this boot, before clearing.
    uint32_t resc;
    // NMISHDFLG of this boot: flags set before the reset.
    uint16_t shadow_flags;
} BootRecord;

__attribute__((noinit)) volatile BootRecord boot_record;

// The NMI handler clears the flags when set.
volatile uint16_t nmi_clear_flags;
// NMIs taken during this boot.
volatile uint16_t nmi_taken;
// Main loop iterations while waiting for the NMI watchdog.
volatile uint32_t wait_loop_count;

static __interrupt void nmiIsr(void)
{
    boot_record.nmi_count++;
    nmi_taken++;
    if(nmi_clear_flags != 0U)
    {
        SysCtl_clearAllNMIFlags();
    }
}

static void updateBootRecord(void)
{
    uint32_t cause = SysCtl_getResetCause();
    bool nmiwd_reset = (cause & SYSCTL_CAUSE_NMIWDRS) != 0U;

    if((boot_record.magic != BOOT_RECORD_MAGIC) ||
       (((cause & SYSCTL_CAUSE_POR) != 0U) && !nmiwd_reset))
    {
        boot_record.magic = BOOT_RECORD_MAGIC;
        boot_record.boot_count = 0U;
        boot_record.nmi_count = 0U;
        boot_record.nmiwd_reset_count = 0U;
    }

    boot_record.boot_count++;
    if(nmiwd_reset)
    {
        boot_record.nmiwd_reset_count++;
    }
    boot_record.resc = HWREG(CPUSYS_BASE + SYSCTL_O_RESC);
    boot_record.shadow_flags = SysCtl_getNMIShadowFlagStatus();

    // RESC flags are sticky across warm resets.
    SysCtl_clearResetCause(cause);
}

// Forces the clock fail NMI flag and waits for the handler.
static void forceNmi(void)
{
    uint16_t taken = nmi_taken;

    SysCtl_forceNMIFlags(SYSCTL_NMI_CLOCKFAIL);
    while(nmi_taken == taken)
    {
    }
}

void main(void)
{
    Board_init();
    Board_initLed();
    updateBootRecord();

    Interrupt_initModule();
    Interrupt_initVectorTable();
    Interrupt_register(INT_NMI, &nmiIsr);

    // The boot ROM enables the NMI on hardware; done here as it is not run.
    SysCtl_enableNMIGlobalInterrupt();
    SysCtl_setNMIWatchdogPeriod(NMI_WD_PERIOD);

    if(boot_record.nmiwd_reset_count != 0U)
    {
        // Reset by the NMI watchdog: done.
        GPIO_writePin(DEVICE_GPIO_PIN_LED1, 0U);
        for(;;)
        {
        }
    }

    // Handled: flags cleared by the handler, no reset.
    nmi_clear_flags = 1U;
    forceNmi();

    // Unhandled: the flag stays set until the NMI watchdog resets the device.
    nmi_clear_flags = 0U;
    forceNmi();
    for(;;)
    {
        wait_loop_count++;
    }
}
