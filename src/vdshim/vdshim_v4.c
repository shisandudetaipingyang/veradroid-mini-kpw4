/*
 * VeraDroid shim: makes /dev/ashmem work on a kernel that has no ashmem driver.
 *
 * Many apps carry their own native code (their own sqlite CursorWindow, media code, ...) that opens /dev/ashmem
 * directly. The Kindle kernel has no such device, but memfd_create gives the same thing: an anonymous,
 * mmap-able, fd-passable memory region. This library is preloaded into every process (LD_PRELOAD exported by init);
 * it turns open("/dev/ashmem") into a memfd and answers the ashmem ioctls on those fds itself.
 * Everything else goes straight to the kernel untouched.
 *
 * Regions received from another process (binder fd passing) are recognised by their memfd name.
 * Pin/unpin (purgeable memory) always succeed with "not purged". Written for VeraDroid; Apache-2.0.
 *
 * The protection mask (ASHMEM_SET/GET_PROT_MASK) belongs to the region, not to the fd: Chromium makes a region
 * read-only (ReadOnlySharedMemoryRegion) and the process that receives it checks GET_PROT_MASK has no PROT_WRITE,
 * else CHECK-fails ("...has a wrong protection mask: it is not read-only but it should be", SIGTRAP). 番茄小说's own
 * WebView (libwebviewbytedance.so) died that way on every start, and the app then showed its own safe mode.
 * The mask is kept in the region's file mode, which every process holding the fd sees: S_ISVTX marks "mask set",
 * the "other" rwx bits are PROT_READ / PROT_WRITE / PROT_EXEC (memfd's default 0777 without S_ISVTX = rwx, as before).
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>
#include <sys/resource.h>
#include <netdb.h>

#ifndef __NR_memfd_create
#define __NR_memfd_create 385   /* ARM EABI */
#endif
#define VD_MFD_CLOEXEC 1U
#define VD_O_LARGEFILE 0400000

#if defined(__arm__)
/* ARM EABI numbers for the standalone build without <sys/syscall.h>. */
#ifndef __NR_madvise
#define __NR_madvise 220
#endif
#ifndef __NR_prctl
#define __NR_prctl 172
#endif
#define VD_MADV_FREE 8
#define VD_MADV_DONTNEED 4
#define VD_PR_SET_VMA 0x53564d41

int madvise(void *addr, size_t length, int advice)
{
    /* 4.1 lacks lazy free. The caller already permits discarding these pages. */
    if (advice == VD_MADV_FREE) advice = VD_MADV_DONTNEED;
    return (int)syscall(__NR_madvise, addr, length, advice);
}

/* ARM32 passes the four optional words in r1-r3 and on the stack. Forward
 * those slots unchanged, without walking a potentially short va_list. */
int vd_prctl(int option, unsigned long a2, unsigned long a3,
             unsigned long a4, unsigned long a5) __asm__("prctl");
int vd_prctl(int option, unsigned long a2, unsigned long a3,
             unsigned long a4, unsigned long a5)
{
    if (option == VD_PR_SET_VMA) return 0;
    return (int)syscall(__NR_prctl, option, a2, a3, a4, a5);
}
#endif

#define ASHMEM_TYPE 0x77
#define MAXFD 8192
#define VD_PROT_ALL 7          /* PROT_READ | PROT_WRITE | PROT_EXEC */
#define VD_MASK_SET 01000      /* S_ISVTX on the region's file: the low 3 mode bits hold its prot mask */
/* version tag the host tests look for in the shipped binary */
__attribute__((used)) static const char vd_shim_tag[] = "vdshim: ashmem prot masks in the file mode";

/* one byte per fd: this fd is one of our fake ashmem regions (byte-per-fd avoids bit-sharing races across threads) */
static volatile unsigned char fakefd[MAXFD];
/* prot mask per fd, only for regions whose file mode we may not change (owned by another uid): 0 = not recorded */
static volatile unsigned char fdprot[MAXFD];
static inline int is_fake(int fd) { return fd >= 0 && fd < MAXFD && fakefd[fd]; }
static inline void set_fake(int fd, int on)
{
    if (fd < 0 || fd >= MAXFD) return;
    fakefd[fd] = on ? 1 : 0;
}

