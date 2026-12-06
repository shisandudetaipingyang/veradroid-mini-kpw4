import pathlib, subprocess

src = pathlib.Path('/mnt/f/v/android/device/veradroid/kindle/shim/vdshim.c').read_text()
dst_dir = pathlib.Path('/root/build/mini-v4/src')
dst_dir.mkdir(parents=True, exist_ok=True)
dst = dst_dir / 'vdshim.c'

# 1. Add sys/resource.h & netdb.h under standard headers
old_inc = '#include <unistd.h>'
new_inc = '#include <unistd.h>\n#include <sys/resource.h>\n#include <netdb.h>'
assert old_inc in src, 'old_inc'
s = src.replace(old_inc, new_inc, 1)

# 2. Add WeRead detection, thread priority ladder, Skia font cache tuning, font fadvise, DNS blocker
weread_block = """
/* ---- VeraDroid Mini v4: WeRead runtime optimization (thread ladder, Skia font cache, font fadvise, DNS) ---- */
#ifndef VD_O_DIRECTORY
#define VD_O_DIRECTORY 040000
#endif
#ifndef VD_O_WRONLY
#define VD_O_WRONLY 01
#endif
#ifndef VD_O_TRUNC
#define VD_O_TRUNC 01000
#endif
#ifndef __NR_unlinkat
#define __NR_unlinkat 328
#endif
#ifndef __NR_renameat
#define __NR_renameat 329
#endif

struct vd_dirent64 {
    uint64_t d_ino;
    int64_t  d_off;
    unsigned short d_reclen;
    unsigned char d_type;
    char d_name[256];
};

static volatile int g_wr_checked = 0;
static volatile int g_wr_proc = 0;
static volatile int g_wr_main = 0;
static volatile int g_skia_tuned = 0;
static volatile long g_thr_last_sec = -100;

static int is_weread_proc(void)
{
    if (__atomic_load_n(&g_wr_checked, __ATOMIC_ACQUIRE))
        return __atomic_load_n(&g_wr_proc, __ATOMIC_RELAXED);
    char buf[64];
    int fd = (int)syscall(__NR_openat, AT_FDCWD, "/proc/self/cmdline", O_RDONLY | VD_O_LARGEFILE, 0);
    if (fd < 0) return 0;
    ssize_t n = (ssize_t)syscall(__NR_read, fd, buf, sizeof(buf) - 1);
    syscall(__NR_close, fd);
    if (n <= 0) return 0;
    buf[n] = 0;
    if (!strncmp(buf, "zygote", 6) || !strncmp(buf, "/system/bin/app_process", 23) || !strncmp(buf, "-Xzygote", 8))
        return 0;
    int wr = (!strncmp(buf, "com.tencent.weread", 18)) ? 1 : 0;
    int main_proc = (wr && !strchr(buf, ':')) ? 1 : 0;
    __atomic_store_n(&g_wr_proc, wr, __ATOMIC_RELAXED);
    __atomic_store_n(&g_wr_main, main_proc, __ATOMIC_RELAXED);
    __atomic_store_n(&g_wr_checked, 1, __ATOMIC_RELEASE);
    return wr;
}

static int parse_tid(const char *name)
{
    if (!name || !name[0]) return -1;
    int v = 0, len = 0;
    for (int i = 0; name[i]; i++) {
        if (++len > 9 || name[i] < '0' || name[i] > '9') return -1;
        v = v * 10 + (name[i] - '0');
    }
    return v > 0 ? v : -1;
}

static int match_thread_nice(const char *comm)
{
    if (!strcmp(comm, "Profile Saver")) return 15;
    if (!strcmp(comm, "autoflush") || !strncmp(comm, "BuglyThread", 11) ||
        !strncmp(comm, "WRTimeReport", 12)) return 19;
    return 999;
}

static int real_setpriority(int which, int who, int prio)
{
    static int (*real_fn)(int, int, int);
    if (!real_fn) real_fn = (int (*)(int, int, int))dlsym(RTLD_NEXT, "setpriority");
    if (real_fn) return real_fn(which, who, prio);
    errno = ENOSYS;
    return -1;
}

static int read_tid_comm(int tid, char *comm, size_t cap)
{
    if (tid <= 0 || !comm || cap < 2) return 0;
    char path[48];
    snprintf(path, sizeof(path), "/proc/self/task/%d/comm", tid);
    int cfd = (int)syscall(__NR_openat, AT_FDCWD, path, O_RDONLY | VD_O_LARGEFILE, 0);
    if (cfd < 0) return 0;
    ssize_t r = (ssize_t)syscall(__NR_read, cfd, comm, cap - 1);
    syscall(__NR_close, cfd);
    if (r <= 0) return 0;
    comm[r] = 0;
    if (comm[r - 1] == '\\n') comm[r - 1] = 0;
    return 1;
}

/* Prevent WeRead worker pools (WRNetworkPool/WRCommonPool/MPool/glide) from
 * self-deprioritizing on single-core KPW4 (which starved cover/chapter/idea
 * loading & caused HTTP 499). Clamp non-telemetry threads to nice <= 0. */
int setpriority(int which, int who, int prio)
{
    if (which == PRIO_PROCESS && prio > 0 && is_weread_proc()) {
        int saved = errno;
        int tid = (who == 0) ? (int)syscall(__NR_gettid) : who;
        char comm[32];
        if (!read_tid_comm(tid, comm, sizeof(comm)) || match_thread_nice(comm) == 999)
            prio = 0;
        errno = saved;
    }
    return real_setpriority(which, who, prio);
}

static void weread_tune_threads(long now_sec)
{
    long prev = __atomic_load_n(&g_thr_last_sec, __ATOMIC_RELAXED);
    if (prev != -100 && now_sec - prev < 5 && now_sec >= prev)
        return;
    if (!__sync_bool_compare_and_swap(&g_thr_last_sec, prev, now_sec))
        return;
    int dfd = (int)syscall(__NR_openat, AT_FDCWD, "/proc/self/task", O_RDONLY | VD_O_DIRECTORY | O_CLOEXEC, 0);
    if (dfd < 0) return;
    char dbuf[1024] __attribute__((aligned(8)));
    for (;;) {
        int nread = (int)syscall(__NR_getdents64, dfd, dbuf, sizeof(dbuf));
        if (nread <= 0) break;
        int pos = 0;
        while (pos + 19 <= nread) {
            struct vd_dirent64 *d = (struct vd_dirent64 *)(dbuf + pos);
            if (d->d_reclen < 19 || pos + (int)d->d_reclen > nread) break;
            int tid = parse_tid(d->d_name);
            if (tid > 0) {
                char comm[32];
                if (read_tid_comm(tid, comm, sizeof(comm))) {
                    int target = match_thread_nice(comm);
                    if (target != 999)
                        real_setpriority(PRIO_PROCESS, tid, target);
                }
            }
            pos += d->d_reclen;
        }
    }
    syscall(__NR_close, dfd);
}

static int write_status_atomic(const char *path, const char *msg, size_t len)
{
    char tmp[128];
    int tlen = snprintf(tmp, sizeof(tmp), "%s.tmp.%d", path, (int)getpid());
    if (tlen <= 0 || (size_t)tlen >= sizeof(tmp)) return -1;
    int fd = (int)syscall(__NR_openat, AT_FDCWD, tmp,
                          VD_O_WRONLY | O_CREAT | VD_O_TRUNC | O_NOFOLLOW | VD_O_LARGEFILE, 0644);
    if (fd < 0) return -1;
    ssize_t w = (ssize_t)syscall(__NR_write, fd, msg, len);
    syscall(__NR_close, fd);
    if (w != (ssize_t)len) {
        syscall(__NR_unlinkat, AT_FDCWD, tmp, 0);
        return -1;
    }
    if (syscall(__NR_renameat, AT_FDCWD, tmp, AT_FDCWD, path) != 0) {
        syscall(__NR_unlinkat, AT_FDCWD, tmp, 0);
        return -1;
    }
    return 0;
}

static void write_vdshim_status(size_t mb)
{
    if (!__atomic_load_n(&g_wr_main, __ATOMIC_RELAXED)) return;
    char msg[128];
    int pid = (int)getpid();
    int len = snprintf(msg, sizeof(msg), "pid=%d font_cache_mb=%u\\n",
                       pid, (unsigned int)mb);
    if (len <= 0) return;
    if ((size_t)len >= sizeof(msg)) len = (int)sizeof(msg) - 1;
    if (write_status_atomic("/data/local/tmp/vdshim.status", msg, (size_t)len) == 0)
        return;
    write_status_atomic("/data/data/com.tencent.weread.eink/cache/vdshim.status", msg, (size_t)len);
}

static void weread_tune_skia(void)
{
    if (__atomic_load_n(&g_skia_tuned, __ATOMIC_ACQUIRE)) return;
    typedef void (*set_limit_fn)(size_t);
    typedef void (*set_count_fn)(int);
    set_limit_fn fn_limit = (set_limit_fn)dlsym(RTLD_DEFAULT, "_ZN10SkGraphics17SetFontCacheLimitEj");
    if (!fn_limit) return;
    if (!__sync_bool_compare_and_swap(&g_skia_tuned, 0, 1)) return;
    size_t mb = 8u;
    const char *env = getenv("VDSHIM_SKIA_CACHE_MB");
    if (env && env[0]) {
        long v = strtol(env, NULL, 10);
        if (v >= 2 && v <= 32) mb = (size_t)v;
    }
    fn_limit(mb * 1024u * 1024u);
    set_count_fn fn_cnt = (set_count_fn)dlsym(RTLD_DEFAULT, "_ZN10SkGraphics22SetFontCacheCountLimitEi");
    if (fn_cnt) fn_cnt(16384);
    write_vdshim_status(mb);
}

static void vdshim_weread_tick(void)
{
    if (!is_weread_proc()) return;
    int saved = errno;
    struct timespec ts;
    long now = (clock_gettime(CLOCK_MONOTONIC, &ts) == 0) ? (long)ts.tv_sec : 0;
    weread_tune_skia();
    weread_tune_threads(now);
    errno = saved;
}

static int ci_eq(const char *a, const char *b, size_t n)
{
    for (size_t i = 0; i < n; i++) {
        unsigned char ca = (unsigned char)a[i], cb = (unsigned char)b[i];
        if (ca >= 'A' && ca <= 'Z') ca += 32;
        if (cb >= 'A' && cb <= 'Z') cb += 32;
        if (ca != cb) return 0;
    }
    return 1;
}

static int is_blocked_host(const char *node)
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
        if (nlen == blen && ci_eq(node, blocked[i], blen)) return 1;
        if (nlen > blen && node[nlen - blen - 1] == '.' &&
            ci_eq(node + nlen - blen, blocked[i], blen)) return 1;
    }
    return 0;
}

int getaddrinfo(const char *node, const char *service, const struct addrinfo *hints, struct addrinfo **res)
{
    if (is_weread_proc() && is_blocked_host(node)) return EAI_NONAME;
    static int (*real_fn)(const char *, const char *, const struct addrinfo *, struct addrinfo **);
    if (!real_fn) real_fn = (int (*)(const char *, const char *, const struct addrinfo *, struct addrinfo **))dlsym(RTLD_NEXT, "getaddrinfo");
    if (real_fn) return real_fn(node, service, hints, res);
    return EAI_NONAME;
}
"""

