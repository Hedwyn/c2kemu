// SPDX-License-Identifier: MIT
//
// Interrupt-driven variant of i2c_eeprom: same test against a 24xx serial
// EEPROM (address 0x50, 16-bit word address, 64-byte pages), with the data
// moved by FIFO interrupts instead of status polling.
//
// - I2CINT2 (FIFO, PIE 8.2): the TX FIFO interrupt refills the transmit FIFO,
//   the RX FIFO interrupt drains the receive FIFO.
// - I2CINT1 (basic, PIE 8.1): NACK aborts the transfer with a stop, stop
//   condition (SCD) or register-access-ready (ARDY) ends it.
// The main code starts each transfer, then sleeps in IDLE until the ISRs
// report it done.
//
// LED4: steady on = pass, fast blink (10 Hz) = failure (see eeprom_status).
//
// @date: 12.11.2026
// @author: Baptiste Pestourie
//

#include "board.h"

#define EEPROM_ADDR       0x50U
#define EEPROM_PAGE_SIZE  64U
#define TEST_PAGE_ADDR    0x0100U   // Page-aligned word address.
#define I2C_BITRATE_HZ    100000UL
#define FIFO_DEPTH        16U
// Ack-polling attempts during the internal write cycle (each attempt is an
// address-only transaction of ~0.3 ms, tWC is 5 ms max).
#define ACK_POLL_MAX      200U

typedef enum
{
    EEPROM_RUNNING = 0,
    EEPROM_PASS,
    EEPROM_ERR_NACK,       // No device at EEPROM_ADDR (or write-protected NACK).
    EEPROM_ERR_TIMEOUT,    // Unused: kept for the status codes of i2c_eeprom.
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
// Interrupts taken, per line.
volatile uint32_t i2c_basic_isr_count;
volatile uint32_t i2c_fifo_isr_count;

// Transfer in progress, shared with the ISRs.
static uint16_t tx_buf[2U + EEPROM_PAGE_SIZE];
static uint16_t tx_len;
static volatile uint16_t tx_index;
static uint16_t *rx_buf;
static volatile uint16_t rx_left;
static volatile bool xfer_done;
static volatile bool xfer_nack;

// Queues bytes from tx_buf while the TX FIFO has room; the TX FIFO interrupt
// is only enabled while bytes are left.
static void fillTxFifo(void)
{
    while(tx_index < tx_len &&
          I2C_getTxFIFOStatus(I2CA_BASE) < I2C_FIFO_TX16)
    {
        I2C_putData(I2CA_BASE, tx_buf[tx_index]);
        tx_index++;
    }
    if(tx_index >= tx_len)
    {
        I2C_disableInterrupt(I2CA_BASE, I2C_INT_TXFF);
    }
}

// RX FIFO interrupt level: the bytes still expected, at most a full FIFO.
static void setRxLevel(void)
{
    uint16_t level = rx_left < FIFO_DEPTH ? rx_left : FIFO_DEPTH;
    I2C_setFIFOInterruptLevel(I2CA_BASE, I2C_FIFO_TXEMPTY,
                              (I2C_RxFIFOLevel)level);
}

static __interrupt void i2cFifoIsr(void)
{
    i2c_fifo_isr_count++;
    if((I2C_getInterruptStatus(I2CA_BASE) & I2C_INT_RXFF) != 0U)
    {
        uint16_t n = (uint16_t)I2C_getRxFIFOStatus(I2CA_BASE);
        while(n-- > 0U && rx_left > 0U)
        {
            *rx_buf++ = I2C_getData(I2CA_BASE);
            rx_left--;
        }
        if(rx_left > 0U)
        {
            setRxLevel();
        }
        else
        {
            I2C_disableInterrupt(I2CA_BASE, I2C_INT_RXFF);
        }
        I2C_clearInterruptStatus(I2CA_BASE, I2C_INT_RXFF);
    }
    if((HWREGH(I2CA_BASE + I2C_O_FFTX) & I2C_FFTX_TXFFIENA) != 0U)
    {
        fillTxFifo();
        I2C_clearInterruptStatus(I2CA_BASE, I2C_INT_TXFF);
    }
    Interrupt_clearACKGroup(INTERRUPT_ACK_GROUP8);
}

static __interrupt void i2cBasicIsr(void)
{
    i2c_basic_isr_count++;
    switch(I2C_getInterruptSource(I2CA_BASE))
    {
        case I2C_INTSRC_NO_ACK:
            // Flag cleared by the source read. The stop ends the transfer
            // (SCD), if it was not already requested.
            xfer_nack = true;
            I2C_sendStopCondition(I2CA_BASE);
            break;
        case I2C_INTSRC_STOP_CONDITION:
            xfer_done = true;
            break;
        case I2C_INTSRC_REG_ACCESS_RDY:
            I2C_clearStatus(I2CA_BASE, I2C_STS_REG_ACCESS_RDY);
            xfer_done = true;
            break;
        default:
            break;
    }
    Interrupt_clearACKGroup(INTERRUPT_ACK_GROUP8);
}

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
    I2C_enableFIFO(I2CA_BASE);
    I2C_setTargetAddress(I2CA_BASE, EEPROM_ADDR);
    I2C_enableInterrupt(I2CA_BASE, I2C_INT_NO_ACK | I2C_INT_STOP_CONDITION |
                                   I2C_INT_REG_ACCESS_RDY);
    I2C_enableModule(I2CA_BASE);

    Interrupt_register(INT_I2CA, &i2cBasicIsr);
    Interrupt_register(INT_I2CA_FIFO, &i2cFifoIsr);
    Interrupt_enable(INT_I2CA);
    Interrupt_enable(INT_I2CA_FIFO);
}

