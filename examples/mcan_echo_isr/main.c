// SPDX-License-Identifier: MIT
//
// Interrupt-driven MCANA echo: same controller setup and echo as mcan_echo,
// but frames are read from RX FIFO 0 by the ISR of MCAN interrupt line 1
// (INT_MCANA_1, PIE channel 9.10), raised by a new message in RX FIFO 0
// (RF0N), a lost message (RF0L) or bus-off (BO). The main loop sleeps in IDLE.
//
// Accepted IDs:
//  - filter 0, range: 0x12345600..0x123456FF
//  - filter 1, classic ID/mask: 0x18FF0000 / 0x1FFF0000 (0x18FFxxxx)
//
// @date: 12.11.2026
// @author: Baptiste Pestourie
//

#include <string.h>
#include "board.h"

#define MCAN_BASE MCANA_DRIVER_BASE

// Message RAM layout, byte offsets from the start of the message RAM. Classic
// CAN elements: 8-byte payload, 2 header words + 2 data words = 16 bytes.
#define ELEM_BYTES           16U
#define EXT_FILTER_NUM       2U
#define RX_FIFO0_NUM         8U
#define TX_FIFO_NUM          8U
#define EXT_FILTER_START     0x0U
#define RX_FIFO0_START       (EXT_FILTER_START + EXT_FILTER_NUM * MCANSS_EXT_ID_FILTER_SIZE_WORDS * 4U)
#define TX_BUF_START         (RX_FIFO0_START + RX_FIFO0_NUM * ELEM_BYTES)

#define EXT_ID_MASK          0x1FFFFFFFUL

// M_CAN filter element encodings.
#define EFT_RANGE            0U    // EFID1 <= ID <= EFID2
#define EFT_CLASSIC          2U    // ID & EFID2 == EFID1
#define EFEC_RX_FIFO0        1U
#define GFC_REJECT           2U

// Counters, inspected from the debugger.
volatile uint32_t rxCount;      // frames read from RX FIFO 0
volatile uint32_t txCount;      // echoes queued in the TX FIFO
volatile uint32_t txDropped;    // echoes lost because the TX FIFO was full
volatile uint32_t rxLost;       // RX FIFO 0 overflow events (RF0L)
volatile uint32_t busOffCount;  // bus-off events, recovered by leaving INIT
volatile uint32_t txErrCount;   // ECR.TEC snapshot
volatile uint32_t rxErrCount;   // ECR.REC snapshot
volatile uint32_t isrCount;     // MCAN line 1 interrupts taken

// Last received frame.
MCAN_RxBufElement lastRx;

static MCAN_TxBufElement txElem;

