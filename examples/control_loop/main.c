// SPDX-License-Identifier: MIT
//
// Current control loop of a three-phase interleaved converter, on the
// LAUNCHXL-F280049C:
//  - start-up: settings read from an I2C EEPROM (defaults written back when
//    the content is invalid), ADC offset calibration with the converter
//    idle, CMPSS1 self-test cross-checked against the ADC;
//  - three ePWMs at 50 kHz (up-down, SYSCLK 100 MHz, TBPRD 1000), 120 degrees
//    apart through the synchronisation chain, complementary outputs with dead
//    band, on GPIO0 to GPIO5;
//  - ePWM1 raises SOCA at counter zero; ADCINA2 (current sense) is converted
//    and ADCINT1 interrupts: the ISR runs a moving-average filter (RPTB loop),
//    a PI controller in float and a reference modulated by a sine (TMU), then
//    loads the duty of the three phases;
//  - overcurrent: CMPSS1 CTRIPH goes through the ePWM X-BAR (TRIP7) to the
//    digital compare of the three ePWMs, whose DCAEVT1 and DCBEVT1 trip them
//    one-shot, outputs forced low, with no software in the path;
//  - GPIO8 is an active-low interlock sampled by the ISR: asserted, the duty is
//    forced to 0 until it is released;
//  - the main loop sends a telemetry frame on CANA every 10 ms and takes the
//    current setpoint from a command frame (0x110, 0.1 A, 16 bits little
//    endian).
//
// @date: 18.11.2026
// @author: Baptiste Pestourie
//

#include "board.h"

// ---------------------------------------------------------------- Constants

#define PWM_PERIOD          1000U           // TBPRD: 2000 TBCLK up-down, 50 kHz
#define PWM_DEAD_BAND       10U
#define PWM_MODULES         3U
#define DUTY_MAX            0.9f

#define ACQUISITION_WINDOW  14U
#define CALIBRATION_SAMPLES 32U
#define POLL_TIMEOUT        100000UL

// Current sense: 0.1 V/A around the zero-current level, 12-bit ADC, 3.3 V.
#define AMPS_PER_COUNT      (3.3f / 4096.0f / 0.1f)
#define OVERCURRENT_A       14.0f
#define SELFTEST_TOLERANCE  8U
#define DAC_FULL_SCALE      4095U
#define SETTLE_COUNTS       20UL

// Reference modulation: 100 Hz, evaluated once per PWM period.
#define MODULATION_STEP     (100.0f / 50000.0f)
#define MODULATION_DEPTH    0.1f
#define INTEGRATOR_LIMIT    0.5f

#define FIR_TAPS            8U

#define INTERLOCK_PIN       8U              // active low

#define EEPROM_ADDR         0x50U
#define EEPROM_PAGE_ADDR    0x0000U
#define I2C_BITRATE_HZ      100000UL
#define ACK_POLL_MAX        200U

#define CAN_BIT_RATE        500000UL
#define CAN_BIT_TQ          20U
#define CAN_TELEMETRY_ID    0x200U
#define CAN_TELEMETRY_OBJ   1U
#define CAN_COMMAND_ID      0x110U
#define CAN_COMMAND_OBJ     2U
#define SETPOINT_MAX_DA     130U            // 13 A, below the trip level
#define TELEMETRY_PERIODS   500U            // 10 ms

#define SETTINGS_MAGIC      0xC0DEU
// Settings words stored in the EEPROM, two bytes each, last word is the
// checksum of the others.
#define SETTINGS_WORDS      6U

typedef enum
{
    STATE_INIT = 0,
    STATE_RUN,
    STATE_INTERLOCK,    // interlock asserted, duty forced to 0
    STATE_TRIPPED,      // overcurrent one-shot trip, until reset
    STATE_FAULT         // start-up check failed, PWM never started
} State;

typedef struct
{
    uint16_t magic;
    uint16_t kp_e4;         // proportional gain, 1e-4 duty per A
    uint16_t ki_e4;         // integral gain, 1e-4 duty per A and period
    uint16_t setpoint_dA;   // current setpoint, 0.1 A
    uint16_t boot_count;
} Settings;

