#ifndef PIP_ATOMICS_H
#define PIP_ATOMICS_H

#include <stdint.h>

typedef struct {
    uint64_t value;
} PipAtomicUInt64;

static inline void pip_atomic_init_u64(PipAtomicUInt64 *a, uint64_t val) {
    __atomic_store_n(&a->value, val, __ATOMIC_RELAXED);
}

static inline uint64_t pip_atomic_load_acquire_u64(const PipAtomicUInt64 *a) {
    return __atomic_load_n(&a->value, __ATOMIC_ACQUIRE);
}

static inline uint64_t pip_atomic_load_relaxed_u64(const PipAtomicUInt64 *a) {
    return __atomic_load_n(&a->value, __ATOMIC_RELAXED);
}

static inline void pip_atomic_store_release_u64(PipAtomicUInt64 *a, uint64_t val) {
    __atomic_store_n(&a->value, val, __ATOMIC_RELEASE);
}

static inline void pip_atomic_store_relaxed_u64(PipAtomicUInt64 *a, uint64_t val) {
    __atomic_store_n(&a->value, val, __ATOMIC_RELAXED);
}

typedef struct {
    uint32_t value;
} PipAtomicUInt32;

static inline void pip_atomic_init_u32(PipAtomicUInt32 *a, uint32_t val) {
    __atomic_store_n(&a->value, val, __ATOMIC_RELAXED);
}

static inline uint32_t pip_atomic_load_relaxed_u32(const PipAtomicUInt32 *a) {
    return __atomic_load_n(&a->value, __ATOMIC_RELAXED);
}

static inline void pip_atomic_store_relaxed_u32(PipAtomicUInt32 *a, uint32_t val) {
    __atomic_store_n(&a->value, val, __ATOMIC_RELAXED);
}

#endif