static void MCAN_setup(void)
{
    MCAN_InitParams initParams;
    MCAN_ConfigParams configParams;
    MCAN_MsgRAMConfigParams ramParams;
    MCAN_BitTimingParams bitTimes;
    MCAN_ExtMsgIDFilterElement filter;

    memset(&initParams, 0, sizeof(initParams));
    memset(&configParams, 0, sizeof(configParams));
    memset(&ramParams, 0, sizeof(ramParams));
    memset(&bitTimes, 0, sizeof(bitTimes));

    // Classic CAN, automatic retransmission on, no FD / BRS.
    initParams.wdcPreload = 0xFFU;

    // Internal timestamp counter, one tick per 16 bit times. Non-matching
    // frames and all remote frames rejected.
    configParams.tsPrescalar = 0xFU;
    configParams.tsSelect = 1U;
    configParams.timeoutSelect = MCAN_TIMEOUT_SELECT_CONT;
    configParams.timeoutPreload = 0xFFFFU;
    configParams.filterConfig.anfs = GFC_REJECT;
    configParams.filterConfig.anfe = GFC_REJECT;
    configParams.filterConfig.rrfs = 1U;
    configParams.filterConfig.rrfe = 1U;

    ramParams.flesa = EXT_FILTER_START;
    ramParams.lse = EXT_FILTER_NUM;
    ramParams.rxFIFO0startAddr = RX_FIFO0_START;
    ramParams.rxFIFO0size = RX_FIFO0_NUM;
    ramParams.rxFIFO0waterMark = 0U;
    ramParams.rxFIFO0OpMode = 0U;                       // blocking
    ramParams.rxFIFO0ElemSize = MCAN_ELEM_SIZE_8BYTES;
    ramParams.txStartAddr = TX_BUF_START;
    ramParams.txBufNum = 0U;                            // FIFO only
    ramParams.txFIFOSize = TX_FIFO_NUM;
    ramParams.txBufMode = 0U;                           // FIFO, not queue
    ramParams.txBufElemSize = MCAN_ELEM_SIZE_8BYTES;

    // MCAN clock 40 MHz: bit = 4 * (1 + 15 + 4) clocks = 500 kbit/s, sample
    // point at 80 %. Fields hold the value minus one.
    bitTimes.nomRatePrescalar = 3U;
    bitTimes.nomTimeSeg1 = 14U;
    bitTimes.nomTimeSeg2 = 3U;
    bitTimes.nomSynchJumpWidth = 3U;

    while(MCAN_isMemInitDone(MCAN_BASE) == 0U)
    {
    }

    MCAN_setOpMode(MCAN_BASE, MCAN_OPERATION_MODE_SW_INIT);
    while(MCAN_getOpMode(MCAN_BASE) != MCAN_OPERATION_MODE_SW_INIT)
    {
    }

    MCAN_init(MCAN_BASE, &initParams);
    MCAN_config(MCAN_BASE, &configParams);
    MCAN_setBitTime(MCAN_BASE, &bitTimes);
    MCAN_msgRAMConfig(MCAN_BASE, &ramParams);
    MCAN_setExtIDAndMask(MCAN_BASE, EXT_ID_MASK);

    filter.eft = EFT_RANGE;
    filter.efec = EFEC_RX_FIFO0;
    filter.efid1 = 0x12345600UL;
    filter.efid2 = 0x123456FFUL;
    MCAN_addExtMsgIDFilter(MCAN_BASE, 0U, &filter);

    filter.eft = EFT_CLASSIC;
    filter.efec = EFEC_RX_FIFO0;
    filter.efid1 = 0x18FF0000UL;
    filter.efid2 = 0x1FFF0000UL;
    MCAN_addExtMsgIDFilter(MCAN_BASE, 1U, &filter);

    // RF0N, RF0L and BO on interrupt line 1.
    MCAN_enableIntr(MCAN_BASE, MCAN_INTR_SRC_RX_FIFO0_NEW_MSG |
                    MCAN_INTR_SRC_RX_FIFO0_MSG_LOST |
                    MCAN_INTR_SRC_BUS_OFF_STATUS, 1U);
    MCAN_selectIntrLine(MCAN_BASE, MCAN_INTR_MASK_ALL, MCAN_INTR_LINE_NUM_1);
    MCAN_enableIntrLine(MCAN_BASE, MCAN_INTR_LINE_NUM_1, 1U);

    MCAN_setOpMode(MCAN_BASE, MCAN_OPERATION_MODE_NORMAL);
    while(MCAN_getOpMode(MCAN_BASE) != MCAN_OPERATION_MODE_NORMAL)
    {
    }
}

// Queues `rx` back with ID + 1. Returns false when the TX FIFO is full.
static bool echo(const MCAN_RxBufElement *rx)
{
    MCAN_TxFIFOStatus txStatus;
    uint16_t i;

    MCAN_getTxFIFOQueStatus(MCAN_BASE, &txStatus);
    if(txStatus.fifoFull != 0U)
    {
        return false;
    }

    txElem.id = (rx->id + 1U) & EXT_ID_MASK;
    txElem.xtd = 1U;
    txElem.dlc = rx->dlc;
    for(i = 0U; i < 8U; i++)
    {
        txElem.data[i] = rx->data[i];
    }

    // Written at the FIFO put index, then requested at that same index.
    MCAN_writeMsgRam(MCAN_BASE, MCAN_MEM_TYPE_FIFO, 0U, &txElem);
    MCAN_txBufAddReq(MCAN_BASE, txStatus.putIdx);
    return true;
}