// ------------------------------------------------------------------ Results
// Left in RAM for the debugger and the tests.

volatile State state = STATE_INIT;
volatile uint32_t isr_count;
volatile float current_a;           // filtered
volatile float duty;
volatile uint16_t zero_level;       // ADC counts at zero current
volatile uint16_t selftest_code;    // DAC code CMPSS1 tripped at
volatile uint16_t selftest_status = 1U;  // 0 passed
volatile uint16_t settings_status = 1U;  // 0 read from the EEPROM, 1 defaults
volatile uint16_t telemetry_count;
Settings settings = { SETTINGS_MAGIC, 200U, 5U, 80U, 0U };

static float history[FIR_TAPS];
static const float fir_taps[FIR_TAPS] =
{
    0.125f, 0.125f, 0.125f, 0.125f, 0.125f, 0.125f, 0.125f, 0.125f
};
static float integrator;
static float modulation_phase;

static const uint32_t pwm_base[PWM_MODULES] = { EPWM1_BASE, EPWM2_BASE, EPWM3_BASE };

// ----------------------------------------------------------- Control ISR

static __interrupt void controlIsr(void)
{
    const float kp = (float)settings.kp_e4 * 1.0e-4f;
    const float ki = (float)settings.ki_e4 * 1.0e-4f;
    float filtered = 0.0f;
    float reference;
    float error;
    float output;
    uint16_t compare;
    uint16_t i;

    const float measured = ((float)ADC_readResult(ADCARESULT_BASE, ADC_SOC_NUMBER0) -
                            (float)zero_level) * AMPS_PER_COUNT;

    // Moving average: shift the history, then weight it.
    for(i = FIR_TAPS - 1U; i > 0U; i--)
    {
        history[i] = history[i - 1U];
    }
    history[0] = measured;
    for(i = 0U; i < FIR_TAPS; i++)
    {
        filtered += history[i] * fir_taps[i];
    }
    current_a = filtered;

    modulation_phase += MODULATION_STEP;
    if(modulation_phase >= 1.0f)
    {
        modulation_phase -= 1.0f;
    }
    reference = ((float)settings.setpoint_dA * 0.1f) *
                (1.0f + MODULATION_DEPTH * __sinpuf32(modulation_phase));

    if((EPWM_getTripZoneFlagStatus(EPWM1_BASE) & EPWM_TZ_FLAG_OST) != 0U)
    {
        state = STATE_TRIPPED;
    }
    else if(GPIO_readPin(INTERLOCK_PIN) == 0U)
    {
        state = STATE_INTERLOCK;
    }
    else
    {
        state = STATE_RUN;
    }

    if(state == STATE_RUN)
    {
        error = reference - filtered;
        integrator += ki * error;
        if(integrator > INTEGRATOR_LIMIT)
        {
            integrator = INTEGRATOR_LIMIT;
        }
        else if(integrator < -INTEGRATOR_LIMIT)
        {
            integrator = -INTEGRATOR_LIMIT;
        }
        output = kp * error + integrator;
        if(output < 0.0f)
        {
            output = 0.0f;
        }
        else if(output > DUTY_MAX)
        {
            output = DUTY_MAX;
        }
    }
    else
    {
        integrator = 0.0f;
        output = 0.0f;
    }
    duty = output;

    // Output A is high while the counter is above CMPA. CMPA = TBPRD would
    // leave it high (the down-count never matches it again): one count below
    // gives a pulse the dead band swallows.
    compare = (uint16_t)((1.0f - output) * (float)PWM_PERIOD);
    if(compare >= PWM_PERIOD)
    {
        compare = PWM_PERIOD - 1U;
    }
    for(i = 0U; i < PWM_MODULES; i++)
    {
        EPWM_setCounterCompareValue(pwm_base[i], EPWM_COUNTER_COMPARE_A, compare);
    }

    isr_count++;
    ADC_clearInterruptStatus(ADCA_BASE, ADC_INT_NUMBER1);
    Interrupt_clearACKGroup(INTERRUPT_ACK_GROUP1);
}

// ------------------------------------------------------------------- I2C

