#include "PiniRuntimeFastAlloc.h"

#include <stdint.h>
#include <stdlib.h>

#define PINI_FAST_HEADER 16

// 直接走系统分配器：块头 16 字节保持与旧布局一致；释放即归还系统，跨线程与空闲页回收交 malloc。
void *pini_fast_alloc(uint64_t rawSize) {
    size_t total = (size_t)rawSize + PINI_FAST_HEADER;
    char *base = (char *)malloc(total);
    if (!base) return NULL;
    *(uint32_t *)base = 0;
    return base + PINI_FAST_HEADER;
}

void pini_fast_free(void *ptr) {
    if (!ptr) return;
    free((char *)ptr - PINI_FAST_HEADER);
}
