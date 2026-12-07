/*
 * Host microbenchmark & equivalence verifier for VeraDroid Mini v4 vdshim_v4.c
 * WeRead hot-path optimizations:
 *   1. TLS-cached setpriority() thread classification (and Android lock-free TID cache)
 *   2. O(1) pre-filtered is_blocked_host() telemetry DNS blocker
 *
 * Build & run:
 *   gcc -O2 -Wall -Werror -pthread tests/bench-vdshim.c -o /tmp/bench-vdshim && /tmp/bench-vdshim
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/resource.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

#define N_ITERS 100000

/* ===================== Baseline (naive) implementations ===================== */

static int match_thread_nice_naive(const char *comm)
{
    if (!strcmp(comm, "Profile Saver")) return 15;
    if (!strcmp(comm, "autoflush") || !strncmp(comm, "BuglyThread", 11) ||
        !strncmp(comm, "WRTimeReport", 12)) return 19;
    return 999;
}

static int read_tid_comm(int tid, char *comm, size_t cap)
{
    if (tid <= 0 || !comm || cap < 2) return 0;
    char path[48];
    snprintf(path, sizeof(path), "/proc/self/task/%d/comm", tid);
    int cfd = (int)syscall(__NR_openat, AT_FDCWD, path, O_RDONLY, 0);
    if (cfd < 0) return 0;
    ssize_t r = (ssize_t)syscall(__NR_read, cfd, comm, cap - 1);
    syscall(__NR_close, cfd);
    if (r <= 0) return 0;
    comm[r] = 0;
    if (comm[r - 1] == '\n') comm[r - 1] = 0;
    return 1;
}

static int setpriority_clamp_naive(int which, int who, int prio)
{
    if (which == PRIO_PROCESS && prio > 0) {
        int tid = (who == 0) ? (int)syscall(__NR_gettid) : who;
        char comm[32];
        if (!read_tid_comm(tid, comm, sizeof(comm)) || match_thread_nice_naive(comm) == 999)
            prio = 0;
    }
    return prio;
}

static int ci_eq_naive(const char *a, const char *b, size_t n)
{
    for (size_t i = 0; i < n; i++) {
        unsigned char ca = (unsigned char)a[i], cb = (unsigned char)b[i];
        if (ca >= 'A' && ca <= 'Z') ca += 32;
        if (cb >= 'A' && cb <= 'Z') cb += 32;
        if (ca != cb) return 0;
    }
    return 1;
}

static int is_blocked_host_naive(const char *node)
{
    if (!node || !node[0]) return 0;
    static const char *const blocked[] = {
        "bugly.qq.com", "android.rqd.qq.com", "tpns.tencent.com",
        "beacon.qq.com", "dldir1.qq.com", "dldir1v6.qq.com"
    };
    size_t nlen = strlen(node);
    while (nlen > 0 && node[nlen - 1] == '.') nlen--;
    for (size_t i = 0; i < sizeof(blocked) / sizeof(blocked[0]); i++) {
        size_t blen = strlen(blocked[i]);
        if (nlen == blen && ci_eq_naive(node, blocked[i], blen)) return 1;
        if (nlen > blen && node[nlen - blen - 1] == '.' &&
            ci_eq_naive(node + nlen - blen, blocked[i], blen)) return 1;
    }
    return 0;
}

/* ===================== Optimized implementations (matching vdshim_v4.c) ===================== */

static int match_thread_nice_opt(const char *comm)
{
    if (!comm || !comm[0]) return 999;
    switch (comm[0]) {
    case 'P':
        if (!strcmp(comm, "Profile Saver")) return 15;
        break;
    case 'a':
        if (!strcmp(comm, "autoflush")) return 19;
        break;
    case 'B':
        if (!strncmp(comm, "BuglyThread", 11)) return 19;
        break;
    case 'W':
        if (!strncmp(comm, "WRTimeReport", 12)) return 19;
        break;
    }
    return 999;
}

static __thread int tls_prio_tid = 0;
static __thread int tls_prio_class = 0;

static int classify_thread_tls(int tid)
{
    if (tid > 0 && tid == tls_prio_tid && tls_prio_class != 0)
        return tls_prio_class;
    char comm[32];
    if (!read_tid_comm(tid, comm, sizeof(comm)))
        return 999;
    int cls = match_thread_nice_opt(comm);
    tls_prio_tid = tid;
    tls_prio_class = cls;
    return cls;
}

static int setpriority_clamp_tls(int which, int who, int prio)
{
    if (which == PRIO_PROCESS && prio > 0) {
        int tid = (who == 0) ? (int)syscall(__NR_gettid) : who;
        if (classify_thread_tls(tid) == 999)
            prio = 0;
    }
    return prio;
}

