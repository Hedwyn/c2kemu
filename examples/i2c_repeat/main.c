// SPDX-License-Identifier: MIT
//
// Polled I2C controller in repeat mode (MDR.RM = 1) against a 24xx serial
// EEPROM (7-bit address 0x50, 16-bit word address, 64-byte pages), as many
// drivers use it: the transmit count is not programmed, the firmware feeds DXR
// on XRDY and ends the transaction with STP.
//
//   * address-then-data write: STT with no data written yet, poll ARDY for the
//     address phase, feed DXR on XRDY, poll XSMT (all sent), STP, poll SCD.
//   * write-then-restart read: word address written the same way, then TRX
//     cleared and STT again (repeated START); STP is set once the next to last
//     byte is read, so that the last byte is NACKed.
//   * ACK polling: address-only write in repeat mode until the part ACKs,
//     which ends its internal write cycle.
//
// Every wait is bounded by a poll loop whose length is derived from the bit
// time (expected bits on the wire plus a margin), as a loop-counted delay
// would be; the module is reset when one expires. The sequences run back to
// back at 100 kHz, then at 400 kHz.
//
// I2CA, FIFO off, no interrupts. Result in `repeat_status` (1 = pass);
// LED steady on = pass, fast blink = failure.
//
// @date: 24.11.2026
// @author: Baptiste Pestourie
//

#include "board.h"

#define EEPROM_ADDR        0x50U
#define PAGE_ADDR          0x0100U   // Page-aligned word address.
#define BYTE_ADDR          0x0200U
#define TRANSFER_BYTES     16U
#define ROUNDS_PER_RATE    3U
#define RATE_COUNT         2U
#define ACK_POLL_MAX       800U

// SYSCLK cycles of one iteration of the poll loop (status read, test, count).
#define POLL_CYCLES        24UL
// Bit times added to the expected duration of an event.
#define MARGIN_BITS        4UL

typedef enum
{
    REPEAT_RUNNING = 0,
    REPEAT_PASS,
    REPEAT_ERR_NACK,         // No device at EEPROM_ADDR.
    REPEAT_ERR_TIMEOUT,      // Bus event did not happen in time.
    REPEAT_ERR_WRITE_CYCLE,  // Device kept NACKing after a write.
    REPEAT_ERR_MISMATCH,     // Read-back differs from what was written.
} RepeatStatus;

// Results, for inspection from the debugger.
volatile RepeatStatus repeat_status = REPEAT_RUNNING;
uint16_t repeat_rounds_done;        // Rounds completed, both rates.
uint16_t repeat_ack_polls;          // NACKed ACK polls, all rounds.
uint16_t repeat_worst_percent;      // Longest wait, in % of its timeout.
uint16_t repeat_mismatch_index;     // First differing byte, if any.
uint16_t repeat_tx[TRANSFER_BYTES];
uint16_t repeat_rx[TRANSFER_BYTES];

static uint32_t bit_cycles;         // SYSCLK cycles per SCL period.

static const uint32_t bit_rates[RATE_COUNT] = { 100000UL, 400000UL };

static void initI2c(uint32_t bit_rate)
{
    I2C_disableModule(I2CA_BASE);
    I2C_initController(I2CA_BASE, BOARD_SYSCLK_HZ, bit_rate, I2C_DUTYCYCLE_50);
    I2C_setBitCount(I2CA_BASE, I2C_BITCOUNT_8);
    I2C_setAddressMode(I2CA_BASE, I2C_ADDR_MODE_7BITS);
    I2C_setEmulationMode(I2CA_BASE, I2C_EMULATION_FREE_RUN);
    I2C_disableFIFO(I2CA_BASE);
    I2C_setTargetAddress(I2CA_BASE, EEPROM_ADDR);
    I2C_enableModule(I2CA_BASE);
    bit_cycles = BOARD_SYSCLK_HZ / bit_rate;
}

static void initPins(void)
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
}

// Waits until (STR & mask) == value, for the `bits` bit times the event is
// expected to take, plus a margin. A NACK ends the wait early.
static RepeatStatus waitFor(uint16_t mask, uint16_t value, uint32_t bits)
{
    uint32_t budget = ((bits + MARGIN_BITS) * bit_cycles) / POLL_CYCLES;
    uint32_t polls;
    for(polls = 0; polls < budget; polls++)
    {
        uint16_t status = I2C_getStatus(I2CA_BASE);
        if((status & I2C_STS_NO_ACK) != 0U)
        {
            return REPEAT_ERR_NACK;
        }
        if((status & mask) == value)
        {
            uint32_t percent = (polls * 100UL) / budget;
            if(percent > repeat_worst_percent)
            {
                repeat_worst_percent = (uint16_t)percent;
            }
            return REPEAT_RUNNING;
        }
    }
    return REPEAT_ERR_TIMEOUT;
}

