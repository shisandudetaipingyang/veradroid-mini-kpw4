/*
 * src/v62/jni/android_os_VdaEinkOpt.cpp
 * Native JNI implementation for android.os.VdaEinkOpt:
 *   - nativeRecordT1Click() : stamps CLOCK_MONOTONIC ns into epdc_ring->probe.t1_click_ns
 *   - nativeArmClickBoost() : sets click_boost_until_ns = now + 350ms for ART GC defer
 * Zero heap allocation, zero hot-path syscalls beyond clock_gettime, IDIV_COUNT=0.
 */
#include <atomic>
#include <fcntl.h>
#include <stdint.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#include "vda/epdc_ring.h"

static struct VdaEpdcRingPage* g_vda_jni_ring = nullptr;
static std::atomic<int> g_vda_jni_tried{0};

static inline uint64_t vda_jni_now_ns() {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (static_cast<uint64_t>(ts.tv_sec) * 1000000000ULL) +
           static_cast<uint64_t>(ts.tv_nsec);
}

static struct VdaEpdcRingPage* vda_jni_get_ring() {
    if (g_vda_jni_ring != nullptr) return g_vda_jni_ring;
    if (g_vda_jni_tried.exchange(1, std::memory_order_relaxed) != 0) return nullptr;

    int fd = open(VDA_SHM_RING_PATH, O_RDWR | O_CLOEXEC);
    if (fd < 0) return nullptr;
    void* p = mmap(nullptr, sizeof(struct VdaEpdcRingPage), PROT_READ | PROT_WRITE,
                   MAP_SHARED, fd, 0);
    close(fd);
    if (p == MAP_FAILED) return nullptr;

    auto* ring = static_cast<struct VdaEpdcRingPage*>(p);
    if (ring->magic != VDA_RING_MAGIC) {
        munmap(p, sizeof(struct VdaEpdcRingPage));
        return nullptr;
    }
    g_vda_jni_ring = ring;
    return g_vda_jni_ring;
}

extern "C" void Java_android_os_VdaEinkOpt_nativeRecordT1Click(void* env, void* clazz) {
    (void)env;
    (void)clazz;
    struct VdaEpdcRingPage* ring = vda_jni_get_ring();
    if (!ring) return;
    ring->probe.t1_click_ns.store(vda_jni_now_ns(), std::memory_order_relaxed);
}

extern "C" void Java_android_os_VdaEinkOpt_nativeArmClickBoost(void* env, void* clazz) {
    (void)env;
    (void)clazz;
    struct VdaEpdcRingPage* ring = vda_jni_get_ring();
    if (!ring) return;
    const uint64_t now = vda_jni_now_ns();
    ring->click_boost_until_ns.store(now + 350000000ULL, std::memory_order_release);
}