/*
 * The zygote must not hold any fd it does not know about when it forks (it checks /proc/self/fd and aborts on a
 * memfd), so inside the zygote itself /dev/ashmem stays "not found" like before. Apps are forked from it and renamed
 * (setArgV0) before any of their own code runs, so they get the working version.
 */
static int in_zygote(void)
{
    char buf[48];
    int fd = (int)syscall(__NR_openat, AT_FDCWD, "/proc/self/cmdline", O_RDONLY | VD_O_LARGEFILE, 0);
    if (fd < 0) return 0;
    ssize_t n = (ssize_t)syscall(__NR_read, fd, buf, sizeof(buf) - 1);
    syscall(__NR_close, fd);
    if (n <= 0) return 0;
    buf[n] = 0;
    return !strncmp(buf, "zygote", 6) || !strncmp(buf, "/system/bin/app_process", 23) || !strncmp(buf, "-Xzygote", 8);
}

static int open_ashmem(int flags)
{
    if (in_zygote()) { errno = ENOENT; return -1; }
    int fd = (int)syscall(__NR_memfd_create, "ashmem", VD_MFD_CLOEXEC);
    if (fd < 0 && errno == ENOSYS) {
        /* kernel < 3.17 (Kindle 3.0.35): unlinked file on the host-prepared tmpfs /dev/vdshm */
        static unsigned int seq;
        char path[64];
        for (int i = 0; i < 16 && fd < 0; i++) {
            snprintf(path, sizeof(path), "/dev/vdshm/s%d-%u-%d", getpid(), __sync_fetch_and_add(&seq, 1), i);
            fd = (int)syscall(__NR_openat, AT_FDCWD, path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW | VD_O_LARGEFILE, 0600);
            if (fd >= 0) syscall(__NR_unlinkat, AT_FDCWD, path, 0);
            else if (errno != EEXIST) break;
        }
    }
    if (fd >= 0) {
        if (flags & O_CLOEXEC) { /* memfd is already close-on-exec; callers that did not ask for it keep it anyway */ }
        set_fake(fd, 1);
    }
    return fd;
}

static int is_ashmem_path(const char *p) { return p && !strcmp(p, "/dev/ashmem"); }

/*
 * Kindle 4.9 / 5.15 kernels expose /proc/net/xt_qtaguid/ctrl, causing Android's NetworkManagementService
 * to enable cellular quota bandwidth control (mBandwidthControlEnabled = true). Kindle kernels lack Android's
 * netfilter xt_owner / xt_quota2 / ip6tables chains, so every NetworkPolicyManagerService whitelist update
 * ("bandwidth addniceapps <uid>") fails with "400 Bandwidth command failed", spamming 70+ system_server_wtf
 * dropbox dumps per session. Hiding /proc/net/xt_qtaguid/ctrl makes NetworkManagementService cleanly skip
 * bandwidth control ("not enabling bandwidth control") with zero WTFs and zero wasted iptables forks.
 */
static int is_qtaguid_ctrl(const char *p)
{
    return p && p[0] == '/' && p[1] == 'p' && !strcmp(p, "/proc/net/xt_qtaguid/ctrl");
}

static int do_openat(int dirfd, const char *path, int flags, mode_t mode)
{
    if (is_ashmem_path(path)) return open_ashmem(flags);
    if (is_qtaguid_ctrl(path)) { errno = ENOENT; return -1; }
    return (int)syscall(__NR_openat, dirfd, path, flags | VD_O_LARGEFILE, mode);
}

int access(const char *path, int mode)
{
    if (is_qtaguid_ctrl(path)) { errno = ENOENT; return -1; }
    static int (*real_fn)(const char *, int);
    if (!real_fn) real_fn = (int (*)(const char *, int))dlsym(RTLD_NEXT, "access");
    if (real_fn) return real_fn(path, mode);
    return (int)syscall(__NR_faccessat, AT_FDCWD, path, mode, 0);
}