// Sleeps until the ISRs end the transfer. Interrupts are masked around the
// check so that an end reported just before IDLE still wakes it: IDLE returns
// on any pending enabled interrupt, then EINT lets the ISR run.
static EepromStatus waitTransfer(void)
{
    DINT;
    while(!xfer_done)
    {
        asm(" IDLE");
        EINT;
        asm(" NOP");
        DINT;
    }
    EINT;
    return xfer_nack ? EEPROM_ERR_NACK : EEPROM_RUNNING;
}

static void beginTransfer(void)
{
    xfer_done = false;
    xfer_nack = false;
}

// Sends the 16-bit word address then `count` data bytes. With `stop`, the
// transaction ends with STOP (page write, ack poll); without, it ends with
// ARDY so that a repeated START can follow (random read).
static EepromStatus writeTransfer(uint16_t word_addr, const uint16_t *data,
                                  uint16_t count, bool stop)
{
    uint16_t i;

    while(I2C_isBusBusy(I2CA_BASE))
    {
    }
    tx_buf[0] = word_addr >> 8;
    tx_buf[1] = word_addr & 0xFFU;
    for(i = 0; i < count; i++)
    {
        tx_buf[2U + i] = data[i] & 0xFFU;
    }
    tx_len = count + 2U;
    tx_index = 0U;
    beginTransfer();

    // Bytes left in the TX FIFO by a NACKed transfer are dropped.
    HWREGH(I2CA_BASE + I2C_O_FFTX) &= ~I2C_FFTX_TXFFRST;
    HWREGH(I2CA_BASE + I2C_O_FFTX) |= I2C_FFTX_TXFFRST;

    I2C_setDataCount(I2CA_BASE, tx_len);
    I2C_setConfig(I2CA_BASE, I2C_CONTROLLER_SEND_MODE);
    fillTxFifo();
    if(tx_index < tx_len)
    {
        I2C_clearInterruptStatus(I2CA_BASE, I2C_INT_TXFF);
        I2C_enableInterrupt(I2CA_BASE, I2C_INT_TXFF);
    }
    I2C_sendStartCondition(I2CA_BASE);
    if(stop)
    {
        I2C_sendStopCondition(I2CA_BASE);
    }
    return waitTransfer();
}

// Random-address read: address write, repeated START, `count` bytes, STOP.
static EepromStatus readPage(uint16_t word_addr, uint16_t *data, uint16_t count)
{
    EepromStatus status = writeTransfer(word_addr, 0, 0U, false);
    if(status != EEPROM_RUNNING)
    {
        return status;
    }

    rx_buf = data;
    rx_left = count;
    beginTransfer();
    setRxLevel();
    I2C_clearInterruptStatus(I2CA_BASE, I2C_INT_RXFF);
    I2C_enableInterrupt(I2CA_BASE, I2C_INT_RXFF);

    I2C_setDataCount(I2CA_BASE, count);
    I2C_setConfig(I2CA_BASE, I2C_CONTROLLER_RECEIVE_MODE);
    I2C_sendStartCondition(I2CA_BASE);
    I2C_sendStopCondition(I2CA_BASE);
    status = waitTransfer();
    I2C_disableInterrupt(I2CA_BASE, I2C_INT_RXFF);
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

    Interrupt_initModule();
    Interrupt_initVectorTable();
    initI2c();
    EINT;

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
        SysCtl_delay(BOARD_DELAY_COUNTS_PER_MS * 50UL);
    }
}