anchor = 'static const char *g_fastio_flag_path = NULL;'
assert anchor in s, 'anchor'
s = s.replace(anchor, weread_block + '\n' + anchor, 1)

# 3. Font fadvise removed (causes slow eMMC stall when opening books on KPW4)

# 4. Read fastio mode (0=off, 1=selective WAL/logs for WeRead, 2=all no-op)
old_fastio_fn = """static int fastio_enabled(void)
{
    int saved = errno;
    if (g_fastio_flag_path) {
        int on = ((int)syscall(__NR_faccessat, AT_FDCWD, g_fastio_flag_path, F_OK, 0) == 0);
        errno = saved;
        return on;
    }
    static volatile long last_sec = -100;
    static volatile int cached = 0;
    struct timespec ts;
    long now = (clock_gettime(CLOCK_MONOTONIC, &ts) == 0) ? (long)ts.tv_sec : 0;
    if (last_sec == -100 || now - last_sec >= 10 || now < last_sec) {
        cached = ((int)syscall(__NR_faccessat, AT_FDCWD, "/dev/kfb/fastio", F_OK, 0) == 0);
        last_sec = now;
    }
    errno = saved;
    return cached;
}"""
new_fastio_fn = """static int read_fastio_mode(const char *p)
{
    int fd = (int)syscall(__NR_openat, AT_FDCWD, p, O_RDONLY | VD_O_LARGEFILE, 0);
    if (fd < 0) return 0;
    char ch = '1';
    ssize_t n = (ssize_t)syscall(__NR_read, fd, &ch, 1);
    syscall(__NR_close, fd);
    if (n > 0 && ch == '2') return 2;
    if (n > 0 && ch == '0') return 0;
    return 1;
}

static int fastio_enabled(void)
{
    int saved = errno;
    if (g_fastio_flag_path) {
        int mode = read_fastio_mode(g_fastio_flag_path);
        errno = saved;
        return mode;
    }
    static volatile long last_sec = -100;
    static volatile int cached = 0;
    struct timespec ts;
    long now = (clock_gettime(CLOCK_MONOTONIC, &ts) == 0) ? (long)ts.tv_sec : 0;
    if (last_sec == -100 || now - last_sec >= 10 || now < last_sec) {
        cached = read_fastio_mode("/dev/kfb/fastio");
        last_sec = now;
    }
    errno = saved;
    return cached;
}"""
assert old_fastio_fn in s, 'old_fastio_fn'
s = s.replace(old_fastio_fn, new_fastio_fn, 1)

