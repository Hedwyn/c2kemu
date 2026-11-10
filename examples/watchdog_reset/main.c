// SPDX-License-Identifier: MIT
//
// Warm resets by the watchdog, alternating two causes from one boot to the
// next:
//  - expiry: watchdog enabled and never serviced;
//  - out-of-window service: windowed mode, serviced before the window opens.
//
// A boot record in RAM left untouched by the RTS init (.TI.noinit) survives the
// warm resets: it counts boots and watchdog resets and keeps the last reset
// cause. It is initialized on power-on reset or when its magic word is wrong.
// Each boot flashes LED4 (watchdog resets % 4) + 1 times, then arms the next
// reset.
//
// @date: 04.11.2026
// @author: Baptiste Pestourie
//

#include "board.h"

#define BOOT_RECORD_MAGIC 0x57444F47UL // "WDOG"

// SysCtl_delay burns 5 cycles per count: 40,000 counts = 1 ms at 200 MHz.
#define DELAY_MS(ms) SysCtl_delay(40000UL * (ms))

// WDCLK = INTOSC1 (10 MHz) / 4096 / 8 = 305 Hz: the 8-bit counter overflows
// after 256 / 305 Hz = 839 ms.
#define WD_PREDIVIDER SYSCTL_WD_PREDIV_4096
#define WD_PRESCALER  SYSCTL_WD_PRESCALE_8
// Window opens at WDCNTR = 128, 420 ms after a service.
#define WD_WINDOW_MIN 128U
// Early service, 200 ms (61 counts) after the previous one: inside the closed
// part of the window.
#define WD_EARLY_SERVICE_MS 200U

enum ResetMode
{
    RESET_MODE_EXPIRY = 0,
    RESET_MODE_WINDOW = 1,
};

typedef struct
{
    uint32_t magic;
    // Boots since the last power-on, this one included.
    uint32_t boot_count;
    // Boots caused by a watchdog reset.
    uint32_t wd_reset_count;
    // Reset causes of this boot (SysCtl_getResetCause), before clearing.
    uint32_t reset_cause;
    // Raw RESC register of this boot, before clearing.
    uint32_t resc;
    // How this boot arms the next reset (enum ResetMode).
    uint16_t reset_mode;
} BootRecord;

__attribute__((noinit)) volatile BootRecord boot_record;

// Main loop iterations while waiting for the watchdog to expire.
volatile uint32_t expiry_loop_count;

static void updateBootRecord(void)
{
    uint32_t cause = SysCtl_getResetCause();
    bool wd_reset = (cause & SYSCTL_CAUSE_WDRS) != 0U;

    if((boot_record.magic != BOOT_RECORD_MAGIC) ||
       (((cause & SYSCTL_CAUSE_POR) != 0U) && !wd_reset))
    {
        boot_record.magic = BOOT_RECORD_MAGIC;
        boot_record.boot_count = 0U;
        boot_record.wd_reset_count = 0U;
    }

    boot_record.boot_count++;
    if(wd_reset)
    {
        boot_record.wd_reset_count++;
    }
    boot_record.reset_cause = cause;
    boot_record.resc = HWREG(CPUSYS_BASE + SYSCTL_O_RESC);
    boot_record.reset_mode = (boot_record.boot_count & 1U) ? RESET_MODE_EXPIRY
                                                           : RESET_MODE_WINDOW;

    // RESC flags are sticky across warm resets.
    SysCtl_clearResetCause(cause);
}

static void flashLed(uint32_t count)
{
    uint32_t i;

    for(i = 0U; i < count; i++)
    {
        GPIO_writePin(DEVICE_GPIO_PIN_LED1, 0U);
        DELAY_MS(100U);
        GPIO_writePin(DEVICE_GPIO_PIN_LED1, 1U);
        DELAY_MS(100U);
    }
}

void main(void)
{
    Board_init();
    Board_initLed();
    updateBootRecord();

    flashLed((boot_record.wd_reset_count % 4U) + 1U);

    // code_start disabled the watchdog: configure, then re-enable it.
    SysCtl_setWatchdogMode(SYSCTL_WD_MODE_RESET);
    SysCtl_setWatchdogPredivider(WD_PREDIVIDER);
    SysCtl_setWatchdogPrescaler(WD_PRESCALER);
    SysCtl_setWatchdogWindowValue(
        (boot_record.reset_mode == RESET_MODE_WINDOW) ? WD_WINDOW_MIN : 0U);
    SysCtl_serviceWatchdog();
    SysCtl_enableWatchdog();

    if(boot_record.reset_mode == RESET_MODE_WINDOW)
    {
        DELAY_MS(WD_EARLY_SERVICE_MS);
        SysCtl_serviceWatchdog();
    }

    for(;;)
    {
        expiry_loop_count++;
    }
}