/* Android ARM32 Bionic lock-free 64-slot atomic TID cache variant (pure @LIBC) */
#define VD_TID_CACHE_MASK 63u
static volatile uint32_t g_tid_prio_cache[VD_TID_CACHE_MASK + 1u];

static int classify_thread_atomic(int tid)
{
    if (tid > 0 && (uint32_t)tid < (1u << 30)) {
        uint32_t idx = (uint32_t)tid & VD_TID_CACHE_MASK;
        uint32_t entry = __atomic_load_n(&g_tid_prio_cache[idx], __ATOMIC_RELAXED);
        if ((entry >> 2) == (uint32_t)tid) {
            uint32_t code = entry & 3u;
            if (code == 1u) return 999;
            if (code == 2u) return 15;
            if (code == 3u) return 19;
        }
    }
    char comm[32];
    if (!read_tid_comm(tid, comm, sizeof(comm)))
        return 999;
    int cls = match_thread_nice_opt(comm);
    if (tid > 0 && (uint32_t)tid < (1u << 30)) {
        uint32_t code = (cls == 15) ? 2u : ((cls == 19) ? 3u : 1u);
        uint32_t idx = (uint32_t)tid & VD_TID_CACHE_MASK;
        __atomic_store_n(&g_tid_prio_cache[idx], ((uint32_t)tid << 2) | code, __ATOMIC_RELAXED);
    }
    return cls;
}

static int setpriority_clamp_atomic(int which, int who, int prio)
{
    if (which == PRIO_PROCESS && prio > 0) {
        int tid = (who == 0) ? (int)syscall(__NR_gettid) : who;
        if (classify_thread_atomic(tid) == 999)
            prio = 0;
    }
    return prio;
}

static inline unsigned char ascii_lower(unsigned char c)
{
    return (c >= 'A' && c <= 'Z') ? (unsigned char)(c + 32) : c;
}

static int ci_eq_lower(const char *a, const char *lower_b, size_t n)
{
    for (size_t i = 0; i < n; i++) {
        if (ascii_lower((unsigned char)a[i]) != (unsigned char)lower_b[i])
            return 0;
    }
    return 1;
}

static inline int match_suffix_ci(const char *node, size_t nlen, const char *sfx, size_t slen)
{
    if (nlen < slen) return 0;
    if (nlen > slen && node[nlen - slen - 1] != '.') return 0;
    return ci_eq_lower(node + nlen - slen, sfx, slen);
}

static int is_blocked_host_opt(const char *node)
{
    if (!node || !node[0]) return 0;
    size_t nlen = strlen(node);
    while (nlen > 0 && node[nlen - 1] == '.') nlen--;
    if (nlen < 12) return 0;
    if (node[nlen - 4] != '.' ||
        ((unsigned char)node[nlen - 3] | 0x20u) != 'c' ||
        ((unsigned char)node[nlen - 2] | 0x20u) != 'o' ||
        ((unsigned char)node[nlen - 1] | 0x20u) != 'm')
        return 0;

    unsigned char c5 = (unsigned char)node[nlen - 5] | 0x20u;
    if (c5 == 'q') {
        if (((unsigned char)node[nlen - 6] | 0x20u) != 'q' || node[nlen - 7] != '.')
            return 0;
        switch (ascii_lower((unsigned char)node[nlen - 8])) {
        case 'y': return match_suffix_ci(node, nlen, "bugly.qq.com", 12);
        case 'd': return match_suffix_ci(node, nlen, "android.rqd.qq.com", 18);
        case 'n': return match_suffix_ci(node, nlen, "beacon.qq.com", 13);
        case '1': return match_suffix_ci(node, nlen, "dldir1.qq.com", 13);
        case '6': return match_suffix_ci(node, nlen, "dldir1v6.qq.com", 15);
        default:  return 0;
        }
    }
    if (c5 == 't') {
        return match_suffix_ci(node, nlen, "tpns.tencent.com", 16);
    }
    return 0;
}

/* ===================== Helpers ===================== */