# 5. Selective WAL/log fsync + vdshim_weread_tick hook
old_fsync = """int fsync(int fd)
{
    if (fastio_enabled()) return fastio_check_fd(fd);"""
new_fsync = """static int is_wal_or_log_fd(int fd)
{
    char l[300];
    fd_link(fd, l, sizeof(l));
    size_t n = strlen(l);
    if (n >= 4 && !strcmp(l + n - 4, "-wal")) return 1;
    if (strstr(l, "/log/") || strstr(l, "/logs/") || strstr(l, "/BusReport/") ||
        strstr(l, "wr.log") || strstr(l, "bugly_db")) return 1;
    return 0;
}

static int fastio_should_skip(int fd)
{
    int mode = fastio_enabled();
    if (!mode) return 0;
    if (mode == 2) return 1;
    const char *sel = getenv("VDSHIM_SELECTIVE_WAL");
    if ((!sel || sel[0] != '0') && is_weread_proc())
        return is_wal_or_log_fd(fd);
    return 1;
}

int fsync(int fd)
{
    vdshim_weread_tick();
    if (fastio_should_skip(fd)) return fastio_check_fd(fd);"""
assert old_fsync in s, 'old_fsync'
s = s.replace(old_fsync, new_fsync, 1)

old_fdatasync = """int fdatasync(int fd)
{
    if (fastio_enabled()) return fastio_check_fd(fd);"""
new_fdatasync = """int fdatasync(int fd)
{
    vdshim_weread_tick();
    if (fastio_should_skip(fd)) return fastio_check_fd(fd);"""
assert old_fdatasync in s, 'old_fdatasync'
s = s.replace(old_fdatasync, new_fdatasync, 1)

dst.write_text(s)
r = subprocess.run(['diff', '-u', '/mnt/f/v/android/device/veradroid/kindle/shim/vdshim.c', str(dst)], capture_output=True, text=True)
diff_txt = r.stdout.replace('/mnt/f/v/android/device/veradroid/kindle/shim/vdshim.c', 'a/android/device/veradroid/kindle/shim/vdshim.c').replace(str(dst), 'b/android/device/veradroid/kindle/shim/vdshim.c')
pathlib.Path('/mnt/f/v/patch/mini-v4-vdshim.diff').write_text(diff_txt)
print('VDSHIM_DIFF_LEN', len(diff_txt))
