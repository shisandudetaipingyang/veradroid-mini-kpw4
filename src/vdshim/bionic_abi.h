/* Minimal bionic ARM32 ABI header for building libvdshim.so without full AOSP sysroot */
#ifndef VDSHIM_BIONIC_ABI_H
#define VDSHIM_BIONIC_ABI_H

#include <stddef.h>
#include <stdint.h>
#include <stdarg.h>
#include <time.h>

extern volatile int *__errno(void);
#undef errno
#define errno (*__errno())

#define AT_FDCWD (-100)
#define O_RDONLY    00000000
#define O_RDWR      00000002
#define O_CREAT     00000100
#define O_EXCL      00000200
#define O_NOFOLLOW  00400000
#define O_CLOEXEC   02000000
#define F_OK 0
#define F_DUPFD 0
#define F_GETFD 1
#define F_DUPFD_CLOEXEC 1030
#define FD_CLOEXEC 1
#define RTLD_DEFAULT ((void *)0xffffffff)
#define RTLD_NEXT    ((void *)0xfffffffe)
#define PRIO_PROCESS 0
#define EPERM 1
#define ENOENT 2
#define EBADF 9
#define EEXIST 17
#define EINVAL 22
#define ENOSYS 38
#define ENOTTY 25
#define EOPNOTSUPP 95
#define ENOTSUP EOPNOTSUPP
#define EFBIG 27
#define EAI_NONAME 8

typedef int pid_t;
typedef long ssize_t;
typedef unsigned int uid_t;
typedef unsigned int mode_t;
typedef long off_t;
typedef long long off64_t;

/* Bionic ARM32 struct stat == struct stat64 (104 bytes) */
struct stat {
    unsigned long long st_dev;
    unsigned char __pad0[4];
    unsigned long __st_ino;
    unsigned int st_mode;
    unsigned int st_nlink;
    unsigned long st_uid;
    unsigned long st_gid;
    unsigned long long st_rdev;
    unsigned char __pad3[4];
    long long st_size;
    unsigned long st_blksize;
    unsigned long long st_blocks;
    unsigned long st_atime;
    unsigned long st_atime_nsec;
    unsigned long st_mtime;
    unsigned long st_mtime_nsec;
    unsigned long st_ctime;
    unsigned long st_ctime_nsec;
    unsigned long long st_ino;
};
#define stat64 stat

struct addrinfo {
    int ai_flags;
    int ai_family;
    int ai_socktype;
    int ai_protocol;
    size_t ai_addrlen;
    char *ai_canonname;
    struct sockaddr *ai_addr;
    struct addrinfo *ai_next;
};

int fstat(int fd, struct stat *buf);
int fstat64(int fd, struct stat64 *buf);
int ftruncate64(int fd, off64_t length);
void *dlsym(void *handle, const char *symbol);
long syscall(long number, ...);
pid_t getpid(void);
int setpriority(int which, int who, int prio);
int clock_gettime(clockid_t clk_id, struct timespec *tp);
int snprintf(char *str, size_t size, const char *format, ...);
char *getenv(const char *name);
int memcmp(const void *s1, const void *s2, size_t n);
void *memcpy(void *dest, const void *src, size_t n);
void *memset(void *s, int c, size_t n);
size_t strlen(const char *s);
int strcmp(const char *s1, const char *s2);
int strncmp(const char *s1, const char *s2, size_t n);
char *strcpy(char *dest, const char *src);
char *strchr(const char *s, int c);
char *strstr(const char *haystack, const char *needle);
long strtol(const char *nptr, char **endptr, int base);
unsigned long strtoul(const char *nptr, char **endptr, int base);

#include <asm/unistd.h>
#endif
