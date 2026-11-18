// SPDX-License-Identifier: MIT
//
// Comparator subsystem (CMPSS) self-test, then an analog trip of an ePWM:
//  - the self-test of CMPSS1 to CMPSS3 sweeps the high DAC down from full scale
//    until the high comparator trips, and the low DAC up from zero until the
//    low comparator trips, polling COMPSTS; the DAC codes it stops at are left
//    in `high_trip_code` and `low_trip_code`;
//  - ePWM1A is a 1 kHz-class square wave (period 2000 TBCLK, set at zero, cleared
//    at CMPA). CMPSS4 compares pin B4 with a DAC at mid-scale; its CTRIPH goes
//    through the ePWM X-BAR (TRIP7) to the digital compare of ePWM1, whose
//    DCAEVT1 forces output A low in a one-shot trip.
// The main loop polls the trip zone flag, records it in `trip_seen`, then sleeps
// in IDLE.
//
// @date: 18.11.2026
// @author: Baptiste Pestourie
//

#include "board.h"

#define PWM_PERIOD          2000U
#define SELFTEST_MODULES    3U
#define DAC_FULL_SCALE      4095U
#define TRIP_DAC_CODE       2048U
#define SETTLE_COUNTS       20UL

// DAC codes the self-test stopped at, and 0 if every sweep terminated (1: a
// comparator never tripped).
volatile uint16_t high_trip_code[SELFTEST_MODULES];
volatile uint16_t low_trip_code[SELFTEST_MODULES];
volatile uint16_t selftest_status = 1U;
// Set once the ePWM one-shot trip zone flag rose.
volatile uint16_t trip_seen;

static const uint32_t cmpss_base[SELFTEST_MODULES] =
{
    CMPSS1_BASE, CMPSS2_BASE, CMPSS3_BASE
};

static void settle(void)
{
    SysCtl_delay(SETTLE_COUNTS);
}

static void initComparator(uint32_t base)
{
    CMPSS_enableModule(base);
    CMPSS_configDAC(base, CMPSS_DACREF_VDDA | CMPSS_DACVAL_SYSCLK |
                          CMPSS_DACSRC_SHDW);
    // Positive inputs from the DAC comparison: high trips when the pin is above
    // its DAC, low (inverted) when the pin is below its DAC.
    CMPSS_configHighComparator(base, CMPSS_INSRC_DAC);
    CMPSS_configLowComparator(base, CMPSS_INSRC_DAC | CMPSS_INV_INVERTED);
    CMPSS_configFilterHigh(base, 1U, 4U, 3U);
    CMPSS_configFilterLow(base, 1U, 4U, 3U);
    CMPSS_initFilterHigh(base);
    CMPSS_initFilterLow(base);
    CMPSS_configOutputsHigh(base, CMPSS_TRIP_FILTER | CMPSS_TRIPOUT_FILTER);
    CMPSS_configOutputsLow(base, CMPSS_TRIP_FILTER | CMPSS_TRIPOUT_FILTER);
}

// Both comparators take pin HP0 (A2, A4 and B2) as positive input.
static void selectInputs(void)
{
    ASysCtl_selectCMPHPMux(ASYSCTL_CMPHPMUX_SELECT_1, 0U);
    ASysCtl_selectCMPHPMux(ASYSCTL_CMPHPMUX_SELECT_2, 0U);
    ASysCtl_selectCMPHPMux(ASYSCTL_CMPHPMUX_SELECT_3, 0U);
    ASysCtl_selectCMPHPMux(ASYSCTL_CMPHPMUX_SELECT_4, 0U);
    ASysCtl_selectCMPLPMux(ASYSCTL_CMPLPMUX_SELECT_1, 0U);
    ASysCtl_selectCMPLPMux(ASYSCTL_CMPLPMUX_SELECT_2, 0U);
    ASysCtl_selectCMPLPMux(ASYSCTL_CMPLPMUX_SELECT_3, 0U);
}

// Sweeps the high DAC down until COMPH rises, then the low DAC up until COMPL
// rises. Returns false if one never does.
static bool selfTest(uint16_t module)
{
    const uint32_t base = cmpss_base[module];
    uint16_t code;

    // The low comparator must stay quiet while the high one is swept.
    CMPSS_setDACValueLow(base, 0U);
    for(code = DAC_FULL_SCALE; code > 0U; code--)
    {
        CMPSS_setDACValueHigh(base, code);
        settle();
        if((CMPSS_getStatus(base) & CMPSS_STS_HI_FILTOUT) != 0U)
        {
            high_trip_code[module] = code;
            break;
        }
    }
    if(code == 0U)
    {
        return false;
    }

    CMPSS_setDACValueHigh(base, DAC_FULL_SCALE);
    for(code = 0U; code < DAC_FULL_SCALE; code++)
    {
        CMPSS_setDACValueLow(base, code);
        settle();
        if((CMPSS_getStatus(base) & CMPSS_STS_LO_FILTOUT) != 0U)
        {
            low_trip_code[module] = code;
            break;
        }
    }
    return code != DAC_FULL_SCALE;
}

