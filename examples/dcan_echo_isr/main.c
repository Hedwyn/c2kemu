// SPDX-License-Identifier: MIT
//
// Interrupt-driven CANA (DCAN) echo: same message objects and echo as
// dcan_echo, but each receive object raises its interrupt (RXIE) on CAN
// interrupt line 0 (INT_CANA0, PIE 9.5), together with the error interrupt
// (bus-off). The ISR handles the source INT0ID reports, then clears the global
// interrupt flag: a source still pending interrupts again. The main loop
// sleeps in IDLE.
//
// Message objects (lowest number first wins acceptance):
//  - 1: receive, standard IDs 0x100..0x1FF (ID/mask 0x100 / 0x700, IDE checked)
//  - 2..4: receive FIFO, extended IDs 0x123456xx (ID/mask 0x12345600 /
//    0x1FFFFF00, IDE checked)
//  - 5: receive, extended ID 0x18FF1234 exactly (no mask)
//  - 6: transmit, standard ID 0x7E0, answers remote frames 0x7E0 with its
//    data (the number of frames echoed so far, 4 bytes)
//  - 10: transmit, reprogrammed for each echo
//
// @date: 12.11.2026
// @author: Baptiste Pestourie
//

#include "board.h"

#define CAN_BASE      CANA_BASE
#define CAN_BIT_RATE  500000UL
// Time quanta per bit: 1 + 15 + 4.
#define CAN_BIT_TQ    20U

#define OBJ_RX_STD    1U
#define OBJ_FIFO_0    2U
#define OBJ_FIFO_1    3U
#define OBJ_FIFO_2    4U
#define OBJ_RX_EXACT  5U
#define OBJ_REMOTE    6U
#define OBJ_TX        10U

#define RX_OBJ_MASK   ((1UL << OBJ_RX_STD) | (1UL << OBJ_FIFO_0) | (1UL << OBJ_FIFO_1) | \
                       (1UL << OBJ_FIFO_2) | (1UL << OBJ_RX_EXACT))

// Counters, inspected from the debugger.
volatile uint32_t rxCount;      // frames read from the receive objects
volatile uint32_t txCount;      // echoes requested
volatile uint32_t busOffCount;  // bus-off events, recovered by leaving INIT
volatile uint32_t txErrCount;   // TEC snapshot
volatile uint32_t rxErrCount;   // REC snapshot
volatile uint32_t isrCount;     // CANA line 0 interrupts taken

// Last received frame.
volatile uint32_t lastRxId;
volatile uint16_t lastRxExtended;
volatile uint16_t lastRxLen;
uint16_t lastRxData[8];

static void CAN_setup(void)
{
    CAN_initModule(CAN_BASE);
    CAN_setBitRate(CAN_BASE, BOARD_SYSCLK_HZ, CAN_BIT_RATE, CAN_BIT_TQ);

    CAN_setupMessageObject(CAN_BASE, OBJ_RX_STD, 0x100U, CAN_MSG_FRAME_STD,
                           CAN_MSG_OBJ_TYPE_RX, 0x700U,
                           CAN_MSG_OBJ_USE_ID_FILTER | CAN_MSG_OBJ_USE_EXT_FILTER |
                           CAN_MSG_OBJ_RX_INT_ENABLE, 0U);

    // FIFO: same ID and mask, EOB on the last object only.
    CAN_setupMessageObject(CAN_BASE, OBJ_FIFO_0, 0x12345600UL, CAN_MSG_FRAME_EXT,
                           CAN_MSG_OBJ_TYPE_RX, 0x1FFFFF00UL,
                           CAN_MSG_OBJ_USE_ID_FILTER | CAN_MSG_OBJ_USE_EXT_FILTER |
                           CAN_MSG_OBJ_FIFO | CAN_MSG_OBJ_RX_INT_ENABLE, 0U);
    CAN_setupMessageObject(CAN_BASE, OBJ_FIFO_1, 0x12345600UL, CAN_MSG_FRAME_EXT,
                           CAN_MSG_OBJ_TYPE_RX, 0x1FFFFF00UL,
                           CAN_MSG_OBJ_USE_ID_FILTER | CAN_MSG_OBJ_USE_EXT_FILTER |
                           CAN_MSG_OBJ_FIFO | CAN_MSG_OBJ_RX_INT_ENABLE, 0U);
    CAN_setupMessageObject(CAN_BASE, OBJ_FIFO_2, 0x12345600UL, CAN_MSG_FRAME_EXT,
                           CAN_MSG_OBJ_TYPE_RX, 0x1FFFFF00UL,
                           CAN_MSG_OBJ_USE_ID_FILTER | CAN_MSG_OBJ_USE_EXT_FILTER |
                           CAN_MSG_OBJ_RX_INT_ENABLE, 0U);

    CAN_setupMessageObject(CAN_BASE, OBJ_RX_EXACT, 0x18FF1234UL, CAN_MSG_FRAME_EXT,
                           CAN_MSG_OBJ_TYPE_RX, 0U, CAN_MSG_OBJ_RX_INT_ENABLE, 0U);

    // Remote frame answer; its data is loaded by updateRemoteAnswer().
    CAN_setupMessageObject(CAN_BASE, OBJ_REMOTE, 0x7E0U, CAN_MSG_FRAME_STD,
                           CAN_MSG_OBJ_TYPE_RXTX_REMOTE, 0U, CAN_MSG_OBJ_NO_FLAGS, 4U);

    // Objects and error interrupts on line 0, enabled up to the PIE.
    CAN_enableInterrupt(CAN_BASE, CAN_INT_IE0 | CAN_INT_ERROR);
    CAN_enableGlobalInterrupt(CAN_BASE, CAN_GLOBAL_INT_CANINT0);

    CAN_startModule(CAN_BASE);
}

