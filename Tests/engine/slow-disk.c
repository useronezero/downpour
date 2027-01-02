// A disk that takes its time to write down what it has been given, or has gone by then. run.mjs loads this into downpour-cli.
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <unistd.h>

static atomic_int lines;
static ssize_t counting_write(int file, const void *data, size_t size) {
    if (file == STDERR_FILENO) lines++;
    return write(file, data, size);
}

static int slow_fcntl(int file, int what, ...) {
    va_list rest;
    va_start(rest, what);
    void *p = va_arg(rest, void *);
    va_end(rest);
    if (what != F_BARRIERFSYNC) return fcntl(file, what, p);
    if (getenv("DISK_HAS_GONE")) { errno = EIO; return -1; }
    // It takes until somebody has said how far the download is, but not for ever.
    int before = lines;
    for (int i = 0; i < 1000 && lines == before; i++) usleep(10000);
    if (lines == before) write(STDERR_FILENO, "not a word\n", 11);
    return 0;
}

__attribute__((used, section("__DATA,__interpose"))) static const struct { const void *ours, *theirs; } swapped[] = { { slow_fcntl, fcntl }, { counting_write, write } };