int faccessat(int dirfd, const char *path, int mode, int flags)
{
    if (is_qtaguid_ctrl(path)) { errno = ENOENT; return -1; }
    static int (*real_fn)(int, const char *, int, int);
    if (!real_fn) real_fn = (int (*)(int, const char *, int, int))dlsym(RTLD_NEXT, "faccessat");
    if (real_fn) return real_fn(dirfd, path, mode, flags);
    return (int)syscall(__NR_faccessat, dirfd, path, mode, flags);
}

int open(const char *path, int flags, ...)
{
    mode_t mode = 0;
    if (flags & (O_CREAT | 020000000 /* O_TMPFILE */)) { va_list ap; va_start(ap, flags); mode = (mode_t)va_arg(ap, int); va_end(ap); }
    return do_openat(AT_FDCWD, path, flags, mode);
}

int open64(const char *path, int flags, ...)
{
    mode_t mode = 0;
    if (flags & (O_CREAT | 020000000)) { va_list ap; va_start(ap, flags); mode = (mode_t)va_arg(ap, int); va_end(ap); }
    return do_openat(AT_FDCWD, path, flags, mode);
}

int openat(int dirfd, const char *path, int flags, ...)
{
    mode_t mode = 0;
    if (flags & (O_CREAT | 020000000)) { va_list ap; va_start(ap, flags); mode = (mode_t)va_arg(ap, int); va_end(ap); }
    return do_openat(dirfd, path, flags, mode);
}

/* with _FORTIFY_SOURCE the compiler calls these instead of open()/openat() */
int __open_2(const char *path, int flags) { return do_openat(AT_FDCWD, path, flags, 0); }
int __openat_2(int dirfd, const char *path, int flags) { return do_openat(dirfd, path, flags, 0); }

int close(int fd)
{
    set_fake(fd, 0);
    if (fd >= 0 && fd < MAXFD) fdprot[fd] = 0;
    return (int)syscall(__NR_close, fd);
}

static void copy_prot(int from, int to)
{
    if (to >= 0 && to < MAXFD) fdprot[to] = (from >= 0 && from < MAXFD) ? fdprot[from] : 0;
}

int dup(int fd)
{
    int n = (int)syscall(__NR_dup, fd);
    if (n >= 0) { set_fake(n, is_fake(fd)); copy_prot(fd, n); }
    return n;
}

int dup2(int fd, int fd2)
{
    int n = (int)syscall(__NR_dup2, fd, fd2);
    if (n >= 0 && n != fd) { set_fake(n, is_fake(fd)); copy_prot(fd, n); }
    return n;
}

int dup3(int fd, int fd2, int flags)
{
    int n = (int)syscall(__NR_dup3, fd, fd2, flags);
    if (n >= 0) { set_fake(n, is_fake(fd)); copy_prot(fd, n); }
    return n;
}

/* Like prctl above, forward the ARM EABI r2 word unchanged. Two-argument
 * calls have no variadic argument to consume. The kernel ignores r2 then. */
int vd_fcntl(int fd, int cmd, unsigned long arg) __asm__("fcntl");
int vd_fcntl(int fd, int cmd, unsigned long arg)
{
    static int (*real_fn)(int, int, ...);
    if (!real_fn) real_fn = (int (*)(int, int, ...))dlsym(RTLD_NEXT, "fcntl");
    int n;
    if (real_fn) n = real_fn(fd, cmd, arg);
    else {
#ifdef __NR_fcntl64
        n = (int)syscall(__NR_fcntl64, fd, cmd, arg);
#else
        n = (int)syscall(__NR_fcntl, fd, cmd, arg);
#endif
    }
    if ((cmd == F_DUPFD
#ifdef F_DUPFD_CLOEXEC
         || cmd == F_DUPFD_CLOEXEC
#endif
        ) && n >= 0) {
        set_fake(n, is_fake(fd));
        copy_prot(fd, n);
    }
    return n;
}

