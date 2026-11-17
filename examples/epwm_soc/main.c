// SPDX-License-Identifier: MIT
//
// Three synchronised ePWM modules:
//  - ePWM1 is the master: up-down counting, period TBPRD = 1000 TBCLK, output
//    A high while the counter is above CMPA (500), pulsing SYNCOUT at counter
//    zero. Its outputs EPWM1A and EPWM1B are complementary, with a dead band
//    of 10 TBCLK on each edge.
//  - ePWM2 and ePWM3 follow the master's synchronisation pulse and load a
//    phase shift of 100 and 200 TBCLK.
//  - Every module raises its ADC start-of-conversion A (SOCA) pulse every
//    second period (counter at period, prescaled by 2).
// Outputs: EPWM1A/B on GPIO0/1, EPWM2A on GPIO2, EPWM3A on GPIO4.
//
// @date: 17.11.2026
// @author: Baptiste Pestourie
//

#include "board.h"

#define PWM_PERIOD      1000U
#define PWM_COMPARE_A   500U
#define PWM_DEAD_BAND   10U

static void initModule(uint32_t base, uint16_t phase)
{
    EPWM_setTimeBasePeriod(base, PWM_PERIOD);
    EPWM_setTimeBaseCounterMode(base, EPWM_COUNTER_MODE_STOP_FREEZE);
    EPWM_setTimeBaseCounter(base, 0U);
    EPWM_setClockPrescaler(base, EPWM_CLOCK_DIVIDER_1, EPWM_HSCLOCK_DIVIDER_1);
    EPWM_setPeriodLoadMode(base, EPWM_PERIOD_SHADOW_LOAD);
    EPWM_setPhaseShift(base, phase);
    EPWM_setCountModeAfterSync(base, EPWM_COUNT_MODE_UP_AFTER_SYNC);

    EPWM_setCounterCompareValue(base, EPWM_COUNTER_COMPARE_A, PWM_COMPARE_A);
    EPWM_setCounterCompareShadowLoadMode(base, EPWM_COUNTER_COMPARE_A,
                                         EPWM_COMP_LOAD_ON_CNTR_ZERO);
    EPWM_setActionQualifierAction(base, EPWM_AQ_OUTPUT_A, EPWM_AQ_OUTPUT_HIGH,
                                  EPWM_AQ_OUTPUT_ON_TIMEBASE_UP_CMPA);
    EPWM_setActionQualifierAction(base, EPWM_AQ_OUTPUT_A, EPWM_AQ_OUTPUT_LOW,
                                  EPWM_AQ_OUTPUT_ON_TIMEBASE_DOWN_CMPA);

    EPWM_setADCTriggerSource(base, EPWM_SOC_A, EPWM_SOC_TBCTR_PERIOD);
    EPWM_setADCTriggerEventPrescale(base, EPWM_SOC_A, 2U);
    EPWM_enableADCTrigger(base, EPWM_SOC_A);
}

static void initDeadBand(uint32_t base)
{
    EPWM_setDeadBandDelayMode(base, EPWM_DB_RED, true);
    EPWM_setDeadBandDelayMode(base, EPWM_DB_FED, true);
    EPWM_setRisingEdgeDeadBandDelayInput(base, EPWM_DB_INPUT_EPWMA);
    EPWM_setFallingEdgeDeadBandDelayInput(base, EPWM_DB_INPUT_EPWMA);
    EPWM_setDeadBandDelayPolarity(base, EPWM_DB_RED, EPWM_DB_POLARITY_ACTIVE_HIGH);
    EPWM_setDeadBandDelayPolarity(base, EPWM_DB_FED, EPWM_DB_POLARITY_ACTIVE_LOW);
    EPWM_setRisingEdgeDelayCount(base, PWM_DEAD_BAND);
    EPWM_setFallingEdgeDelayCount(base, PWM_DEAD_BAND);
}

// ePWM1 pulses SYNCOUT at counter zero, ePWM2 and ePWM3 take it as SYNCIN.
static void initSync(void)
{
    EPWM_enablePhaseShiftLoad(EPWM2_BASE);
    EPWM_enablePhaseShiftLoad(EPWM3_BASE);
#ifdef _LAUNCHXL_F280049C
    // Each module's SYNCIN is the SYNCOUT of the previous one: ePWM2 passes
    // the pulse of ePWM1 on to ePWM3.
    EPWM_setSyncOutPulseMode(EPWM1_BASE, EPWM_SYNC_OUT_PULSE_ON_COUNTER_ZERO);
    EPWM_setSyncOutPulseMode(EPWM2_BASE, EPWM_SYNC_OUT_PULSE_ON_EPWMxSYNCIN);
#else
    EPWM_enableSyncOutPulseSource(EPWM1_BASE, EPWM_SYNC_OUT_PULSE_ON_CNTR_ZERO);
    EPWM_setSyncInPulseSource(EPWM2_BASE, EPWM_SYNC_IN_PULSE_SRC_SYNCOUT_EPWM1);
    EPWM_setSyncInPulseSource(EPWM3_BASE, EPWM_SYNC_IN_PULSE_SRC_SYNCOUT_EPWM1);
#endif
}

void main(void)
{
    Board_init();

    SysCtl_disablePeripheral(SYSCTL_PERIPH_CLK_TBCLKSYNC);
    SysCtl_enablePeripheral(SYSCTL_PERIPH_CLK_EPWM1);
    SysCtl_enablePeripheral(SYSCTL_PERIPH_CLK_EPWM2);
    SysCtl_enablePeripheral(SYSCTL_PERIPH_CLK_EPWM3);

    GPIO_setPinConfig(GPIO_0_EPWM1_A);
    GPIO_setPinConfig(GPIO_1_EPWM1_B);
    GPIO_setPinConfig(GPIO_2_EPWM2_A);
    GPIO_setPinConfig(GPIO_4_EPWM3_A);

    initModule(EPWM1_BASE, 0U);
    initModule(EPWM2_BASE, 100U);
    initModule(EPWM3_BASE, 200U);
    initDeadBand(EPWM1_BASE);
    initSync();

    // Release the time bases together, then count.
    EPWM_setTimeBaseCounterMode(EPWM1_BASE, EPWM_COUNTER_MODE_UP_DOWN);
    EPWM_setTimeBaseCounterMode(EPWM2_BASE, EPWM_COUNTER_MODE_UP_DOWN);
    EPWM_setTimeBaseCounterMode(EPWM3_BASE, EPWM_COUNTER_MODE_UP_DOWN);
    SysCtl_enablePeripheral(SYSCTL_PERIPH_CLK_TBCLKSYNC);

    for(;;)
    {
        asm(" IDLE");
    }
}