static void initI2c(void)
{
    SysCtl_enablePeripheral(SYSCTL_PERIPH_CLK_I2CA);

    GPIO_setDirectionMode(DEVICE_GPIO_PIN_SDAA, GPIO_DIR_MODE_IN);
    GPIO_setPadConfig(DEVICE_GPIO_PIN_SDAA, GPIO_PIN_TYPE_PULLUP);
    GPIO_setQualificationMode(DEVICE_GPIO_PIN_SDAA, GPIO_QUAL_ASYNC);
    GPIO_setDirectionMode(DEVICE_GPIO_PIN_SCLA, GPIO_DIR_MODE_IN);
    GPIO_setPadConfig(DEVICE_GPIO_PIN_SCLA, GPIO_PIN_TYPE_PULLUP);
    GPIO_setQualificationMode(DEVICE_GPIO_PIN_SCLA, GPIO_QUAL_ASYNC);
    GPIO_setPinConfig(DEVICE_GPIO_CFG_SDAA);
    GPIO_setPinConfig(DEVICE_GPIO_CFG_SCLA);

    I2C_disableModule(I2CA_BASE);
    I2C_initController(I2CA_BASE, BOARD_SYSCLK_HZ, I2C_BITRATE_HZ, I2C_DUTYCYCLE_50);
    I2C_setBitCount(I2CA_BASE, I2C_BITCOUNT_8);
    I2C_setAddressMode(I2CA_BASE, I2C_ADDR_MODE_7BITS);
    I2C_setEmulationMode(I2CA_BASE, I2C_EMULATION_FREE_RUN);
    I2C_disableFIFO(I2CA_BASE);
    I2C_setTargetAddress(I2CA_BASE, EEPROM_ADDR);
    I2C_enableModule(I2CA_BASE);
}

// Waits for one of `flags`; false on NACK or timeout.
static bool waitStatus(uint16_t flags)
{
    uint32_t polls;

    for(polls = 0UL; polls < POLL_TIMEOUT; polls++)
    {
        const uint16_t status = I2C_getStatus(I2CA_BASE);

        if((status & I2C_STS_NO_ACK) != 0U)
        {
            return false;
        }
        if((status & flags) != 0U)
        {
            return true;
        }
    }
    return false;
}

static void abortTransfer(void)
{
    I2C_sendStopCondition(I2CA_BASE);
    I2C_clearStatus(I2CA_BASE, I2C_STS_NO_ACK);
    (void)waitStatus(I2C_STS_STOP_CONDITION);
    I2C_clearStatus(I2CA_BASE, I2C_STS_STOP_CONDITION);
}

static bool waitBusFree(void)
{
    uint32_t polls;

    for(polls = 0UL; polls < POLL_TIMEOUT; polls++)
    {
        if(!I2C_isBusBusy(I2CA_BASE))
        {
            return true;
        }
    }
    return false;
}

// Word address then `count` data bytes. With `stop` the transfer ends with
// STOP, else with ARDY so that a repeated START can follow.
static bool writeTransfer(uint16_t word_addr, const uint16_t *data, uint16_t count,
                          bool stop)
{
    bool ok = waitBusFree();
    uint16_t i;

    if(!ok)
    {
        return false;
    }
    I2C_setDataCount(I2CA_BASE, count + 2U);
    I2C_setConfig(I2CA_BASE, I2C_CONTROLLER_SEND_MODE);
    I2C_putData(I2CA_BASE, word_addr >> 8);
    I2C_sendStartCondition(I2CA_BASE);
    if(stop)
    {
        I2C_sendStopCondition(I2CA_BASE);
    }

    ok = waitStatus(I2C_STS_TX_DATA_RDY);
    if(ok)
    {
        I2C_putData(I2CA_BASE, word_addr & 0xFFU);
    }
    for(i = 0U; i < count && ok; i++)
    {
        ok = waitStatus(I2C_STS_TX_DATA_RDY);
        if(ok)
        {
            I2C_putData(I2CA_BASE, data[i] & 0xFFU);
        }
    }
    if(ok)
    {
        ok = waitStatus(stop ? I2C_STS_STOP_CONDITION : I2C_STS_REG_ACCESS_RDY);
    }
    if(!ok)
    {
        abortTransfer();
    }
    I2C_clearStatus(I2CA_BASE, I2C_STS_STOP_CONDITION);
    return ok;
}