static RepeatStatus waitSet(uint16_t flag, uint32_t bits)
{
    return waitFor(flag, flag, bits);
}

// Ends the transaction after a NACK or a timeout: STOP if the module still
// drives the bus, then the flags are cleared. A timeout also resets the
// module, as a driver recovering from a stuck bus would.
static void abortTransfer(RepeatStatus cause)
{
    if(cause == REPEAT_ERR_TIMEOUT)
    {
        I2C_disableModule(I2CA_BASE);
        I2C_enableModule(I2CA_BASE);
    }
    else
    {
        I2C_sendStopCondition(I2CA_BASE);
        (void)waitFor(I2C_STS_STOP_CONDITION, I2C_STS_STOP_CONDITION, 20U);
    }
    I2C_clearStatus(I2CA_BASE, I2C_STS_NO_ACK | I2C_STS_STOP_CONDITION |
                               I2C_STS_REG_ACCESS_RDY);
}

// STOP, then waits for it to go out.
static RepeatStatus stopTransfer(uint32_t bits)
{
    RepeatStatus status;
    I2C_sendStopCondition(I2CA_BASE);
    status = waitSet(I2C_STS_STOP_CONDITION, bits);
    I2C_clearStatus(I2CA_BASE, I2C_STS_STOP_CONDITION);
    return status;
}

// START in repeat mode with `mode` (send or receive) and waits for the
// address phase to end: ARDY.
static RepeatStatus startTransfer(uint16_t mode)
{
    RepeatStatus status = waitFor(I2C_STS_BUS_BUSY, 0U, 2U);
    if(status != REPEAT_RUNNING)
    {
        return status;
    }
    I2C_clearStatus(I2CA_BASE, I2C_STS_REG_ACCESS_RDY | I2C_STS_STOP_CONDITION);
    I2C_setConfig(I2CA_BASE, mode | I2C_REPEAT_MODE);
    I2C_sendStartCondition(I2CA_BASE);
    status = waitSet(I2C_STS_REG_ACCESS_RDY, 10U);
    I2C_clearStatus(I2CA_BASE, I2C_STS_REG_ACCESS_RDY);
    return status;
}

// Feeds `count` bytes to DXR on XRDY, then waits for them to be out (XSMT).
static RepeatStatus sendBytes(const uint16_t *data, uint16_t count)
{
    RepeatStatus status = REPEAT_RUNNING;
    uint16_t i;
    for(i = 0; i < count && status == REPEAT_RUNNING; i++)
    {
        status = waitSet(I2C_STS_TX_DATA_RDY, 9U);
        if(status == REPEAT_RUNNING)
        {
            I2C_putData(I2CA_BASE, data[i] & 0xFFU);
        }
    }
    if(status == REPEAT_RUNNING)
    {
        // One byte in the shift register, one waiting in DXR.
        status = waitFor(I2C_STS_TX_EMPTY, 0U, 18U);
    }
    return status;
}

// Address-then-data write: word address and `count` data bytes in one
// transaction.
static RepeatStatus writeTransfer(uint16_t word_addr, const uint16_t *data,
                                  uint16_t count)
{
    uint16_t head[2];
    RepeatStatus status = startTransfer(I2C_CONTROLLER_SEND_MODE);
    head[0] = word_addr >> 8;
    head[1] = word_addr & 0xFFU;
    if(status == REPEAT_RUNNING)
    {
        status = sendBytes(head, 2U);
    }
    if(status == REPEAT_RUNNING)
    {
        status = sendBytes(data, count);
    }
    if(status == REPEAT_RUNNING)
    {
        // The stop waits for the byte in flight.
        status = stopTransfer(20U);
    }
    if(status != REPEAT_RUNNING)
    {
        abortTransfer(status);
    }
    return status;
}