static void initTripPwm(void)
{
    SysCtl_disablePeripheral(SYSCTL_PERIPH_CLK_TBCLKSYNC);
    SysCtl_enablePeripheral(SYSCTL_PERIPH_CLK_EPWM1);

    EPWM_setTimeBasePeriod(EPWM1_BASE, PWM_PERIOD - 1U);
    EPWM_setTimeBaseCounter(EPWM1_BASE, 0U);
    EPWM_setClockPrescaler(EPWM1_BASE, EPWM_CLOCK_DIVIDER_1,
                           EPWM_HSCLOCK_DIVIDER_1);
    EPWM_setTimeBaseCounterMode(EPWM1_BASE, EPWM_COUNTER_MODE_UP);
    EPWM_setCounterCompareValue(EPWM1_BASE, EPWM_COUNTER_COMPARE_A,
                                PWM_PERIOD / 2U);
    EPWM_setActionQualifierAction(EPWM1_BASE, EPWM_AQ_OUTPUT_A,
                                  EPWM_AQ_OUTPUT_HIGH,
                                  EPWM_AQ_OUTPUT_ON_TIMEBASE_ZERO);
    EPWM_setActionQualifierAction(EPWM1_BASE, EPWM_AQ_OUTPUT_A,
                                  EPWM_AQ_OUTPUT_LOW,
                                  EPWM_AQ_OUTPUT_ON_TIMEBASE_UP_CMPA);

    // CMPSS4 CTRIPH -> ePWM X-BAR TRIP7 -> DCAH -> DCAEVT1 -> one-shot trip,
    // output A forced low.
    XBAR_setEPWMMuxConfig(XBAR_TRIP7, XBAR_EPWM_MUX06_CMPSS4_CTRIPH);
    XBAR_enableEPWMMux(XBAR_TRIP7, XBAR_MUX06);
    EPWM_selectDigitalCompareTripInput(EPWM1_BASE, EPWM_DC_TRIP_TRIPIN7,
                                       EPWM_DC_TYPE_DCAH);
    EPWM_setTripZoneDigitalCompareEventCondition(EPWM1_BASE,
                                                 EPWM_TZ_DC_OUTPUT_A1,
                                                 EPWM_TZ_EVENT_DCXH_HIGH);
    EPWM_enableTripZoneSignals(EPWM1_BASE, EPWM_TZ_SIGNAL_DCAEVT1);
    EPWM_setTripZoneAction(EPWM1_BASE, EPWM_TZ_ACTION_EVENT_TZA,
                           EPWM_TZ_ACTION_LOW);

    SysCtl_enablePeripheral(SYSCTL_PERIPH_CLK_TBCLKSYNC);
}

void main(void)
{
    uint16_t module;
    bool passed = true;

    Board_init();
    Board_initLed();

    SysCtl_enablePeripheral(SYSCTL_PERIPH_CLK_CMPSS1);
    SysCtl_enablePeripheral(SYSCTL_PERIPH_CLK_CMPSS2);
    SysCtl_enablePeripheral(SYSCTL_PERIPH_CLK_CMPSS3);
    SysCtl_enablePeripheral(SYSCTL_PERIPH_CLK_CMPSS4);
    selectInputs();

    for(module = 0U; module < SELFTEST_MODULES; module++)
    {
        initComparator(cmpss_base[module]);
        passed = selfTest(module) && passed;
    }
    selftest_status = passed ? 0U : 1U;

    // CMPSS4: DAC at mid-scale and no latch; the pin is a ramp past mid-scale
    // long after this point.
    initComparator(CMPSS4_BASE);
    CMPSS_setDACValueLow(CMPSS4_BASE, 0U);
    CMPSS_setDACValueHigh(CMPSS4_BASE, TRIP_DAC_CODE);
    initTripPwm();

    while((EPWM_getTripZoneFlagStatus(EPWM1_BASE) & EPWM_TZ_FLAG_OST) == 0U)
    {
    }
    trip_seen = 1U;
    GPIO_writePin(DEVICE_GPIO_PIN_LED1, 0U);

    for(;;)
    {
        asm(" IDLE");
    }
}