// Random read: word address, repeated START, `count` bytes, STOP.
static bool readBytes(uint16_t word_addr, uint16_t *data, uint16_t count)
{
    bool ok = writeTransfer(word_addr, 0, 0U, false);
    uint16_t i;

    if(!ok)
    {
        return false;
    }
    I2C_setDataCount(I2CA_BASE, count);
    I2C_setConfig(I2CA_BASE, I2C_CONTROLLER_RECEIVE_MODE);
    I2C_sendStartCondition(I2CA_BASE);
    I2C_sendStopCondition(I2CA_BASE);
    for(i = 0U; i < count && ok; i++)
    {
        ok = waitStatus(I2C_STS_RX_DATA_RDY);
        if(ok)
        {
            data[i] = I2C_getData(I2CA_BASE);
        }
    }
    if(ok)
    {
        ok = waitStatus(I2C_STS_STOP_CONDITION);
    }
    if(!ok)
    {
        abortTransfer();
    }
    I2C_clearStatus(I2CA_BASE, I2C_STS_STOP_CONDITION);
    return ok;
}

// The device NACKs its address until the internal write cycle is over.
static bool waitWriteCycle(void)
{
    uint16_t polls;

    for(polls = 0U; polls < ACK_POLL_MAX; polls++)
    {
        if(writeTransfer(EEPROM_PAGE_ADDR, 0, 0U, true))
        {
            return true;
        }
    }
    return false;
}

static uint16_t checksum(const uint16_t *words)
{
    uint16_t sum = 0U;
    uint16_t i;

    for(i = 0U; i < SETTINGS_WORDS - 1U; i++)
    {
        sum += words[i];
    }
    return sum;
}

static bool storeSettings(void)
{
    uint16_t words[SETTINGS_WORDS];
    uint16_t bytes[2U * SETTINGS_WORDS];
    uint16_t i;

    words[0] = settings.magic;
    words[1] = settings.kp_e4;
    words[2] = settings.ki_e4;
    words[3] = settings.setpoint_dA;
    words[4] = settings.boot_count;
    words[5] = checksum(words);
    for(i = 0U; i < SETTINGS_WORDS; i++)
    {
        bytes[2U * i] = words[i] & 0xFFU;
        bytes[2U * i + 1U] = words[i] >> 8;
    }
    return writeTransfer(EEPROM_PAGE_ADDR, bytes, 2U * SETTINGS_WORDS, true) &&
           waitWriteCycle();
}

// Reads the settings, keeps the defaults if the content is invalid. Counts
// this boot and writes the settings back either way.
static void loadSettings(void)
{
    uint16_t words[SETTINGS_WORDS];
    uint16_t bytes[2U * SETTINGS_WORDS];
    uint16_t i;

    if(readBytes(EEPROM_PAGE_ADDR, bytes, 2U * SETTINGS_WORDS))
    {
        for(i = 0U; i < SETTINGS_WORDS; i++)
        {
            words[i] = bytes[2U * i] | (bytes[2U * i + 1U] << 8);
        }
        if(words[0] == SETTINGS_MAGIC && words[5] == checksum(words))
        {
            settings.kp_e4 = words[1];
            settings.ki_e4 = words[2];
            settings.setpoint_dA = words[3];
            settings.boot_count = words[4];
            settings_status = 0U;
        }
    }
    settings.boot_count++;
    (void)storeSettings();
}

// -------------------------------------------------------------------- ADC

static void initAdc(void)
{
    SysCtl_enablePeripheral(SYSCTL_PERIPH_CLK_ADCA);

    ADC_setPrescaler(ADCA_BASE, ADC_CLK_DIV_4_0);
    ADC_setInterruptPulseMode(ADCA_BASE, ADC_PULSE_END_OF_CONV);
    ADC_setVREF(ADCA_BASE, ADC_REFERENCE_INTERNAL, ADC_REFERENCE_3_3V);
    ADC_enableConverter(ADCA_BASE);
    SysCtl_delay(BOARD_DELAY_COUNTS_PER_MS);
}