/* the fd's target as /proc shows it, e.g. "/memfd:ashmem-1294 (deleted)"; "" on error */
static void fd_link(int fd, char *buf, size_t len)
{
    if (!buf || len == 0) return;
    if (fd < 0) { buf[0] = 0; return; }
    char p[32];
    if (fd < 10000) {
        static const char prefix[] = "/proc/self/fd/";
        char *q = p;
        for (size_t i = 0; i < sizeof(prefix) - 1; i++) *q++ = prefix[i];
        if (fd >= 1000) *q++ = (char)('0' + (fd / 1000));
        if (fd >= 100) *q++ = (char)('0' + ((fd / 100) % 10));
        if (fd >= 10) *q++ = (char)('0' + ((fd / 10) % 10));
        *q++ = (char)('0' + (fd % 10));
        *q = 0;
    } else {
        snprintf(p, sizeof(p), "/proc/self/fd/%d", fd);
    }
    ssize_t n = (ssize_t)syscall(__NR_readlinkat, AT_FDCWD, p, buf, len - 1);
    buf[n > 0 ? n : 0] = 0;
}

#define MEMFD_PFX "/memfd:ashmem"
#define DELETED_SFX " (deleted)"

/*
 * Is fd one of "our" ashmem regions? Those we opened ourselves are in the bitmap. Regions created in another process
 * (by this shim or by libcutils' ashmem_create_region, both memfds named "ashmem…") and received over binder, or
 * inherited / dup'd behind our back, are recognised by their /proc name and cached. Only called for ashmem-type ioctls.
 */
static int is_ashmem_fd(int fd)
{
    if (is_fake(fd)) return 1;
    if (fd < 0 || fd >= MAXFD) return 0;
    char l[300];
    fd_link(fd, l, sizeof(l));
    if (strncmp(l, MEMFD_PFX, sizeof(MEMFD_PFX) - 1) && strncmp(l, "/dev/vdshm/", 11)) return 0;
    set_fake(fd, 1);
    return 1;
}

/*
 * ASHMEM_SET_NAME: a memfd's name is fixed at creation, so while the region is still empty swap in a fresh memfd
 * called "ashmem-<name>" under the same fd number. Then every process the fd reaches reads the name back from /proc
 * (MMKV checks it against its mmapID). Best effort: on any problem the old unnamed region stays, as before.
 */
static int get_prot(int fd);
static int set_prot(int fd, unsigned long prot);

static int set_name(int fd, const char *name)
{
    char l[300], nm[256];
    struct stat st;
    if (!name) return 0;
    fd_link(fd, l, sizeof(l));
    if (strncmp(l, "/memfd:", 7)) return 0;                       /* /dev/vdshm fallback: no names */
    if (fstat(fd, &st) < 0 || st.st_size != 0) return 0;         /* real ashmem: EINVAL once mapped; keep data */
    int cur_prot = get_prot(fd);
    snprintf(nm, sizeof(nm), "ashmem-%.200s", name);
    int n = (int)syscall(__NR_memfd_create, nm, VD_MFD_CLOEXEC);
    if (n < 0) return 0;
    int fl = (int)syscall(__NR_fcntl, fd, F_GETFD);
    int replaced = (fl >= 0 && (int)syscall(__NR_dup3, n, fd, (fl & FD_CLOEXEC) ? O_CLOEXEC : 0) >= 0);
    syscall(__NR_close, n);
    if (replaced && cur_prot >= 0 && cur_prot != VD_PROT_ALL) {
        if (fd >= 0 && fd < MAXFD) fdprot[fd] = 0;
        set_prot(fd, (unsigned long)cur_prot);
    }
    return 0;
}

