// SPDX-License-Identifier: MIT
//
// SPIA and FSI TX/RX A in loopback, each driven by driverlib's polling code:
//  - SPIA sends 16-bit words through TXBUF/RXBUF (SPI_writeDataBlockingNonFIFO
//    and SPI_readDataBlockingNonFIFO), then through the 16-word FIFOs;
//  - FSITXA sends a 4-word data frame with a tag and user data to FSIRXA, the
//    receiver in internal loopback; the test polls FRAME_DONE on both sides.
// Every wait is bounded: `spi_status` and `fsi_status` are 0 when the whole
// exchange completed and the data matched, and a bit per failure otherwise.
//
// @date: 18.11.2026
// @author: Baptiste Pestourie
//

#include "board.h"
#include "fsi.h"
#include "spi.h"

#define SPI_BAUD_HZ     1000000UL
#define SPI_WORDS       8U
#define FSI_WORDS       4U
#define FSI_PRESCALE    2U
#define POLL_LIMIT      200000UL
#define FSI_TAG         FSI_FRAME_TAG3
#define FSI_USER_DATA   0x5AU

// SPI failures.
#define SPI_ERR_TIMEOUT_NONFIFO 0x1U
#define SPI_ERR_DATA_NONFIFO    0x2U
#define SPI_ERR_TIMEOUT_FIFO    0x4U
#define SPI_ERR_DATA_FIFO       0x8U
// FSI failures.
#define FSI_ERR_TX_TIMEOUT      0x1U
#define FSI_ERR_RX_TIMEOUT      0x2U
#define FSI_ERR_DATA            0x4U
#define FSI_ERR_HEADER          0x8U

volatile uint16_t spi_status = 0xFFFFU;
volatile uint16_t fsi_status = 0xFFFFU;
volatile uint16_t spi_received[SPI_WORDS];
volatile uint16_t fsi_received[FSI_WORDS];
// Set when the exchanges are over.
volatile uint16_t finished;

static const uint16_t spi_words[SPI_WORDS] =
{
    0x0001U, 0x8000U, 0xA55AU, 0x5AA5U, 0xFFFFU, 0x1234U, 0xCAFEU, 0x0000U
};

static const uint16_t fsi_words[FSI_WORDS] =
{
    0x1111U, 0x2222U, 0xABCDU, 0xFEEDU
};

static void initSpi(void)
{
    SysCtl_enablePeripheral(SYSCTL_PERIPH_CLK_SPIA);
    SPI_disableModule(SPIA_BASE);
    SPI_setConfig(SPIA_BASE, BOARD_LSPCLK_HZ, SPI_PROT_POL0PHA0,
                  SPI_MODE_CONTROLLER, SPI_BAUD_HZ, 16U);
    SPI_enableLoopback(SPIA_BASE);
    SPI_disableFIFO(SPIA_BASE);
    SPI_enableModule(SPIA_BASE);
}

static bool spiWait(uint32_t flag_set(void))
{
    return flag_set() != 0UL;
}

static uint32_t spiRxReady(void)
{
    return (HWREGH(SPIA_BASE + SPI_O_STS) & SPI_STS_INT_FLAG) != 0U;
}

static uint32_t spiRxFifoFull(void)
{
    return SPI_getRxFIFOStatus(SPIA_BASE) == SPI_FIFO_RX8;
}

static uint16_t spiNonFifo(void)
{
    uint16_t i;
    uint16_t errors = 0U;
    uint32_t guard;

    // Each word is read back before the next is sent: the driverlib calls
    // themselves poll without a bound, the guard only runs on the flag.
    for(i = 0U; i < SPI_WORDS; i++)
    {
        SPI_writeDataBlockingNonFIFO(SPIA_BASE, spi_words[i]);
        for(guard = POLL_LIMIT; guard != 0UL && !spiWait(spiRxReady); guard--)
        {
        }
        if(guard == 0UL)
        {
            return errors | SPI_ERR_TIMEOUT_NONFIFO;
        }
        spi_received[i] = SPI_readDataBlockingNonFIFO(SPIA_BASE);
        if(spi_received[i] != spi_words[i])
        {
            errors |= SPI_ERR_DATA_NONFIFO;
        }
    }
    return errors;
}