// One software-forced conversion of the current sense; false on timeout.
static bool convertCurrent(uint16_t *counts)
{
    uint32_t timeout = POLL_TIMEOUT;

    ADC_forceSOC(ADCA_BASE, ADC_SOC_NUMBER1);
    while(!ADC_getInterruptStatus(ADCA_BASE, ADC_INT_NUMBER2))
    {
        if(--timeout == 0UL)
        {
            return false;
        }
    }
    ADC_clearInterruptStatus(ADCA_BASE, ADC_INT_NUMBER2);
    *counts = ADC_readResult(ADCARESULT_BASE, ADC_SOC_NUMBER1);
    return true;
}

// The PWM is not running: the current is zero, and the average of the
// conversions is the zero-current level (sensor offset included).
static bool calibrate(void)
{
    uint32_t sum = 0UL;
    uint16_t counts;
    uint16_t i;

    ADC_setupSOC(ADCA_BASE, ADC_SOC_NUMBER1, ADC_TRIGGER_SW_ONLY,
                 ADC_CH_ADCIN2, ACQUISITION_WINDOW);
    ADC_setInterruptSource(ADCA_BASE, ADC_INT_NUMBER2, ADC_SOC_NUMBER1);
    ADC_enableInterrupt(ADCA_BASE, ADC_INT_NUMBER2);
    ADC_clearInterruptStatus(ADCA_BASE, ADC_INT_NUMBER2);

    for(i = 0U; i < CALIBRATION_SAMPLES; i++)
    {
        if(!convertCurrent(&counts))
        {
            return false;
        }
        sum += counts;
    }
    zero_level = (uint16_t)(sum / CALIBRATION_SAMPLES);
    return true;
}

// ------------------------------------------------------------------ CMPSS

static void settle(void)
{
    SysCtl_delay(SETTLE_COUNTS);
}

static void initComparator(void)
{
    SysCtl_enablePeripheral(SYSCTL_PERIPH_CLK_CMPSS1);
    // CMPSS1 reads pin HP0, the current sense (ADCINA2).
    ASysCtl_selectCMPHPMux(ASYSCTL_CMPHPMUX_SELECT_1, 0U);

    CMPSS_enableModule(CMPSS1_BASE);
    CMPSS_configDAC(CMPSS1_BASE, CMPSS_DACREF_VDDA | CMPSS_DACVAL_SYSCLK |
                                 CMPSS_DACSRC_SHDW);
    CMPSS_configHighComparator(CMPSS1_BASE, CMPSS_INSRC_DAC);
    CMPSS_configFilterHigh(CMPSS1_BASE, 1U, 4U, 3U);
    CMPSS_initFilterHigh(CMPSS1_BASE);
    CMPSS_configOutputsHigh(CMPSS1_BASE, CMPSS_TRIP_FILTER | CMPSS_TRIPOUT_FILTER);
}

// Sweeps the DAC down from full scale until the comparator trips: the code it
// stops at is the pin voltage seen by the comparator, which must match what
// the ADC measured. Leaves the DAC at the overcurrent level.
static bool selfTest(void)
{
    uint16_t code;
    uint16_t trip_code;

    for(code = DAC_FULL_SCALE; code > 0U; code--)
    {
        CMPSS_setDACValueHigh(CMPSS1_BASE, code);
        settle();
        if((CMPSS_getStatus(CMPSS1_BASE) & CMPSS_STS_HI_FILTOUT) != 0U)
        {
            break;
        }
    }
    selftest_code = code;
    trip_code = zero_level + (uint16_t)(OVERCURRENT_A / AMPS_PER_COUNT);
    CMPSS_setDACValueHigh(CMPSS1_BASE, trip_code > DAC_FULL_SCALE ? DAC_FULL_SCALE : trip_code);

    return code != 0U && code + SELFTEST_TOLERANCE >= zero_level &&
           code <= zero_level + SELFTEST_TOLERANCE;
}

// -------------------------------------------------------------------- PWM

