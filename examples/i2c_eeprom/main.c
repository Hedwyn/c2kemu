// SPDX-License-Identifier: MIT
//
// Polled I2C controller against a 24xx serial EEPROM (24LC256 / 24AA256UID:
// 7-bit address 0x50, 16-bit word address, 64-byte pages).
//
// One run: reads the test page, derives a new pattern from its first byte
// (so each run writes different data and the previous run's data is visible),
// writes the page, ack-polls until the internal write cycle completes, then
// reads the page back with a random-address + sequential read and compares.
// I2CA (GPIO104 SDA, GPIO105 SCL), FIFO off, 100 kHz, no interrupts.
//
// LED4: steady on = pass, fast blink (10 Hz) = failure (see eeprom_status).
//
// @date: 04.11.2026
// @author: Baptiste Pestourie
//

#include "board.h"

#define EEPROM_ADDR       0x50U
#define EEPROM_PAGE_SIZE  64U
#define TEST_PAGE_ADDR    0x0100U   // Page-aligned word address.
#define I2C_BITRATE_HZ    100000UL

// Status polls before giving up on a single bus event (much longer than one
// byte time at 100 kHz).
#define POLL_TIMEOUT      100000UL
// Ack-polling attempts during the internal write cycle (each attempt is an
// address-only transaction of ~0.3 ms, tWC is 5 ms max).
#define ACK_POLL_MAX      200U

typedef enum
{
    EEPROM_RUNNING = 0,
    EEPROM_PASS,
    EEPROM_ERR_NACK,       // No device at EEPROM_ADDR (or write-protected NACK).
    EEPROM_ERR_TIMEOUT,    // Bus event did not happen in time.
    EEPROM_ERR_WRITE_CYCLE,// Device kept NACKing after the page write.
    EEPROM_ERR_MISMATCH,   // Read-back differs from what was written.
} EepromStatus;

// Results, for inspection from the debugger.
volatile EepromStatus eeprom_status = EEPROM_RUNNING;
uint16_t eeprom_run_count;          // Seed of the pattern written by this run.
uint16_t eeprom_ack_polls;          // NACKed polls before the write cycle ended.
uint16_t eeprom_mismatch_index;     // First differing byte, if any.
uint16_t eeprom_tx[EEPROM_PAGE_SIZE];
uint16_t eeprom_rx[EEPROM_PAGE_SIZE];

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

// Waits for any of `flags` in STR. NACK ends the wait early.
static EepromStatus waitStatus(uint16_t flags)
{
    uint32_t polls;
    for(polls = 0; polls < POLL_TIMEOUT; polls++)
    {
        uint16_t status = I2C_getStatus(I2CA_BASE);
        if((status & I2C_STS_NO_ACK) != 0U)
        {
            return EEPROM_ERR_NACK;
        }
        if((status & flags) != 0U)
        {
            return EEPROM_RUNNING;
        }
    }
    return EEPROM_ERR_TIMEOUT;
}

// Ends a transaction after a NACK: STOP, then clear the NACK flag.
static void abortTransfer(void)
{
    I2C_sendStopCondition(I2CA_BASE);
    I2C_clearStatus(I2CA_BASE, I2C_STS_NO_ACK);
    (void)waitStatus(I2C_STS_STOP_CONDITION);
    I2C_clearStatus(I2CA_BASE, I2C_STS_STOP_CONDITION);
}

static EepromStatus waitBusFree(void)
{
    uint32_t polls;
    for(polls = 0; polls < POLL_TIMEOUT; polls++)
    {
        if(!I2C_isBusBusy(I2CA_BASE))
        {
            return EEPROM_RUNNING;
        }
    }
    return EEPROM_ERR_TIMEOUT;
}

// Sends the 16-bit word address then `count` data bytes. With `stop`, the
// transaction ends with STOP (page write, ack poll); without, it ends with
// ARDY so that a repeated START can follow (random read).
static EepromStatus writeTransfer(uint16_t word_addr, const uint16_t *data,
                                  uint16_t count, bool stop)
{
    EepromStatus status = waitBusFree();
    uint16_t i;
    if(status != EEPROM_RUNNING)
    {
        return status;
    }

    I2C_setDataCount(I2CA_BASE, count + 2U);
    I2C_setConfig(I2CA_BASE, I2C_CONTROLLER_SEND_MODE);
    I2C_putData(I2CA_BASE, word_addr >> 8);
    I2C_sendStartCondition(I2CA_BASE);
    if(stop)
    {
        I2C_sendStopCondition(I2CA_BASE);
    }

    status = waitStatus(I2C_STS_TX_DATA_RDY);
    if(status == EEPROM_RUNNING)
    {
        I2C_putData(I2CA_BASE, word_addr & 0xFFU);
    }
    for(i = 0; i < count && status == EEPROM_RUNNING; i++)
    {
        status = waitStatus(I2C_STS_TX_DATA_RDY);
        if(status == EEPROM_RUNNING)
        {
            I2C_putData(I2CA_BASE, data[i] & 0xFFU);
        }
    }
    if(status == EEPROM_RUNNING)
    {
        status = waitStatus(stop ? I2C_STS_STOP_CONDITION : I2C_STS_REG_ACCESS_RDY);
    }

    if(status == EEPROM_ERR_NACK)
    {
        abortTransfer();
    }
    I2C_clearStatus(I2CA_BASE, I2C_STS_STOP_CONDITION);
    return status;
}