static void readErrors(void)
{
    MCAN_ErrCntStatus errCnt;
    MCAN_ProtocolStatus protStatus;

    MCAN_getErrCounters(MCAN_BASE, &errCnt);
    txErrCount = errCnt.transErrLogCnt;
    rxErrCount = errCnt.recErrCnt;

    // Bus-off sets CCCR.INIT; clearing it starts the recovery sequence
    // (128 x 11 recessive bits).
    MCAN_getProtocolStatus(MCAN_BASE, &protStatus);
    if(protStatus.busOffStatus != 0U &&
       MCAN_getOpMode(MCAN_BASE) == MCAN_OPERATION_MODE_SW_INIT)
    {
        busOffCount++;
        MCAN_setOpMode(MCAN_BASE, MCAN_OPERATION_MODE_NORMAL);
    }
}

static __interrupt void mcanLine1Isr(void)
{
    MCAN_RxFIFOStatus rxStatus;
    uint32_t status = MCAN_getIntrStatus(MCAN_BASE);

    isrCount++;
    // Flags cleared first: a frame received while draining sets RF0N again
    // and the EOI below raises the interrupt once more.
    MCAN_clearIntrStatus(MCAN_BASE, status);

    if((status & MCAN_INTR_SRC_RX_FIFO0_MSG_LOST) != 0U)
    {
        rxLost++;
    }
    if((status & MCAN_INTR_SRC_BUS_OFF_STATUS) != 0U)
    {
        readErrors();
    }

    rxStatus.num = MCAN_RX_FIFO_NUM_0;
    MCAN_getRxFIFOStatus(MCAN_BASE, &rxStatus);
    while(rxStatus.fillLvl != 0U)
    {
        MCAN_readMsgRam(MCAN_BASE, MCAN_MEM_TYPE_FIFO, 0U,
                        MCAN_RX_FIFO_NUM_0, &lastRx);
        MCAN_writeRxFIFOAck(MCAN_BASE, MCAN_RX_FIFO_NUM_0, rxStatus.getIdx);
        rxCount++;

        if(echo(&lastRx))
        {
            txCount++;
            GPIO_togglePin(DEVICE_GPIO_PIN_LED1);
        }
        else
        {
            txDropped++;
        }
        MCAN_getRxFIFOStatus(MCAN_BASE, &rxStatus);
    }

    // End of interrupt for line 1, then PIE group 9.
    MCAN_clearInterrupt(MCAN_BASE, 0x2U);
    Interrupt_clearACKGroup(INTERRUPT_ACK_GROUP9);
}

void main(void)
{
    Board_init();
    Board_initLed();

    Interrupt_initModule();
    Interrupt_initVectorTable();
    Interrupt_register(INT_MCANA_1, &mcanLine1Isr);
    Interrupt_enable(INT_MCANA_1);

    // MCAN bit clock: SYSCLK (200 MHz) / 5 = 40 MHz.
    MCAN_selectClockSource(MCAN_BASE, MCAN_CLOCK_SOURCE_SYS);
    SysCtl_setMCANClk(SYSCTL_MCANA, SYSCTL_MCANCLK_DIV_5);
    SysCtl_enablePeripheral(SYSCTL_PERIPH_CLK_MCANA);

    // GPIO4/5 to the on-board TCAN332 transceiver (switch S4 down).
    GPIO_setPinConfig(DEVICE_GPIO_CFG_MCANRXA);
    GPIO_setPinConfig(DEVICE_GPIO_CFG_MCANTXA);

    MCAN_setup();

    EINT;

    for(;;)
    {
        asm(" IDLE");
    }
}
