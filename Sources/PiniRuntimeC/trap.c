#include "PiniRuntimeTrap.h"

#include <setjmp.h>

/// 错误值的构造入口在 Swift 侧：消息复制自持，故长跳后才取用它也安全。
extern void *_pini_error_create(const char *message);

/// 当前线程的陷阱帧：任务独占线程，故一份即可；空表示不在任何任务体里。
static _Thread_local jmp_buf *pini_trap_frame = 0;

/// 陷阱消息：长跳前记下，长跳后由出口取走。
/// 发射层传的是全局常量，故指针在长跳之后仍然有效。
static _Thread_local const char *pini_trap_message = 0;

/// 刚接住陷阱的线程本地标记：任务壳据此把陷阱与正常的 err 结果分开。
static _Thread_local int32_t pini_trap_caught_flag = 0;

/// 读走并清零标记：一次长跳只答一次真。
int32_t _pini_trap_caught(void) {
    int32_t caught = pini_trap_caught_flag;
    pini_trap_caught_flag = 0;
    return caught;
}

int32_t pini_trap_run_c(pini_trap_body body, void *code, void *env, void *out) {
    jmp_buf frame;
    // 外层帧存 volatile：长跳之后非 volatile 局部变量的值不确定，而这一层要复原它。
    jmp_buf *volatile outer = pini_trap_frame;
    pini_trap_caught_flag = 0;
    if (setjmp(frame) == 0) {
        pini_trap_frame = &frame;
        int32_t status = body(code, env, out);
        pini_trap_frame = outer;
        return status;
    }
    pini_trap_frame = outer;
    pini_trap_caught_flag = 1;
    // 三槽依次是标签、ok 载荷、错误字；陷阱只有错误字，ok 那一格写零。
    int64_t *slots = (int64_t *)out;
    slots[0] = 1;
    slots[1] = 0;
    slots[2] = (int64_t)_pini_error_create(pini_trap_message);
    pini_trap_message = 0;
    return 0;
}

int32_t pini_trap_raise(const char *message) {
    if (pini_trap_frame == 0) {
        return 0;
    }
    pini_trap_message = message;
    longjmp(*pini_trap_frame, 1);
    return 0;
}

/// 陷阱出口在 Swift 侧：无帧则写 stderr 并退出进程，有帧由上面那层接住。
extern void pini_panic(const char *message) __attribute__((noreturn));

/// 整除的除数检查：零即陷阱，非零原样返回。调用点先过这一关，
/// 商与余数不会撞上 LLVM 的未定义行为（除零在那边不产生可捕获的错）。
int32_t _pini_check_divisor_i32(int32_t divisor) {
    if (divisor == 0) {
        pini_panic("division by zero");
    }
    return divisor;
}

int64_t _pini_check_divisor_i64(int64_t divisor) {
    if (divisor == 0) {
        pini_panic("division by zero");
    }
    return divisor;
}