// Random-address read: address write, repeated START, `count` bytes, STOP.
static EepromStatus readPage(uint16_t word_addr, uint16_t *data, uint16_t count)
{
    EepromStatus status = writeTransfer(word_addr, 0, 0U, false);
    uint16_t i;
    if(status != EEPROM_RUNNING)
    {
        return status;
    }

    I2C_setDataCount(I2CA_BASE, count);
    I2C_setConfig(I2CA_BASE, I2C_CONTROLLER_RECEIVE_MODE);
    I2C_sendStartCondition(I2CA_BASE);
    I2C_sendStopCondition(I2CA_BASE);

    for(i = 0; i < count && status == EEPROM_RUNNING; i++)
    {
        status = waitStatus(I2C_STS_RX_DATA_RDY);
        if(status == EEPROM_RUNNING)
        {
            data[i] = I2C_getData(I2CA_BASE);
        }
    }
    if(status == EEPROM_RUNNING)
    {
        status = waitStatus(I2C_STS_STOP_CONDITION);
    }

    if(status == EEPROM_ERR_NACK)
    {
        abortTransfer();
    }
    I2C_clearStatus(I2CA_BASE, I2C_STS_STOP_CONDITION);
    return status;
}

// Ack polling: the device NACKs its address until the internal write cycle
// is over. An address-only write (no data byte) starts no new write cycle.
static EepromStatus waitWriteCycle(void)
{
    for(eeprom_ack_polls = 0; eeprom_ack_polls < ACK_POLL_MAX; eeprom_ack_polls++)
    {
        EepromStatus status = writeTransfer(TEST_PAGE_ADDR, 0, 0U, true);
        if(status != EEPROM_ERR_NACK)
        {
            return status;
        }
    }
    return EEPROM_ERR_WRITE_CYCLE;
}

static EepromStatus runTest(void)
{
    EepromStatus status;
    uint16_t i;

    // Previous run's page: its first byte seeds this run's pattern.
    status = readPage(TEST_PAGE_ADDR, eeprom_rx, EEPROM_PAGE_SIZE);
    if(status != EEPROM_RUNNING)
    {
        return status;
    }
    eeprom_run_count = (eeprom_rx[0] + 1U) & 0xFFU;
    for(i = 0; i < EEPROM_PAGE_SIZE; i++)
    {
        eeprom_tx[i] = (eeprom_run_count + i * 13U) & 0xFFU;
        eeprom_rx[i] = 0U;
    }

    status = writeTransfer(TEST_PAGE_ADDR, eeprom_tx, EEPROM_PAGE_SIZE, true);
    if(status != EEPROM_RUNNING)
    {
        return status;
    }
    status = waitWriteCycle();
    if(status != EEPROM_RUNNING)
    {
        return status;
    }

    status = readPage(TEST_PAGE_ADDR, eeprom_rx, EEPROM_PAGE_SIZE);
    if(status != EEPROM_RUNNING)
    {
        return status;
    }
    for(i = 0; i < EEPROM_PAGE_SIZE; i++)
    {
        if(eeprom_rx[i] != eeprom_tx[i])
        {
            eeprom_mismatch_index = i;
            return EEPROM_ERR_MISMATCH;
        }
    }
    return EEPROM_PASS;
}

void main(void)
{
    Board_init();
    Board_initLed();
    initI2c();

    eeprom_status = runTest();

    if(eeprom_status == EEPROM_PASS)
    {
        GPIO_writePin(DEVICE_GPIO_PIN_LED1, 0U);
        for(;;)
        {
        }
    }
    for(;;)
    {
        GPIO_togglePin(DEVICE_GPIO_PIN_LED1);
        // 50 ms at 200 MHz, 5 cycles per count.
        SysCtl_delay(2000000UL);
    }
}
