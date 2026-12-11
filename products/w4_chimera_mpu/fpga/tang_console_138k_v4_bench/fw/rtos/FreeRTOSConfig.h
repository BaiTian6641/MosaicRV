// SPDX-License-Identifier: Apache-2.0
// FreeRTOS-Kernel Configuration for Tang Console 138K Mini Mosaic RV v4
// Unmodified upstream FreeRTOS-Kernel (MIT) commit c47de1b5fa835d94dca33d393ff0cd9a24fa4945
#ifndef FREERTOS_CONFIG_H
#define FREERTOS_CONFIG_H

#include <stdint.h>

#ifdef SIM_FAST_TIMING
#define configCPU_CLOCK_HZ                      ( ( uint32_t ) 25000000U )
#define configTICK_RATE_HZ                      ( ( TickType_t ) 4000U )
#else
#define configCPU_CLOCK_HZ                      ( ( uint32_t ) 25000000U )
#define configTICK_RATE_HZ                      ( ( TickType_t ) 1000U )
#endif

// Standard RISC-V CLINT addresses on Tang Console 138K SoC
#define configMTIME_BASE_ADDRESS                ( 0x0200BFF8ULL )
#define configMTIMECMP_BASE_ADDRESS             ( 0x02004000ULL )

#define configUSE_PREEMPTION                    1
#define configUSE_TIME_SLICING                  1
#define configUSE_PORT_OPTIMISED_TASK_SELECTION 0
#define configUSE_TICKLESS_IDLE                 0
#define configMAX_PRIORITIES                    6
#define configMINIMAL_STACK_SIZE                ( ( unsigned short ) 256 )
#define configMAX_TASK_NAME_LEN                 16
#define configTICK_TYPE_WIDTH_IN_BITS           TICK_TYPE_WIDTH_64_BITS
#define configIDLE_SHOULD_YIELD                 1
#define configUSE_TASK_NOTIFICATIONS            1
#define configTASK_NOTIFICATION_ARRAY_ENTRIES   2
#define configUSE_MUTEXES                       1
#define configUSE_RECURSIVE_MUTEXES             0
#define configUSE_COUNTING_SEMAPHORES           1
#define configQUEUE_REGISTRY_SIZE               0
#define configUSE_QUEUE_SETS                    0
#define configUSE_NEWLIB_REENTRANT              0
#define configENABLE_BACKWARD_COMPATIBILITY     0
#define configNUM_THREAD_LOCAL_STORAGE_POINTERS 0

// Memory allocation: 1.5 MiB FreeRTOS heap_4 allocated in REAL 1 GiB DDR3 (`0x4020_0000`)!
#define configSUPPORT_STATIC_ALLOCATION         0
#define configSUPPORT_DYNAMIC_ALLOCATION        1
#define configAPPLICATION_ALLOCATED_HEAP        1
#define configTOTAL_HEAP_SIZE                   ( ( size_t ) ( 1536U * 1024U ) )
#define configISR_STACK_SIZE_WORDS              512

// Hooks (used for exact 1 kHz Tick ISR jitter telemetry & Supervisor WDT!)
#define configUSE_IDLE_HOOK                     0
#define configUSE_TICK_HOOK                     1
#define configCHECK_FOR_STACK_OVERFLOW          0
#define configUSE_MALLOC_FAILED_HOOK            0
#define configUSE_DAEMON_TASK_STARTUP_HOOK      0

// Software timers disabled (saves RAM/code, not needed)
#define configUSE_TIMERS                        0
#define configUSE_CO_ROUTINES                   0
#define configUSE_TRACE_FACILITY                0
#define configUSE_STATS_FORMATTING_FUNCTIONS    0
#define configGENERATE_RUN_TIME_STATS           0

// Optional API functions
#define INCLUDE_vTaskPrioritySet                1
#define INCLUDE_uxTaskPriorityGet               1
#define INCLUDE_vTaskDelete                     1
#define INCLUDE_vTaskSuspend                    1
#define INCLUDE_xResumeFromISR                  1
#define INCLUDE_vTaskDelayUntil                 1
#define INCLUDE_vTaskDelay                      1
#define INCLUDE_xTaskGetSchedulerState          1
#define INCLUDE_xTaskGetCurrentTaskHandle       1
#define INCLUDE_uxTaskGetStackHighWaterMark     1
#define INCLUDE_xTaskGetIdleTaskHandle          0
#define INCLUDE_eTaskGetState                   0
#define INCLUDE_xEventGroupSetBitFromISR        0
#define INCLUDE_xTimerPendFunctionCall          0
#define INCLUDE_xTaskAbortDelay                 0
#define INCLUDE_xTaskGetHandle                  0
#define INCLUDE_xTaskResumeFromISR              1

#define configENABLE_FPU                        0
#define configENABLE_VPU                        0

#define configASSERT( x ) do { if( ( x ) == 0 ) { __asm__ volatile( "csrci mstatus, 8" ); for( ;; ) {} } } while( 0 )

#endif /* FREERTOS_CONFIG_H */