static void initModule(uint32_t base, uint16_t phase, EPWM_SyncCountMode after_sync)
{
    EPWM_setTimeBasePeriod(base, PWM_PERIOD);
    EPWM_setTimeBaseCounterMode(base, EPWM_COUNTER_MODE_STOP_FREEZE);
    EPWM_setTimeBaseCounter(base, 0U);
    EPWM_setClockPrescaler(base, EPWM_CLOCK_DIVIDER_1, EPWM_HSCLOCK_DIVIDER_1);
    EPWM_setPeriodLoadMode(base, EPWM_PERIOD_SHADOW_LOAD);
    EPWM_setPhaseShift(base, phase);
    EPWM_setCountModeAfterSync(base, after_sync);

    // Duty 0 until the first ISR.
    EPWM_setCounterCompareValue(base, EPWM_COUNTER_COMPARE_A, PWM_PERIOD - 1U);
    EPWM_setCounterCompareShadowLoadMode(base, EPWM_COUNTER_COMPARE_A,
                                         EPWM_COMP_LOAD_ON_CNTR_ZERO);
    EPWM_setActionQualifierAction(base, EPWM_AQ_OUTPUT_A, EPWM_AQ_OUTPUT_HIGH,
                                  EPWM_AQ_OUTPUT_ON_TIMEBASE_UP_CMPA);
    EPWM_setActionQualifierAction(base, EPWM_AQ_OUTPUT_A, EPWM_AQ_OUTPUT_LOW,
                                  EPWM_AQ_OUTPUT_ON_TIMEBASE_DOWN_CMPA);

    // Complementary outputs: B is A inverted, delayed on both edges.
    EPWM_setDeadBandDelayMode(base, EPWM_DB_RED, true);
    EPWM_setDeadBandDelayMode(base, EPWM_DB_FED, true);
    EPWM_setRisingEdgeDeadBandDelayInput(base, EPWM_DB_INPUT_EPWMA);
    EPWM_setFallingEdgeDeadBandDelayInput(base, EPWM_DB_INPUT_EPWMA);
    EPWM_setDeadBandDelayPolarity(base, EPWM_DB_RED, EPWM_DB_POLARITY_ACTIVE_HIGH);
    EPWM_setDeadBandDelayPolarity(base, EPWM_DB_FED, EPWM_DB_POLARITY_ACTIVE_LOW);
    EPWM_setRisingEdgeDelayCount(base, PWM_DEAD_BAND);
    EPWM_setFallingEdgeDelayCount(base, PWM_DEAD_BAND);

    // CMPSS1 CTRIPH -> ePWM X-BAR TRIP7 -> DCAH and DCBH -> DCAEVT1 and
    // DCBEVT1 -> one-shot trip, both outputs forced low (an output follows the
    // events of its own side only).
    EPWM_selectDigitalCompareTripInput(base, EPWM_DC_TRIP_TRIPIN7, EPWM_DC_TYPE_DCAH);
    EPWM_selectDigitalCompareTripInput(base, EPWM_DC_TRIP_TRIPIN7, EPWM_DC_TYPE_DCBH);
    EPWM_setTripZoneDigitalCompareEventCondition(base, EPWM_TZ_DC_OUTPUT_A1,
                                                 EPWM_TZ_EVENT_DCXH_HIGH);
    EPWM_setTripZoneDigitalCompareEventCondition(base, EPWM_TZ_DC_OUTPUT_B1,
                                                 EPWM_TZ_EVENT_DCXH_HIGH);
    EPWM_enableTripZoneSignals(base, EPWM_TZ_SIGNAL_DCAEVT1 | EPWM_TZ_SIGNAL_DCBEVT1);
    EPWM_setTripZoneAction(base, EPWM_TZ_ACTION_EVENT_TZA, EPWM_TZ_ACTION_LOW);
    EPWM_setTripZoneAction(base, EPWM_TZ_ACTION_EVENT_TZB, EPWM_TZ_ACTION_LOW);
}

