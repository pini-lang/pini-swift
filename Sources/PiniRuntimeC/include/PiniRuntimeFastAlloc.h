#ifndef PINI_RUNTIME_FAST_ALLOC_H
#define PINI_RUNTIME_FAST_ALLOC_H

#include <stdint.h>

/// 运行时小对象分配：按 16 字节档位走线程本地空闲链，块头记录档位。
/// 大对象直接交给 malloc；两者都由 pini_fast_free 归还。
void *pini_fast_alloc(uint64_t size);

/// 归还 pini_fast_alloc 的指针：按块头档位放回空闲链或交回系统。
void pini_fast_free(void *ptr);

/// 归还系统分配器空闲页：glibc 转 malloc_trim(0)，其他平台答 0。
int pini_alloc_relieve(void);

#endif