/* ASHMEM_GET_NAME: name from /proc (memfd "ashmem-<name>"); unnamed regions read "dev/ashmem" like the real driver */
static void get_name(int fd, char *out)
{
    char l[300];
    fd_link(fd, l, sizeof(l));
    size_t n = strlen(l), sl = sizeof(DELETED_SFX) - 1;
    if (n >= sl && !strcmp(l + n - sl, DELETED_SFX)) l[n -= sl] = 0;
    if (!strncmp(l, MEMFD_PFX "-", sizeof(MEMFD_PFX)) && l[sizeof(MEMFD_PFX)]) {
        snprintf(out, 256, "%.255s", l + sizeof(MEMFD_PFX));
        return;
    }
    strcpy(out, "dev/ashmem");
}

/* ASHMEM_GET_PROT_MASK: from the region's file mode (see the top), else what this process recorded, else rwx */
static int get_prot(int fd)
{
    struct stat st;
    if (fd >= 0 && fd < MAXFD && fdprot[fd]) return fdprot[fd] & VD_PROT_ALL;
    if (fstat(fd, &st) < 0) return -1;
    if (st.st_mode & VD_MASK_SET) return (int)(st.st_mode & VD_PROT_ALL);
    return VD_PROT_ALL;
}

/* ASHMEM_SET_PROT_MASK: like the driver, a mask can only lose bits (EINVAL otherwise). Kept in the file mode so the
 * processes the fd is sent to see it; if this process may not chmod the region, only this process remembers it. */
static int set_prot(int fd, unsigned long prot)
{
    struct stat st;
    int cur = get_prot(fd);
    if (cur < 0) return -1;
    if ((prot & ~(unsigned long)VD_PROT_ALL) || (prot & ~(unsigned long)cur)) { errno = EINVAL; return -1; }
    if (fstat(fd, &st) < 0) return -1;
    mode_t m = (st.st_mode & 0770) | VD_MASK_SET | (mode_t)prot;
    if ((int)syscall(__NR_fchmod, fd, m) == 0) {
        if (fd < MAXFD) fdprot[fd] = 0;
        return 0;
    }
    if (fd < MAXFD) { fdprot[fd] = (unsigned char)(0x80 | prot); return 0; }
    return -1;
}

int vd_ioctl(int fd, int req, void *arg) __asm__("ioctl");
int vd_ioctl(int fd, int req, void *arg)
{
    if ((((unsigned)req >> 8) & 0xff) == ASHMEM_TYPE && is_ashmem_fd(fd)) {
        switch ((unsigned)req & 0xff) {
        case 1: return set_name(fd, (const char *)arg);       /* SET_NAME */
        case 2: if (arg) get_name(fd, (char *)arg); return 0; /* GET_NAME */
        case 3: return (int)syscall(__NR_ftruncate, fd, (long)(size_t)arg) < 0 ? -1 : 0;   /* SET_SIZE */
        case 4: { struct stat st; if (fstat(fd, &st) < 0) return -1; return (int)st.st_size; }   /* GET_SIZE */
        case 5: return set_prot(fd, (unsigned long)(size_t)arg);   /* SET_PROT_MASK */
        case 6: return get_prot(fd);                        /* GET_PROT_MASK */
        case 7: return 0;                                   /* PIN */
        case 8: return 0;                                   /* UNPIN */
        case 9: return 0;                                   /* GET_PIN_STATUS: ASHMEM_IS_PINNED */
        case 10: return 0;                                  /* PURGE_ALL_CACHES */
        default: errno = ENOTTY; return -1;
        }
    }
    return (int)syscall(__NR_ioctl, fd, req, arg);
}

/*
 * Linux 3.0.35 ext3 (PW2 / PW3) has no fallocate() support (returns EOPNOTSUPP / ENOTSUP).
 * Android 7.1's PackageInstallerSession calls Os.posix_fallocate() for every APK install
 * (pm install / cmd package install -S), failing with "posix_fallocate failed: ENOTSUP".
 * Fall back to ftruncate64() when extending the file so APK installs work seamlessly on ext3.
 */
static int vd_falloc_fallback(int fd, int64_t offset, int64_t len)
{
    if (offset < 0 || len <= 0) return EINVAL;
    int64_t end = offset + len;
    if (end < offset) return EFBIG;
    struct stat64 st;
    if (fstat64(fd, &st) < 0) return errno;
    if (end > st.st_size) {
        if (ftruncate64(fd, (off64_t)end) < 0) return errno;
    }
    return 0;
}