static void initPwm(void)
{
    SysCtl_disablePeripheral(SYSCTL_PERIPH_CLK_TBCLKSYNC);
    SysCtl_enablePeripheral(SYSCTL_PERIPH_CLK_EPWM1);
    SysCtl_enablePeripheral(SYSCTL_PERIPH_CLK_EPWM2);
    SysCtl_enablePeripheral(SYSCTL_PERIPH_CLK_EPWM3);

    GPIO_setPinConfig(GPIO_0_EPWM1_A);
    GPIO_setPinConfig(GPIO_1_EPWM1_B);
    GPIO_setPinConfig(GPIO_2_EPWM2_A);
    GPIO_setPinConfig(GPIO_3_EPWM2_B);
    GPIO_setPinConfig(GPIO_4_EPWM3_A);
    GPIO_setPinConfig(GPIO_5_EPWM3_B);

    XBAR_setEPWMMuxConfig(XBAR_TRIP7, XBAR_EPWM_MUX00_CMPSS1_CTRIPH);
    XBAR_enableEPWMMux(XBAR_TRIP7, XBAR_MUX00);

    // The switching period is 2 * PWM_PERIOD TBCLK: ePWM2 leads by a third of
    // it counting up from its phase, ePWM3 by two thirds counting down.
    initModule(EPWM1_BASE, 0U, EPWM_COUNT_MODE_UP_AFTER_SYNC);
    initModule(EPWM2_BASE, (2U * PWM_PERIOD) / 3U, EPWM_COUNT_MODE_UP_AFTER_SYNC);
    initModule(EPWM3_BASE, (2U * PWM_PERIOD) / 3U, EPWM_COUNT_MODE_DOWN_AFTER_SYNC);

    // ePWM1 pulses SYNCOUT at counter zero; ePWM2 passes it on to ePWM3.
    EPWM_enablePhaseShiftLoad(EPWM2_BASE);
    EPWM_enablePhaseShiftLoad(EPWM3_BASE);
    EPWM_setSyncOutPulseMode(EPWM1_BASE, EPWM_SYNC_OUT_PULSE_ON_COUNTER_ZERO);
    EPWM_setSyncOutPulseMode(EPWM2_BASE, EPWM_SYNC_OUT_PULSE_ON_EPWMxSYNCIN);

    // The ADC samples at the counter zero of ePWM1.
    EPWM_setADCTriggerSource(EPWM1_BASE, EPWM_SOC_A, EPWM_SOC_TBCTR_ZERO);
    EPWM_setADCTriggerEventPrescale(EPWM1_BASE, EPWM_SOC_A, 1U);
    EPWM_enableADCTrigger(EPWM1_BASE, EPWM_SOC_A);

    // Release the time bases together, then count.
    EPWM_setTimeBaseCounterMode(EPWM1_BASE, EPWM_COUNTER_MODE_UP_DOWN);
    EPWM_setTimeBaseCounterMode(EPWM2_BASE, EPWM_COUNTER_MODE_UP_DOWN);
    EPWM_setTimeBaseCounterMode(EPWM3_BASE, EPWM_COUNTER_MODE_UP_DOWN);
    SysCtl_enablePeripheral(SYSCTL_PERIPH_CLK_TBCLKSYNC);
}

// -------------------------------------------------------------------- CAN

static void initCan(void)
{
    CAN_selectClockSource(CANA_BASE, CAN_CLOCK_SOURCE_SYS);
    SysCtl_enablePeripheral(SYSCTL_PERIPH_CLK_CANA);
    GPIO_setPinConfig(DEVICE_GPIO_CFG_CANRXA);
    GPIO_setPinConfig(DEVICE_GPIO_CFG_CANTXA);

    CAN_initModule(CANA_BASE);
    CAN_setBitRate(CANA_BASE, BOARD_SYSCLK_HZ, CAN_BIT_RATE, CAN_BIT_TQ);
    CAN_setupMessageObject(CANA_BASE, CAN_TELEMETRY_OBJ, CAN_TELEMETRY_ID,
                           CAN_MSG_FRAME_STD, CAN_MSG_OBJ_TYPE_TX, 0U,
                           CAN_MSG_OBJ_NO_FLAGS, 8U);
    CAN_setupMessageObject(CANA_BASE, CAN_COMMAND_OBJ, CAN_COMMAND_ID,
                           CAN_MSG_FRAME_STD, CAN_MSG_OBJ_TYPE_RX, 0U,
                           CAN_MSG_OBJ_NO_FLAGS, 2U);
    CAN_startModule(CANA_BASE);
}