// Data of the remote frame answer: txCount, little endian.
static void updateRemoteAnswer(void)
{
    uint32_t count = txCount;

    while((HWREGH(CAN_BASE + CAN_O_IF1CMD) & CAN_IF1CMD_BUSY) != 0U)
    {
    }
    HWREG_BP(CAN_BASE + CAN_O_IF1DATA) = count;
    HWREG_BP(CAN_BASE + CAN_O_IF1CMD) = CAN_IF1CMD_DIR | CAN_IF1CMD_DATA_A | OBJ_REMOTE;
    while((HWREGH(CAN_BASE + CAN_O_IF1CMD) & CAN_IF1CMD_BUSY) != 0U)
    {
    }
}

static void echo(uint32_t id, CAN_MsgFrameType type, uint16_t len, const uint16_t *data)
{
    uint32_t idMask = (type == CAN_MSG_FRAME_EXT) ? 0x1FFFFFFFUL : 0x7FFUL;

    // The transmit object is reprogrammed once its previous frame is out.
    while((CAN_getTxRequests(CAN_BASE) & (1UL << (OBJ_TX - 1U))) != 0U)
    {
    }
    CAN_setupMessageObject(CAN_BASE, OBJ_TX, (id + 1U) & idMask, type,
                           CAN_MSG_OBJ_TYPE_TX, 0U, CAN_MSG_OBJ_NO_FLAGS, len);
    CAN_sendMessage(CAN_BASE, OBJ_TX, len, data);
}

static void pollErrors(void)
{
    uint32_t rx;
    uint32_t tx;

    CAN_getErrorCount(CAN_BASE, &rx, &tx);
    rxErrCount = rx;
    txErrCount = tx;

    // Bus-off sets INIT; clearing it starts the recovery sequence
    // (128 x 11 recessive bits).
    if((CAN_getStatus(CAN_BASE) & CAN_STATUS_BUS_OFF) != 0U &&
       (HWREGH(CAN_BASE + CAN_O_CTL) & CAN_CTL_INIT) != 0U)
    {
        busOffCount++;
        CAN_enableController(CAN_BASE);
    }
}

// Reads receive object `obj`, echoes its frame.
static void receive(uint32_t obj)
{
    uint16_t data[8];
    uint32_t id;
    CAN_MsgFrameType type;
    uint16_t len;
    uint16_t i;

    if(!CAN_readMessageWithID(CAN_BASE, obj, &type, &id, data))
    {
        return;
    }
    len = HWREGH(CAN_BASE + CAN_O_IF2MCTL) & CAN_IF2MCTL_DLC_M;
    rxCount++;
    lastRxId = id;
    lastRxExtended = (type == CAN_MSG_FRAME_EXT) ? 1U : 0U;
    lastRxLen = len;
    for(i = 0U; i < 8U; i++)
    {
        lastRxData[i] = (i < len) ? data[i] : 0U;
    }

    echo(id, type, len, data);
    txCount++;
    updateRemoteAnswer();
    GPIO_togglePin(DEVICE_GPIO_PIN_LED1);
}

static __interrupt void canLine0Isr(void)
{
    uint32_t cause = CAN_getInterruptCause(CAN_BASE);

    isrCount++;
    if(cause == CAN_INT_INT0ID_STATUS)
    {
        // Reading the status register clears the status interrupt.
        (void)CAN_getStatus(CAN_BASE);
        pollErrors();
    }
    else if(cause != 0U && ((1UL << cause) & RX_OBJ_MASK) != 0U)
    {
        receive(cause);
        CAN_clearInterruptStatus(CAN_BASE, cause);
    }

    // Another source still pending sets the global flag, and interrupts,
    // again.
    CAN_clearGlobalInterruptStatus(CAN_BASE, CAN_GLOBAL_INT_CANINT0);
    Interrupt_clearACKGroup(INTERRUPT_ACK_GROUP9);
}

void main(void)
{
    Board_init();
    Board_initLed();

    Interrupt_initModule();
    Interrupt_initVectorTable();
    Interrupt_register(INT_CANA0, &canLine0Isr);
    Interrupt_enable(INT_CANA0);

    CAN_selectClockSource(CAN_BASE, CAN_CLOCK_SOURCE_SYS);
    SysCtl_enablePeripheral(SYSCTL_PERIPH_CLK_CANA);
    GPIO_setPinConfig(DEVICE_GPIO_CFG_CANRXA);
    GPIO_setPinConfig(DEVICE_GPIO_CFG_CANTXA);

    CAN_setup();
    updateRemoteAnswer();

    EINT;

    for(;;)
    {
        asm(" IDLE");
    }
}
