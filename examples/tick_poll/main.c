// SPDX-License-Identifier: MIT
//
// Hot loop of a polled CAN gateway firmware: CPU Timer2 free-runs, the main
// loop extends its 32-bit count to 64-bit ticks, converts them to
// milliseconds with 64-bit division (RTS `__c28xabi_divull` / `modull`) and
// polls the MCANA RX FIFO 0 status. Received frames are acknowledged and
// counted. MCANA is set up at 500 kbit/s, extended IDs, no interrupts.
//
// @date: 06.11.2026
// @author: Baptiste Pestourie
//

#include <string.h>
#include "board.h"

#define MCAN_BASE        MCANA_DRIVER_BASE
#define TICKS_PER_MS     (BOARD_SYSCLK_HZ / 1000ULL)
#define STATUS_PERIOD_MS 1000ULL

#define ELEM_BYTES       16U
#define RX_FIFO0_NUM     8U
#define GFC_ACCEPT_FIFO0 0U

// Counters, inspected from the debugger.
volatile uint32_t rxCount;       // frames acknowledged from RX FIFO 0
volatile uint32_t rxLost;        // RX FIFO 0 overflow events
volatile uint32_t statusCount;   // status periods elapsed
volatile uint64_t uptimeMs;      // milliseconds since the timer started

static uint32_t lastTimer;
static uint64_t ticks64;

static void initTimer2(void)
{
    CPUTimer_selectClockSource(CPUTIMER2_BASE, CPUTIMER_CLOCK_SOURCE_SYS,
                               CPUTIMER_CLOCK_PRESCALER_1);
    CPUTimer_stopTimer(CPUTIMER2_BASE);
    CPUTimer_setPeriod(CPUTIMER2_BASE, 0xFFFFFFFFUL);
    CPUTimer_setPreScaler(CPUTIMER2_BASE, 0U);
    CPUTimer_reloadTimerCounter(CPUTIMER2_BASE);
    CPUTimer_setEmulationMode(CPUTIMER2_BASE,
                              CPUTIMER_EMULATIONMODE_STOPAFTERNEXTDECREMENT);
    CPUTimer_clearOverflowFlag(CPUTIMER2_BASE);
    CPUTimer_startTimer(CPUTIMER2_BASE);
    lastTimer = CPUTimer_getTimerCount(CPUTIMER2_BASE);
}

// 64-bit tick count since start: the timer counts down and reloads, so the
// 32-bit wrap-around difference is the elapsed ticks since the last call.
static uint64_t systemTicks64(void)
{
    uint32_t now = CPUTimer_getTimerCount(CPUTIMER2_BASE);

    ticks64 += (uint32_t)(lastTimer - now);
    lastTimer = now;
    return ticks64;
}

static void MCAN_setup(void)
{
    MCAN_InitParams initParams;
    MCAN_ConfigParams configParams;
    MCAN_MsgRAMConfigParams ramParams;
    MCAN_BitTimingParams bitTimes;

    memset(&initParams, 0, sizeof(initParams));
    memset(&configParams, 0, sizeof(configParams));
    memset(&ramParams, 0, sizeof(ramParams));
    memset(&bitTimes, 0, sizeof(bitTimes));

    initParams.wdcPreload = 0xFFU;
    configParams.filterConfig.anfs = GFC_ACCEPT_FIFO0;
    configParams.filterConfig.anfe = GFC_ACCEPT_FIFO0;

    ramParams.rxFIFO0startAddr = 0U;
    ramParams.rxFIFO0size = RX_FIFO0_NUM;
    ramParams.rxFIFO0OpMode = 0U;
    ramParams.rxFIFO0ElemSize = MCAN_ELEM_SIZE_8BYTES;
    ramParams.txStartAddr = RX_FIFO0_NUM * ELEM_BYTES;
    ramParams.txFIFOSize = 1U;
    ramParams.txBufElemSize = MCAN_ELEM_SIZE_8BYTES;

    // 40 MHz MCAN clock, 500 kbit/s.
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

    MCAN_setOpMode(MCAN_BASE, MCAN_OPERATION_MODE_NORMAL);
    while(MCAN_getOpMode(MCAN_BASE) != MCAN_OPERATION_MODE_NORMAL)
    {
    }
}

void main(void)
{
    MCAN_RxFIFOStatus rxStatus;
    uint64_t nextStatusMs = STATUS_PERIOD_MS;

    Board_init();
    Board_initLed();
    initTimer2();

    MCAN_selectClockSource(MCAN_BASE, MCAN_CLOCK_SOURCE_SYS);
    SysCtl_setMCANClk(SYSCTL_MCANA, SYSCTL_MCANCLK_DIV_5);
    SysCtl_enablePeripheral(SYSCTL_PERIPH_CLK_MCANA);
    GPIO_setPinConfig(DEVICE_GPIO_CFG_MCANRXA);
    GPIO_setPinConfig(DEVICE_GPIO_CFG_MCANTXA);
    MCAN_setup();

    rxStatus.num = MCAN_RX_FIFO_NUM_0;
    for(;;)
    {
        uint64_t nowMs = systemTicks64() / TICKS_PER_MS;

        uptimeMs = nowMs;
        if(nowMs >= nextStatusMs)
        {
            nextStatusMs += STATUS_PERIOD_MS;
            statusCount++;
            GPIO_togglePin(DEVICE_GPIO_PIN_LED1);
        }

        MCAN_getRxFIFOStatus(MCAN_BASE, &rxStatus);
        if(rxStatus.msgLost != 0U)
        {
            rxLost++;
            MCAN_clearIntrStatus(MCAN_BASE, MCAN_INTR_SRC_RX_FIFO0_MSG_LOST);
        }
        if(rxStatus.fillLvl != 0U)
        {
            MCAN_writeRxFIFOAck(MCAN_BASE, MCAN_RX_FIFO_NUM_0, rxStatus.getIdx);
            rxCount++;
        }
    }
}