// Command frame: current setpoint (0.1 A, 16 bits, little endian), applied
// until the next command; kept within the safe range.
static void receiveCommand(void)
{
    uint16_t data[8];
    uint32_t id;
    CAN_MsgFrameType type;
    uint16_t setpoint;

    if((CAN_getNewDataFlags(CANA_BASE) & (1UL << (CAN_COMMAND_OBJ - 1U))) == 0U)
    {
        return;
    }
    if(CAN_readMessageWithID(CANA_BASE, CAN_COMMAND_OBJ, &type, &id, data))
    {
        setpoint = (data[0] & 0xFFU) | ((data[1] & 0xFFU) << 8);
        settings.setpoint_dA = (setpoint > SETPOINT_MAX_DA) ? SETPOINT_MAX_DA : setpoint;
    }
}

// Frame: current (0.01 A, signed), duty (1/1000), state, boot count, counter.
static void sendTelemetry(void)
{
    const int16_t centi_amps = (int16_t)(current_a * 100.0f);
    const uint16_t permille = (uint16_t)(duty * 1000.0f);
    uint16_t data[8];

    // The previous frame is still waiting for the bus.
    if((CAN_getTxRequests(CANA_BASE) & (1UL << (CAN_TELEMETRY_OBJ - 1U))) != 0U)
    {
        return;
    }
    data[0] = (uint16_t)centi_amps & 0xFFU;
    data[1] = ((uint16_t)centi_amps >> 8) & 0xFFU;
    data[2] = permille & 0xFFU;
    data[3] = permille >> 8;
    data[4] = (uint16_t)state;
    data[5] = settings.boot_count & 0xFFU;
    data[6] = telemetry_count & 0xFFU;
    data[7] = (telemetry_count >> 8) & 0xFFU;
    CAN_sendMessage(CANA_BASE, CAN_TELEMETRY_OBJ, 8U, data);
    telemetry_count++;
    GPIO_togglePin(DEVICE_GPIO_PIN_LED1);
}

// ------------------------------------------------------------------- Main

static void startControl(void)
{
    Interrupt_register(INT_ADCA1, &controlIsr);

    ADC_setupSOC(ADCA_BASE, ADC_SOC_NUMBER0, ADC_TRIGGER_EPWM1_SOCA,
                 ADC_CH_ADCIN2, ACQUISITION_WINDOW);
    ADC_setInterruptSource(ADCA_BASE, ADC_INT_NUMBER1, ADC_SOC_NUMBER0);
    ADC_enableInterrupt(ADCA_BASE, ADC_INT_NUMBER1);
    ADC_clearInterruptStatus(ADCA_BASE, ADC_INT_NUMBER1);
    Interrupt_enable(INT_ADCA1);

    initPwm();
    state = STATE_RUN;
    EINT;
}

void main(void)
{
    uint32_t last_telemetry = 0UL;

    Board_init();
    Board_initLed();

    GPIO_setDirectionMode(INTERLOCK_PIN, GPIO_DIR_MODE_IN);
    GPIO_setPadConfig(INTERLOCK_PIN, GPIO_PIN_TYPE_PULLUP);

    Interrupt_initModule();
    Interrupt_initVectorTable();

    initI2c();
    loadSettings();

    initAdc();
    initComparator();
    initCan();

    if(calibrate() && selfTest())
    {
        selftest_status = 0U;
        startControl();
    }
    else
    {
        state = STATE_FAULT;
    }

    for(;;)
    {
        receiveCommand();
        if(isr_count - last_telemetry >= TELEMETRY_PERIODS || state == STATE_FAULT)
        {
            last_telemetry = isr_count;
            sendTelemetry();
            if(state == STATE_FAULT)
            {
                SysCtl_delay(BOARD_DELAY_COUNTS_PER_MS * 10UL);
            }
        }
    }
}
