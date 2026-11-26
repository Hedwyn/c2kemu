// SPDX-License-Identifier: MIT
//
// ADC conversion triggered by an ePWM, handled in an interrupt:
//  - the offset calibration of the converter runs first: 32 software-forced
//    conversions of ADCIN1, each waited for through the ADCINT2 flag, averaged
//    into `calibration_offset`;
//  - ePWM1 counts up with a period of 2000 TBCLK and raises SOCA at every
//    period; ADCA SOC0 converts ADCIN0 on it;
//  - ADCINT1, at the end of that conversion, interrupts through PIE channel
//    1.1: the ISR reads the result into `adc_result`, counts the interrupt and
//    toggles the board LED, then acknowledges the interrupt and the PIE group.
// The main loop sleeps in IDLE.
//
// @date: 17.11.2026
// @author: Baptiste Pestourie
//

#include "board.h"

#define PWM_PERIOD          2000U
#define ACQUISITION_WINDOW  14U
#define CALIBRATION_SAMPLES 32U
#define CALIBRATION_TIMEOUT 10000UL

// Conversions handled by the ISR, and the last result.
volatile uint32_t adc_count;
volatile uint16_t adc_result;
// Average of the calibration conversions, and 0 if they completed (1: the
// ADCINT2 flag never set within the timeout).
volatile uint16_t calibration_offset;
volatile uint16_t calibration_status = 1U;
// Trim registers of ADCA after the driver set-up (F28004x: loaded from the TI
// OTP by `ADC_setVREF`, then `Device_cal` and `ADC_setINLTrim`).
volatile uint16_t adc_offset_trim;
volatile uint32_t adc_inl_trim2;
volatile uint32_t adc_inl_trim3;

static __interrupt void adcIsr(void)
{
    adc_result = ADC_readResult(ADCARESULT_BASE, ADC_SOC_NUMBER0);
    adc_count++;
    GPIO_togglePin(DEVICE_GPIO_PIN_LED1);
    ADC_clearInterruptStatus(ADCA_BASE, ADC_INT_NUMBER1);
    Interrupt_clearACKGroup(INTERRUPT_ACK_GROUP1);
}

static void initAdc(void)
{
    SysCtl_enablePeripheral(SYSCTL_PERIPH_CLK_ADCA);

    ADC_setPrescaler(ADCA_BASE, ADC_CLK_DIV_4_0);
#ifndef _LAUNCHXL_F280049C
    // The F28004x converter is 12-bit single-ended only.
    ADC_setMode(ADCA_BASE, ADC_RESOLUTION_12BIT, ADC_MODE_SINGLE_ENDED);
#endif
    ADC_setInterruptPulseMode(ADCA_BASE, ADC_PULSE_END_OF_CONV);
    // Loads the offset trims from TI OTP into the converter.
    ADC_setVREF(ADCA_BASE, ADC_REFERENCE_INTERNAL, ADC_REFERENCE_3_3V);
#ifdef _LAUNCHXL_F280049C
    // TI OTP routine loading the analog trims, and the INL trims of ADCA.
    SysCtl_deviceCal();
    ADC_setINLTrim(ADCA_BASE);
#endif
    adc_offset_trim = HWREGH(ADCA_BASE + ADC_O_OFFTRIM);
    adc_inl_trim2 = HWREG(ADCA_BASE + ADC_O_INLTRIM2);
    adc_inl_trim3 = HWREG(ADCA_BASE + ADC_O_INLTRIM3);
    ADC_enableConverter(ADCA_BASE);
    // Power-up time of the converter.
    SysCtl_delay(BOARD_DELAY_COUNTS_PER_MS);
}

// Forces SOC1 on ADCIN1 `CALIBRATION_SAMPLES` times, waiting for ADCINT2 after
// each; leaves their average in `calibration_offset`.
static void calibrate(void)
{
    uint32_t sum = 0UL;
    uint16_t i;

    ADC_setupSOC(ADCA_BASE, ADC_SOC_NUMBER1, ADC_TRIGGER_SW_ONLY,
                 ADC_CH_ADCIN1, ACQUISITION_WINDOW);
    ADC_setInterruptSource(ADCA_BASE, ADC_INT_NUMBER2, ADC_SOC_NUMBER1);
    ADC_enableInterrupt(ADCA_BASE, ADC_INT_NUMBER2);
    ADC_clearInterruptStatus(ADCA_BASE, ADC_INT_NUMBER2);

    for(i = 0U; i < CALIBRATION_SAMPLES; i++)
    {
        uint32_t timeout = CALIBRATION_TIMEOUT;

        ADC_forceSOC(ADCA_BASE, ADC_SOC_NUMBER1);
        while(!ADC_getInterruptStatus(ADCA_BASE, ADC_INT_NUMBER2))
        {
            if(--timeout == 0UL)
            {
                return;
            }
        }
        ADC_clearInterruptStatus(ADCA_BASE, ADC_INT_NUMBER2);
        sum += ADC_readResult(ADCARESULT_BASE, ADC_SOC_NUMBER1);
    }
    calibration_offset = (uint16_t)(sum / CALIBRATION_SAMPLES);
    calibration_status = 0U;
}

static void initPwm(void)
{
    SysCtl_disablePeripheral(SYSCTL_PERIPH_CLK_TBCLKSYNC);
    SysCtl_enablePeripheral(SYSCTL_PERIPH_CLK_EPWM1);

    EPWM_setTimeBasePeriod(EPWM1_BASE, PWM_PERIOD - 1U);
    EPWM_setTimeBaseCounter(EPWM1_BASE, 0U);
    EPWM_setClockPrescaler(EPWM1_BASE, EPWM_CLOCK_DIVIDER_1,
                           EPWM_HSCLOCK_DIVIDER_1);
    EPWM_setTimeBaseCounterMode(EPWM1_BASE, EPWM_COUNTER_MODE_UP);
    EPWM_setADCTriggerSource(EPWM1_BASE, EPWM_SOC_A, EPWM_SOC_TBCTR_PERIOD);
    EPWM_setADCTriggerEventPrescale(EPWM1_BASE, EPWM_SOC_A, 1U);
    EPWM_enableADCTrigger(EPWM1_BASE, EPWM_SOC_A);

    SysCtl_enablePeripheral(SYSCTL_PERIPH_CLK_TBCLKSYNC);
}

void main(void)
{
    Board_init();
    Board_initLed();

    Interrupt_initModule();
    Interrupt_initVectorTable();
    Interrupt_register(INT_ADCA1, &adcIsr);

    initAdc();
    calibrate();

    ADC_setupSOC(ADCA_BASE, ADC_SOC_NUMBER0, ADC_TRIGGER_EPWM1_SOCA,
                 ADC_CH_ADCIN0, ACQUISITION_WINDOW);
    ADC_setInterruptSource(ADCA_BASE, ADC_INT_NUMBER1, ADC_SOC_NUMBER0);
    ADC_enableInterrupt(ADCA_BASE, ADC_INT_NUMBER1);
    ADC_clearInterruptStatus(ADCA_BASE, ADC_INT_NUMBER1);
    Interrupt_enable(INT_ADCA1);

    initPwm();

    EINT;

    for(;;)
    {
        asm(" IDLE");
    }
}