static uint16_t spiFifo(void)
{
    uint16_t i;
    uint16_t errors = 0U;
    uint32_t guard;

    SPI_enableFIFO(SPIA_BASE);
    SPI_resetTxFIFO(SPIA_BASE);
    SPI_resetRxFIFO(SPIA_BASE);
    SPI_setFIFOInterruptLevel(SPIA_BASE, SPI_FIFO_TX0, SPI_FIFO_RX8);
    for(i = 0U; i < SPI_WORDS; i++)
    {
        SPI_writeDataBlockingFIFO(SPIA_BASE, spi_words[i]);
    }
    for(guard = POLL_LIMIT; guard != 0UL && !spiWait(spiRxFifoFull); guard--)
    {
    }
    if(guard == 0UL)
    {
        return SPI_ERR_TIMEOUT_FIFO;
    }
    for(i = 0U; i < SPI_WORDS; i++)
    {
        spi_received[i] = SPI_readDataBlockingFIFO(SPIA_BASE);
        if(spi_received[i] != spi_words[i])
        {
            errors |= SPI_ERR_DATA_FIFO;
        }
    }
    return errors;
}

static uint16_t fsiExchange(void)
{
    uint16_t i;
    uint16_t errors = 0U;
    uint32_t guard;

    SysCtl_enablePeripheral(SYSCTL_PERIPH_CLK_FSITXA);
    SysCtl_enablePeripheral(SYSCTL_PERIPH_CLK_FSIRXA);
    FSI_performTxInitialization(FSITXA_BASE, FSI_PRESCALE);
    FSI_performRxInitialization(FSIRXA_BASE);
    FSI_enableRxInternalLoopback(FSIRXA_BASE);

    FSI_setTxStartMode(FSITXA_BASE, FSI_TX_START_FRAME_CTRL);
    FSI_setTxFrameType(FSITXA_BASE, FSI_FRAME_TYPE_4WORD_DATA);
    FSI_setTxFrameTag(FSITXA_BASE, FSI_TAG);
    FSI_setTxUserDefinedData(FSITXA_BASE, FSI_USER_DATA);
    FSI_setTxBufferPtr(FSITXA_BASE, 0U);
    FSI_setRxBufferPtr(FSIRXA_BASE, 0U);
    FSI_writeTxBuffer(FSITXA_BASE, fsi_words, FSI_WORDS, 0U);
    FSI_startTxTransmit(FSITXA_BASE);

    for(guard = POLL_LIMIT;
        guard != 0UL &&
        (FSI_getTxEventStatus(FSITXA_BASE) & FSI_TX_EVT_FRAME_DONE) == 0U;
        guard--)
    {
    }
    if(guard == 0UL)
    {
        errors |= FSI_ERR_TX_TIMEOUT;
    }
    for(guard = POLL_LIMIT;
        guard != 0UL &&
        (FSI_getRxEventStatus(FSIRXA_BASE) & FSI_RX_EVT_FRAME_DONE) == 0U;
        guard--)
    {
    }
    if(guard == 0UL)
    {
        return errors | FSI_ERR_RX_TIMEOUT;
    }

    if((FSI_getRxEventStatus(FSIRXA_BASE) & FSI_RX_EVT_DATA_FRAME) == 0U ||
       FSI_getRxFrameType(FSIRXA_BASE) != FSI_FRAME_TYPE_4WORD_DATA ||
       FSI_getRxFrameTag(FSIRXA_BASE) != FSI_TAG ||
       FSI_getRxUserDefinedData(FSIRXA_BASE) != FSI_USER_DATA)
    {
        errors |= FSI_ERR_HEADER;
    }
    FSI_readRxBuffer(FSIRXA_BASE, (uint16_t *)fsi_received, FSI_WORDS, 0U);
    for(i = 0U; i < FSI_WORDS; i++)
    {
        if(fsi_received[i] != fsi_words[i])
        {
            errors |= FSI_ERR_DATA;
        }
    }
    FSI_clearTxEvents(FSITXA_BASE, FSI_TX_EVT_FRAME_DONE);
    FSI_clearRxEvents(FSIRXA_BASE, FSI_RX_EVTMASK);
    return errors;
}

void main(void)
{
    Board_init();
    Board_initLed();

    initSpi();
    spi_status = spiNonFifo();
    spi_status |= spiFifo();
    fsi_status = fsiExchange();
    finished = 1U;

    for(;;)
    {
        asm(" IDLE");
    }
}