int posix_fallocate(int fd, off_t offset, off_t len)
{
    static int (*real_fn)(int, off_t, off_t);
    if (!real_fn) real_fn = (int (*)(int, off_t, off_t))dlsym(RTLD_NEXT, "posix_fallocate");
    int rc = real_fn ? real_fn(fd, offset, len) : ENOSYS;
    if (rc == EOPNOTSUPP || rc == ENOTSUP || rc == ENOSYS)
        return vd_falloc_fallback(fd, (int64_t)offset, (int64_t)len);
    return rc;
}

int posix_fallocate64(int fd, off64_t offset, off64_t len)
{
    static int (*real_fn)(int, off64_t, off64_t);
    if (!real_fn) real_fn = (int (*)(int, off64_t, off64_t))dlsym(RTLD_NEXT, "posix_fallocate64");
    int rc = real_fn ? real_fn(fd, offset, len) : ENOSYS;
    if (rc == EOPNOTSUPP || rc == ENOTSUP || rc == ENOSYS)
        return vd_falloc_fallback(fd, (int64_t)offset, (int64_t)len);
    return rc;
}

int fallocate(int fd, int mode, off_t offset, off_t len)
{
    static int (*real_fn)(int, int, off_t, off_t);
    if (!real_fn) real_fn = (int (*)(int, int, off_t, off_t))dlsym(RTLD_NEXT, "fallocate");
    int rc = real_fn ? real_fn(fd, mode, offset, len) : (errno = ENOSYS, -1);
    if (rc < 0 && mode == 0 && (errno == EOPNOTSUPP || errno == ENOTSUP || errno == ENOSYS)) {
        int e = vd_falloc_fallback(fd, (int64_t)offset, (int64_t)len);
        if (e == 0) return 0;
        errno = e;
        return -1;
    }
    return rc;
}

int fallocate64(int fd, int mode, off64_t offset, off64_t len)
{
    static int (*real_fn)(int, int, off64_t, off64_t);
    if (!real_fn) real_fn = (int (*)(int, int, off64_t, off64_t))dlsym(RTLD_NEXT, "fallocate64");
    int rc = real_fn ? real_fn(fd, mode, offset, len) : (errno = ENOSYS, -1);
    if (rc < 0 && mode == 0 && (errno == EOPNOTSUPP || errno == ENOTSUP || errno == ENOSYS)) {
        int e = vd_falloc_fallback(fd, (int64_t)offset, (int64_t)len);
        if (e == 0) return 0;
        errno = e;
        return -1;
    }
    return rc;
}

/*
 * Mode 1 skips disposable cache/log writes only. Mode 2 also bypasses
 * database and filesystem barriers and may lose data on power failure.
 * Set VDSHIM_FASTIO_FLAG in tests to override the flag path without the 10s cache.
 */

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
static volatile int g_thr_scans = 0;
static volatile long g_wr_tick_last_sec = -100;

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
    if (comm[r - 1] == '\n') comm[r - 1] = 0;
    return 1;
}

/* Per-thread classification cache for setpriority() hot path.
 * Avoids re-opening/reading/closing /proc/self/task/<tid>/comm on repeated calls
 * from the same thread; automatically invalidates if tid != cached_tid (including post-fork).
 * On Android ARM32 GCC 4.9, __thread lowers to libgcc emutls (pulling @LIBC_PRIVATE + malloc),
 * so use a lock-free direct-mapped 64-slot atomic cache (pure @LIBC, zero sdiv/udiv). */
#if !defined(__ANDROID__)
static __thread int tls_prio_tid = 0;
static __thread int tls_prio_class = 0;