// Write-then-restart read: word address write, repeated START, `count`
// bytes. STP goes in once the next to last byte is read (right after the
// START for a single byte), which makes the last byte a NACKed one.
static RepeatStatus readTransfer(uint16_t word_addr, uint16_t *data, uint16_t count)
{
    uint16_t head[2];
    RepeatStatus status = startTransfer(I2C_CONTROLLER_SEND_MODE);
    uint16_t i;
    head[0] = word_addr >> 8;
    head[1] = word_addr & 0xFFU;
    if(status == REPEAT_RUNNING)
    {
        status = sendBytes(head, 2U);
    }
    if(status == REPEAT_RUNNING)
    {
        I2C_clearStatus(I2CA_BASE, I2C_STS_REG_ACCESS_RDY);
        I2C_setConfig(I2CA_BASE, I2C_CONTROLLER_RECEIVE_MODE | I2C_REPEAT_MODE);
        I2C_sendStartCondition(I2CA_BASE);
        if(count == 1U)
        {
            I2C_sendStopCondition(I2CA_BASE);
        }
    }
    for(i = 0; i < count && status == REPEAT_RUNNING; i++)
    {
        // The first byte follows the address phase.
        status = waitSet(I2C_STS_RX_DATA_RDY, (i == 0U) ? 19U : 9U);
        if(status == REPEAT_RUNNING)
        {
            data[i] = I2C_getData(I2CA_BASE);
            if(i + 2U == count)
            {
                I2C_sendStopCondition(I2CA_BASE);
            }
        }
    }
    if(status == REPEAT_RUNNING)
    {
        status = waitSet(I2C_STS_STOP_CONDITION, 10U);
        I2C_clearStatus(I2CA_BASE, I2C_STS_STOP_CONDITION);
    }
    if(status != REPEAT_RUNNING)
    {
        abortTransfer(status);
    }
    return status;
}

// ACK polling: address-only write until the part ACKs. The part NACKs its
// address during the internal write cycle; an ACKed address-only write starts
// no new cycle.
static RepeatStatus waitWriteCycle(void)
{
    uint16_t attempt;
    for(attempt = 0; attempt < ACK_POLL_MAX; attempt++)
    {
        RepeatStatus status = startTransfer(I2C_CONTROLLER_SEND_MODE);
        if(status == REPEAT_RUNNING)
        {
            return stopTransfer(2U);
        }
        abortTransfer(status);
        if(status != REPEAT_ERR_NACK)
        {
            return status;
        }
        repeat_ack_polls++;
    }
    return REPEAT_ERR_WRITE_CYCLE;
}

static RepeatStatus checkData(const uint16_t *expected, uint16_t count)
{
    uint16_t i;
    for(i = 0; i < count; i++)
    {
        if(repeat_rx[i] != expected[i])
        {
            repeat_mismatch_index = i;
            return REPEAT_ERR_MISMATCH;
        }
    }
    return REPEAT_RUNNING;
}

// One round: single byte write and read, page write and read, each write
// followed by ACK polling.
static RepeatStatus runRound(uint16_t seed)
{
    RepeatStatus status;
    uint16_t i;

    for(i = 0; i < TRANSFER_BYTES; i++)
    {
        repeat_tx[i] = (seed + i * 13U) & 0xFFU;
        repeat_rx[i] = 0U;
    }

    status = writeTransfer(BYTE_ADDR, &repeat_tx[0], 1U);
    if(status == REPEAT_RUNNING)
    {
        status = waitWriteCycle();
    }
    if(status == REPEAT_RUNNING)
    {
        status = readTransfer(BYTE_ADDR, repeat_rx, 1U);
    }
    if(status == REPEAT_RUNNING)
    {
        status = checkData(repeat_tx, 1U);
    }

    if(status == REPEAT_RUNNING)
    {
        status = writeTransfer(PAGE_ADDR, repeat_tx, TRANSFER_BYTES);
    }
    if(status == REPEAT_RUNNING)
    {
        status = waitWriteCycle();
    }
    if(status == REPEAT_RUNNING)
    {
        status = readTransfer(PAGE_ADDR, repeat_rx, TRANSFER_BYTES);
    }
    if(status == REPEAT_RUNNING)
    {
        status = checkData(repeat_tx, TRANSFER_BYTES);
    }
    return status;
}

static RepeatStatus runTest(void)
{
    uint16_t rate;
    uint16_t round;
    for(rate = 0; rate < RATE_COUNT; rate++)
    {
        initI2c(bit_rates[rate]);
        for(round = 0; round < ROUNDS_PER_RATE; round++)
        {
            RepeatStatus status = runRound(1U + rate * 50U + round * 7U);
            if(status != REPEAT_RUNNING)
            {
                return status;
            }
            repeat_rounds_done++;
        }
    }
    return REPEAT_PASS;
}

void main(void)
{
    Board_init();
    Board_initLed();
    initPins();

    repeat_status = runTest();

    if(repeat_status == REPEAT_PASS)
    {
        GPIO_writePin(DEVICE_GPIO_PIN_LED1, 0U);
        for(;;)
        {
        }
    }
    for(;;)
    {
        GPIO_togglePin(DEVICE_GPIO_PIN_LED1);
        SysCtl_delay(BOARD_DELAY_COUNTS_PER_MS * 50UL);
    }
}
