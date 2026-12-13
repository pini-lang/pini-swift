#ifndef PINI_RUNTIME_TRAP_H
#define PINI_RUNTIME_TRAP_H

#include <stdint.h>

/// 任务体的一层陷阱帧：体内任一处陷阱长跳回这里，按 err 收场而不是退出进程。
/// body 的签名与运行时段的任务体包装一致：收 code / env / out 三个指针，答「让出与否」。
typedef int32_t (*pini_trap_body)(void *code, void *env, void *out);

/// 跑一层任务体：正常返回原状态；陷阱长跳回来则把 out 三槽写成 err 并答 0。
/// setjmp 落在本函数的帧里，而该帧在 body 跑完前一直存活 —— 这是长跳唯一合法的落点。
/// 导出名由 Swift 侧的转发占住，本名只在运行时段内部可见。
int32_t pini_trap_run_c(pini_trap_body body, void *code, void *env, void *out);

/// 有陷阱帧就把消息记下并长跳，答 0 表示没接住（调用方按原路径退出进程）。
int32_t pini_trap_raise(const char *message);

/// 整除的除数检查：零即陷阱，非零原样返回。调用点先过这一关再发 sdiv/urem。
int32_t _pini_check_divisor_i32(int32_t divisor);
int64_t _pini_check_divisor_i64(int64_t divisor);

#endif
