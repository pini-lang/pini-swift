#include "PiniRuntimeFastAlloc.h"

#include <stdint.h>
#include <stdlib.h>

#define PINI_FAST_HEADER 16
#define PINI_FAST_CLASSES 64
#define PINI_FAST_CHUNK (64 * 1024)

typedef struct PiniFreeNode {
    struct PiniFreeNode *next;
} PiniFreeNode;

// 每个线程每个档位一条空闲链；块不交还系统，进程结束由内核回收。
static _Thread_local PiniFreeNode *pini_fast_lists[PINI_FAST_CLASSES + 1];

static void pini_fast_refill(size_t cls) {
    size_t slot = cls * 16;
    char *chunk = (char *)malloc(PINI_FAST_CHUNK);
    if (!chunk) return;
    size_t count = PINI_FAST_CHUNK / slot;
    for (size_t i = 0; i < count; i++) {
        PiniFreeNode *node = (PiniFreeNode *)(chunk + i * slot);
        *((uint32_t *)node) = (uint32_t)cls;
        node->next = pini_fast_lists[cls];
        pini_fast_lists[cls] = node;
    }
}

void *pini_fast_alloc(uint64_t rawSize) {
    size_t size = (size_t)rawSize;
    size_t total = size + PINI_FAST_HEADER;
    size_t cls = (total + 15) / 16;
    if (cls > PINI_FAST_CLASSES) {
        char *base = (char *)malloc(total);
        if (!base) return NULL;
        *(uint32_t *)base = 0;
        return base + PINI_FAST_HEADER;
    }
    if (!pini_fast_lists[cls]) pini_fast_refill(cls);
    PiniFreeNode *node = pini_fast_lists[cls];
    if (!node) return NULL;
    pini_fast_lists[cls] = node->next;
    *(uint32_t *)node = (uint32_t)cls;
    return (char *)node + PINI_FAST_HEADER;
}

void pini_fast_free(void *ptr) {
    if (!ptr) return;
    char *base = (char *)ptr - PINI_FAST_HEADER;
    uint32_t cls = *(uint32_t *)base;
    if (cls == 0 || cls > PINI_FAST_CLASSES) {
        free(base);
        return;
    }
    PiniFreeNode *node = (PiniFreeNode *)base;
    node->next = pini_fast_lists[cls];
    pini_fast_lists[cls] = node;
}