static int classify_thread_cached(int tid)
{
    if (tid > 0 && tid == tls_prio_tid && tls_prio_class != 0)
        return tls_prio_class;
    char comm[32];
    if (!read_tid_comm(tid, comm, sizeof(comm)))
        return 999;
    int cls = match_thread_nice(comm);
    tls_prio_tid = tid;
    tls_prio_class = cls;
    return cls;
}
#else
#define VD_TID_CACHE_MASK 63u
static volatile uint32_t g_tid_prio_cache[VD_TID_CACHE_MASK + 1u];

static int classify_thread_cached(int tid)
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
    int cls = match_thread_nice(comm);
    if (tid > 0 && (uint32_t)tid < (1u << 30)) {
        uint32_t code = (cls == 15) ? 2u : ((cls == 19) ? 3u : 1u);
        uint32_t idx = (uint32_t)tid & VD_TID_CACHE_MASK;
        __atomic_store_n(&g_tid_prio_cache[idx], ((uint32_t)tid << 2) | code, __ATOMIC_RELAXED);
    }
    return cls;
}
#endif

/* Prevent WeRead worker pools (WRNetworkPool/WRCommonPool/MPool/glide) from
 * self-deprioritizing on single-core KPW4 (which starved cover/chapter/idea
 * loading & caused HTTP 499). Clamp non-telemetry threads to nice <= 0. */
int setpriority(int which, int who, int prio)
{
    if (which == PRIO_PROCESS && prio > 0 && is_weread_proc()) {
        int saved = errno;
        int tid = (who == 0) ? (int)syscall(__NR_gettid) : who;
        if (classify_thread_cached(tid) == 999)
            prio = 0;
        errno = saved;
    }
    return real_setpriority(which, who, prio);
}