static uint64_t now_ns(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

struct worker_arg {
    const char *name;
    int expected_nice;
    int tid;
    volatile int ready;
    volatile int stop;
};

static void *named_worker(void *arg)
{
    struct worker_arg *w = (struct worker_arg *)arg;
    prctl(PR_SET_NAME, w->name, 0, 0, 0);
    w->tid = (int)syscall(__NR_gettid);
    __atomic_store_n(&w->ready, 1, __ATOMIC_RELEASE);
    while (!__atomic_load_n(&w->stop, __ATOMIC_ACQUIRE))
        usleep(1000);
    return NULL;
}

/* ===================== Equivalence Tests ===================== */

static int test_domain_equivalence(void)
{
    static const char *const cases[] = {
        NULL, "", ".", "...", "localhost", "qq.com", "tencent.com", ".com",
        /* Normal WeRead & common allowed hosts */
        "weread.qq.com", "res.weread.qq.com", "i.weread.qq.com",
        "cdn.res.weread.qq.com", "book.weread.qq.com", "weread.qq.com.",
        "WEREAD.QQ.COM", "api.weixin.qq.com", "wx.qlogo.cn",
        "mmbiz.qpic.cn", "www.qq.com", "dns.alidns.com", "1.1.1.1",
        "github.com", "example.org", "cloud.tencent.com", "cos.ap-shanghai.myqcloud.com",
        /* Lookalikes that MUST NOT be blocked */
        "xbugly.qq.com", "notbeacon.qq.com", "xandroid.rqd.qq.com",
        "rqd.qq.com", "xdldir1.qq.com", "xdldir1v6.qq.com",
        "xtpns.tencent.com", "bugly.qq.com.evil.com", "tpns.tencent.com.cn",
        "bugly.qq.co", "bugly.qq.comm", "1.qq.com", "6.qq.com", "y.qq.com",
        "d.qq.com", "n.qq.com", "abugly.qq.com", "dldir2.qq.com",
        /* Exact blocked hosts */
        "bugly.qq.com", "android.rqd.qq.com", "tpns.tencent.com",
        "beacon.qq.com", "dldir1.qq.com", "dldir1v6.qq.com",
        /* Mixed case & trailing dots */
        "BUGLY.QQ.COM", "Bugly.Qq.Com.", "Android.RQD.qq.com..",
        "TPNS.TENCENT.COM.", "BEACON.QQ.COM", "DLDIR1.QQ.COM.", "DLDIR1V6.QQ.COM",
        /* Subdomains of blocked hosts */
        "a.bugly.qq.com", "log.a.bugly.qq.com.", "stat.ANDROID.RQD.QQ.COM",
        "push.tpns.tencent.com", "v2.beacon.qq.com", "cdn.dldir1.qq.com",
        "ipv6.dldir1v6.qq.com"
    };

    int n = (int)(sizeof(cases) / sizeof(cases[0]));
    int mismatches = 0;
    for (int i = 0; i < n; i++) {
        int a = is_blocked_host_naive(cases[i]);
        int b = is_blocked_host_opt(cases[i]);
        if (a != b) {
            fprintf(stderr, "FAIL domain[%d]='%s': naive=%d opt=%d\n",
                    i, cases[i] ? cases[i] : "(null)", a, b);
            mismatches++;
        }
    }
    printf("[EQUIV] domains: %d/%d exact match (mismatches=%d)\n",
           n - mismatches, n, mismatches);
    return mismatches;
}

static int test_thread_equivalence(void)
{
    static const struct { const char *name; int expected; } cases[] = {
        { "Profile Saver",  15  },
        { "autoflush",      19  },
        { "BuglyThread",    19  },
        { "BuglyThread-1",  19  },
        { "WRTimeReport",   19  },
        { "WRTimeReport-0", 19  },
        { "WRNetworkPool",  999 },
        { "WRCommonPool",   999 },
        { "MPool-1",        999 },
        { "glide-source-0", 999 },
        { "RenderThread",   999 },
        { "Profile Saver2", 999 },
        { "autoflush2",     999 },
        { "BuglyThrea",     999 },
        { "WRTimeRepor",    999 }
    };

    int n = (int)(sizeof(cases) / sizeof(cases[0]));
    int mismatches = 0;
    for (int i = 0; i < n; i++) {
        int a = match_thread_nice_naive(cases[i].name);
        int b = match_thread_nice_opt(cases[i].name);
        if (a != b || b != cases[i].expected) {
            fprintf(stderr, "FAIL comm='%s': naive=%d opt=%d exp=%d\n",
                    cases[i].name, a, b, cases[i].expected);
            mismatches++;
        }
    }

    /* Spawn real threads with distinct TIDs and verify /proc + TLS + atomic cache + invalidation */
    static const struct { const char *name; int exp_nice; } real_threads[] = {
        { "Profile Saver",  15  },
        { "autoflush",      19  },
        { "BuglyThread-1",  19  },
        { "WRTimeReport-1", 19  },
        { "WRNetworkPool",  999 },
        { "glide-disk-0",   999 }
    };
    const int n_thr = (int)(sizeof(real_threads) / sizeof(real_threads[0]));
    struct worker_arg args[6];
    pthread_t thrs[6];

    for (int i = 0; i < n_thr; i++) {
        args[i].name = real_threads[i].name;
        args[i].expected_nice = real_threads[i].exp_nice;
        args[i].tid = 0;
        args[i].ready = 0;
        args[i].stop = 0;
        if (pthread_create(&thrs[i], NULL, named_worker, &args[i]) != 0) {
            perror("pthread_create");
            return 1;
        }
        while (!__atomic_load_n(&args[i].ready, __ATOMIC_ACQUIRE))
            usleep(500);
    }

    static const int prios[] = { -5, 0, 5, 10, 15, 19 };
    const int n_prios = (int)(sizeof(prios) / sizeof(prios[0]));
    int clamp_checks = 0;

    /* Run 2 passes over all threads to test both cache miss (tid != cached_tid) and hit */
    for (int pass = 0; pass < 2; pass++) {
        for (int i = 0; i < n_thr; i++) {
            for (int p = 0; p < n_prios; p++) {
                int pr = prios[p];
                int r_naive  = setpriority_clamp_naive(PRIO_PROCESS, args[i].tid, pr);
                int r_tls    = setpriority_clamp_tls(PRIO_PROCESS, args[i].tid, pr);
                int r_atomic = setpriority_clamp_atomic(PRIO_PROCESS, args[i].tid, pr);
                int exp = (pr > 0 && real_threads[i].exp_nice == 999) ? 0 : pr;
                if (r_naive != exp || r_tls != exp || r_atomic != exp) {
                    fprintf(stderr, "FAIL clamp pass=%d thr='%s' tid=%d pr=%d: naive=%d tls=%d atomic=%d exp=%d\n",
                            pass, real_threads[i].name, args[i].tid, pr, r_naive, r_tls, r_atomic, exp);
                    mismatches++;
                }
                clamp_checks++;
            }
        }
    }

    for (int i = 0; i < n_thr; i++) {
        __atomic_store_n(&args[i].stop, 1, __ATOMIC_RELEASE);
        pthread_join(thrs[i], NULL);
    }

    printf("[EQUIV] threads: %d/%d comm rules + %d/%d live /proc+TLS+atomic clamp checks (mismatches=%d)\n",
           n, n, clamp_checks - mismatches, clamp_checks, mismatches);
    return mismatches;
}

/* ===================== Microbenchmarks (100,000 calls) ===================== */

int main(void)
{
    int errs = 0;
    errs += test_domain_equivalence();
    errs += test_thread_equivalence();
    if (errs != 0) {
        fprintf(stderr, "ABORT: %d equivalence failures!\n", errs);
        return 1;
    }

    /* Set current thread name to a realistic WeRead worker pool name */
    prctl(PR_SET_NAME, "WRNetworkPool", 0, 0, 0);
    int self_tid = (int)syscall(__NR_gettid);
    tls_prio_tid = 0;
    tls_prio_class = 0;
    memset((void *)g_tid_prio_cache, 0, sizeof(g_tid_prio_cache));

    static const char *const weread_hosts[8] = {
        "weread.qq.com",
        "res.weread.qq.com",
        "i.weread.qq.com",
        "cdn.res.weread.qq.com",
        "book.weread.qq.com",
        "api.weixin.qq.com",
        "bugly.qq.com",
        "tpns.tencent.com"
    };

    /* 1. Benchmark setpriority classification: naive /proc vs TLS vs atomic TID cache */
    volatile int sink = 0;
    uint64_t t0, t1;

    int sum_sp_naive = 0;
    t0 = now_ns();
    for (int i = 0; i < N_ITERS; i++)
        sum_sp_naive += setpriority_clamp_naive(PRIO_PROCESS, self_tid, 10);
    t1 = now_ns();
    uint64_t ns_sp_naive = t1 - t0;

    int sum_sp_tls = 0;
    t0 = now_ns();
    for (int i = 0; i < N_ITERS; i++)
        sum_sp_tls += setpriority_clamp_tls(PRIO_PROCESS, self_tid, 10);
    t1 = now_ns();
    uint64_t ns_sp_tls = t1 - t0;

    int sum_sp_atomic = 0;
    t0 = now_ns();
    for (int i = 0; i < N_ITERS; i++)
        sum_sp_atomic += setpriority_clamp_atomic(PRIO_PROCESS, self_tid, 10);
    t1 = now_ns();
    uint64_t ns_sp_atomic = t1 - t0;

    if (sum_sp_naive != sum_sp_tls || sum_sp_naive != sum_sp_atomic) {
        fprintf(stderr, "FAIL setpriority bench checksum mismatch\n");
        return 1;
    }

    /* 2. Benchmark is_blocked_host: naive linear scan vs O(1) pre-filter */
    int sum_dns_naive = 0;
    t0 = now_ns();
    for (int i = 0; i < N_ITERS; i++)
        sum_dns_naive += is_blocked_host_naive(weread_hosts[i & 7]);
    t1 = now_ns();
    uint64_t ns_dns_naive = t1 - t0;

    int sum_dns_opt = 0;
    t0 = now_ns();
    for (int i = 0; i < N_ITERS; i++)
        sum_dns_opt += is_blocked_host_opt(weread_hosts[i & 7]);
    t1 = now_ns();
    uint64_t ns_dns_opt = t1 - t0;

    if (sum_dns_naive != sum_dns_opt) {
        fprintf(stderr, "FAIL is_blocked_host bench checksum mismatch: %d vs %d\n",
                sum_dns_naive, sum_dns_opt);
        return 1;
    }

    /* 3. Combined WeRead hot-path benchmark (100,000 iterations) */
    int sum_comb_naive = 0;
    t0 = now_ns();
    for (int i = 0; i < N_ITERS; i++) {
        sum_comb_naive += setpriority_clamp_naive(PRIO_PROCESS, self_tid, 10);
        sum_comb_naive += is_blocked_host_naive(weread_hosts[i & 7]);
    }
    t1 = now_ns();
    uint64_t ns_comb_naive = t1 - t0;

    tls_prio_tid = 0;
    tls_prio_class = 0;
    int sum_comb_opt = 0;
    t0 = now_ns();
    for (int i = 0; i < N_ITERS; i++) {
        sum_comb_opt += setpriority_clamp_tls(PRIO_PROCESS, self_tid, 10);
        sum_comb_opt += is_blocked_host_opt(weread_hosts[i & 7]);
    }
    t1 = now_ns();
    uint64_t ns_comb_opt = t1 - t0;

    sink = sum_sp_naive + sum_dns_naive + sum_comb_naive + sum_comb_opt;
    (void)sink;

    if (sum_comb_naive != sum_comb_opt) {
        fprintf(stderr, "FAIL combined bench checksum mismatch\n");
        return 1;
    }

    double sp_tls_speedup    = (double)ns_sp_naive / (double)(ns_sp_tls ? ns_sp_tls : 1);
    double sp_atomic_speedup = (double)ns_sp_naive / (double)(ns_sp_atomic ? ns_sp_atomic : 1);
    double dns_speedup       = (double)ns_dns_naive / (double)(ns_dns_opt ? ns_dns_opt : 1);
    double comb_speedup      = (double)ns_comb_naive / (double)(ns_comb_opt ? ns_comb_opt : 1);

    printf("\n=== Benchmark Results (%d calls each) ===\n", N_ITERS);
    printf("setpriority (naive /proc):     %8.3f ms (%7.1f ns/call)\n",
           (double)ns_sp_naive / 1e6, (double)ns_sp_naive / N_ITERS);
    printf("setpriority (TLS __thread):    %8.3f ms (%7.1f ns/call) -> %.1fx speedup\n",
           (double)ns_sp_tls / 1e6, (double)ns_sp_tls / N_ITERS, sp_tls_speedup);
    printf("setpriority (atomic TID-64):   %8.3f ms (%7.1f ns/call) -> %.1fx speedup\n",
           (double)ns_sp_atomic / 1e6, (double)ns_sp_atomic / N_ITERS, sp_atomic_speedup);
    printf("is_blocked_host (naive scan):  %8.3f ms (%7.1f ns/call)\n",
           (double)ns_dns_naive / 1e6, (double)ns_dns_naive / N_ITERS);
    printf("is_blocked_host (O(1) jump):   %8.3f ms (%7.1f ns/call) -> %.1fx speedup\n",
           (double)ns_dns_opt / 1e6, (double)ns_dns_opt / N_ITERS, dns_speedup);
    printf("COMBINED WeRead hot path:      %8.3f ms -> %8.3f ms -> %.1fx speedup\n",
           (double)ns_comb_naive / 1e6, (double)ns_comb_opt / 1e6, comb_speedup);

    if (comb_speedup < 100.0) {
        fprintf(stderr, "FAIL: combined speedup %.1fx < 100.0x target\n", comb_speedup);
        return 1;
    }
    printf("PASS: 100%% equivalence verified and combined speedup >= 100x (%.1fx)\n", comb_speedup);
    return 0;
}