static void weread_tune_threads(long now_sec)
{
    long prev = __atomic_load_n(&g_thr_last_sec, __ATOMIC_RELAXED);
    int scans = __atomic_load_n(&g_thr_scans, __ATOMIC_RELAXED);
    long period = (scans < 2) ? 10 : 30;
    if (prev != -100 && now_sec - prev < period && now_sec >= prev)
        return;
    if (!__sync_bool_compare_and_swap(&g_thr_last_sec, prev, now_sec))
        return;
    __atomic_store_n(&g_thr_scans, scans < 2 ? scans + 1 : 2, __ATOMIC_RELAXED);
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
    int len = snprintf(msg, sizeof(msg), "pid=%d font_cache_mb=%u\n",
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
    long prev = __atomic_load_n(&g_wr_tick_last_sec, __ATOMIC_RELAXED);
    if (prev != -100 && now == prev) {
        errno = saved;
        return;
    }
    __atomic_store_n(&g_wr_tick_last_sec, now, __ATOMIC_RELAXED);
    weread_tune_skia();
    weread_tune_threads(now);
    errno = saved;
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

static int is_blocked_host(const char *node)
{
    if (!node || !node[0]) return 0;
    size_t nlen = strlen(node);
    while (nlen > 0 && node[nlen - 1] == '.') nlen--;
    /* O(1) pre-filter: shortest blocked suffix is "bugly.qq.com" (12 bytes) and all end with ".com". */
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
        /* Direct O(1) jump on the unique char immediately before ".qq.com". */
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

int getaddrinfo(const char *node, const char *service, const struct addrinfo *hints, struct addrinfo **res)
{
    if (is_weread_proc() && is_blocked_host(node)) return EAI_NONAME;
    static int (*real_fn)(const char *, const char *, const struct addrinfo *, struct addrinfo **);
    if (!real_fn) real_fn = (int (*)(const char *, const char *, const struct addrinfo *, struct addrinfo **))dlsym(RTLD_NEXT, "getaddrinfo");
    if (real_fn) return real_fn(node, service, hints, res);
    return EAI_NONAME;
}

static const char *g_fastio_flag_path = NULL;

__attribute__((constructor))
static void vdshim_init(void)
{
    const char *env = getenv("VDSHIM_FASTIO_FLAG");
    g_fastio_flag_path = (env && env[0]) ? env : NULL;
}

static int read_fastio_mode(const char *p)
{
    int fd = (int)syscall(__NR_openat, AT_FDCWD, p, O_RDONLY | VD_O_LARGEFILE, 0);
    if (fd < 0) return 0;
    char ch = '1';
    ssize_t n = (ssize_t)syscall(__NR_read, fd, &ch, 1);
    syscall(__NR_close, fd);
    if (n > 0 && ch == '2') return 2;
    return n == 1 && ch == '1';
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
    if (last_sec == -100 || now - last_sec >= (cached ? 10 : 1) || now < last_sec) {
        cached = read_fastio_mode("/dev/kfb/fastio");
        last_sec = now;
    }
    errno = saved;
    return cached;
}

static int fastio_check_fd(int fd)
{
    int saved = errno;
    if (fd < 0 || (int)syscall(__NR_fcntl, fd, F_GETFD) < 0) {
        errno = EBADF;
        return -1;
    }
    errno = saved;
    return 0;
}

static int disposable_fd(int fd)
{
    char l[300];
    fd_link(fd, l, sizeof(l));
    size_t n = strlen(l);
    if (!n || n == sizeof(l) - 1) return 0;
    if (strncmp(l, "/data/user/", 11) && strncmp(l, "/data/data/", 11) &&
        strncmp(l, "/storage/emulated/", 18) && strncmp(l, "/data/media/", 12)) return 0;
    /* Bugly crash telemetry DB is pruned at boot; never stall book-open on double-loop eMMC fsync. */
    if (strstr(l, "/bugly_db_")) return 1;
    if (strstr(l, "/databases/") ||
        strstr(l, ".db") || strstr(l, ".sqlite") || strstr(l, "leveldb") ||
        strstr(l, "-wal") || strstr(l, "-journal") || strstr(l, "-shm")) return 0;
    return strstr(l, "/cache/") || strstr(l, "/code_cache/") ||
           strstr(l, "/log/") || strstr(l, "/logs/") || strstr(l, "/BusReport/") ||
           strstr(l, "/files/xlog/") || strstr(l, "/files/tlog/") ||
           strstr(l, "/files/bugly/") || strstr(l, "/app_bugly/") ||
           strstr(l, "/files/beacon/") || strstr(l, "/files/mars/") ||
           strstr(l, "/app_webview/") || strstr(l, "/app_textures/") ||
           strstr(l, "/files/image") || strstr(l, "/files/cover") ||
           strstr(l, "/files/glide") || strstr(l, "/files/fresco") ||
           strstr(l, "/files/temp/") || strstr(l, "/files/tmp/") ||
           (n >= 7 && !strcmp(l + n - 7, "/wr.log"));
}

static int fastio_should_skip(int fd)
{
    int mode = fastio_enabled();
    if (!mode) return 0;
    if (mode == 2) return 1;
    int saved = errno;
    int skip = disposable_fd(fd);
    errno = saved;
    return skip;
}

int fsync(int fd)
{
    vdshim_weread_tick();
    if (fastio_should_skip(fd)) return fastio_check_fd(fd);
    static int (*real_fn)(int);
    if (!real_fn) real_fn = (int (*)(int))dlsym(RTLD_NEXT, "fsync");
    if (real_fn) return real_fn(fd);
    return (int)syscall(__NR_fsync, fd);
}

int fdatasync(int fd)
{
    vdshim_weread_tick();
    if (fastio_should_skip(fd)) return fastio_check_fd(fd);
    static int (*real_fn)(int);
    if (!real_fn) real_fn = (int (*)(int))dlsym(RTLD_NEXT, "fdatasync");
    if (real_fn) return real_fn(fd);
    return (int)syscall(__NR_fdatasync, fd);
}

int syncfs(int fd)
{
    if (fastio_enabled() == 2) return fastio_check_fd(fd);
    static int (*real_fn)(int);
    if (!real_fn) real_fn = (int (*)(int))dlsym(RTLD_NEXT, "syncfs");
    if (real_fn) return real_fn(fd);
#ifdef __NR_syncfs
    return (int)syscall(__NR_syncfs, fd);
#else
    errno = ENOSYS;
    return -1;
#endif
}
