// Independent implementation of the Paperlike serial exchange.
// All operations run on a single worker queue.
#include "link.h"
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <string.h>
#include <sys/ioctl.h>
#include <time.h>
#include <unistd.h>

static const char firmware[] = "5FF50A10000000000000A0FA";
static const char model[]    = "5FF50A13000000000000A0FA";
static const char awake[]    = "5FF52001000000000000A0FA";
_Static_assert(sizeof firmware == 25 && sizeof model == 25 && sizeof awake == 25,
               "Frames are 24 ASCII characters with no terminator on the wire");

static int hex(unsigned char c) { return c <= '9' ? c-'0' : c-'A'+10; }

static void ingest(Link *s, unsigned char c) {
    unsigned char *p = s->packet;
    if (!isxdigit(c)) { s->used = 0; return; }
    p[s->used++] = (unsigned char)toupper(c);
    if (s->used < 24) return;
    if (memcmp(p, "5FF5", 4) || memcmp(p+20, "A0FA", 4)) {
        memmove(p, p+1, 23);
        s->used = 23;
        return;
    }
    s->used = 0;
    s->frames++;
    if (!memcmp(p+4, "F020", 4)) s->acknowledged = true;
    if (memcmp(p+4, "F00A", 4) && memcmp(p+4, "000A", 4)) return;
    int value = 16*hex(p[10])+hex(p[11]);
    if (!memcmp(p+8, "10", 2)) s->mcu = value;
    if (!memcmp(p+8, "13", 2)) s->model = value;
}

static long long millis(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

// Bound each wait even if USB disappears, stalls or delivers a continuous stream.
static bool exchange(Link *s, const char *frame, int waitMS) {
    long long end = millis() + 300;
    size_t pos = 0;
    while (pos < 24) {
        if (millis() >= end) { errno = ETIMEDOUT; return false; }
        ssize_t n = write(s->fd, frame+pos, 24-pos);
        if (n > 0) pos += (size_t)n;
        else if (n < 0 && errno != EINTR && errno != EAGAIN) return false;
        else usleep(5000);
    }
    if (frame == awake) s->sent++;
    end = millis() + waitMS;
    for (;;) {
        int left = (int)(end - millis());
        if (left <= 0) return true;
        struct pollfd event = { .fd=s->fd, .events=POLLIN };
        int r = poll(&event, 1, left);
        if (!r) return true;
        if (r < 0 && errno == EINTR) continue;
        if (r < 0) return false;
        if (event.revents & (POLLERR | POLLHUP | POLLNVAL)) { errno=EIO; return false; }
        unsigned char buf[256];
        ssize_t n = read(s->fd, buf, sizeof buf);
        if (n < 0 && errno != EINTR && errno != EAGAIN) return false;
        if (!n) usleep(5000);
        for (ssize_t i=0; i<n; i++) ingest(s, buf[i]);
    }
}

void link_stop(Link *s) {
    if (s->fd < 0) return;
    int saved = errno;
    tcsetattr(s->fd, TCSANOW, &s->original);
    close(s->fd);
    s->fd = -1;
    errno = saved;
}

static bool setup(Link *s, const char *path) {
    int fd = open(path, O_RDWR | O_NOCTTY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) return false;
    if (ioctl(fd, TIOCEXCL) < 0 || tcgetattr(fd, &s->original) < 0) {
        int saved = errno;
        close(fd);
        errno = saved;
        return false;
    }
    s->fd = fd;
    struct termios t = s->original;
    cfmakeraw(&t);
    t.c_cflag = CS8 | CLOCAL | CREAD;
    t.c_cc[VMIN] = 0;
    t.c_cc[VTIME] = 0;
    if (cfsetispeed(&t, B115200) || cfsetospeed(&t, B115200) ||
        tcsetattr(fd, TCSANOW, &t)) return false;
    int clear = TIOCM_DTR | TIOCM_RTS;
    (void)ioctl(fd, TIOCMBIC, &clear);
    usleep(230000);
    (void)tcflush(fd, TCIFLUSH);
    return true;
}

static bool knownMCU(int m) {
    return m == 0x10 || m == 0x11 || m == 0x30 || m == 0x31;
}

LinkResult link_start(Link *s, const char *path, bool wakeFirst) {
    link_stop(s);
    *s = LINK_INIT;
    LinkResult result = LinkError;
    if (!setup(s, path)) goto done;
    // A user can explicitly request a wake-first attempt on a silent device.
    if (wakeFirst && !exchange(s, awake, 300)) goto done;
    for (int attempt=0; attempt<2; attempt++) {
        if (!exchange(s, firmware, 150) || !exchange(s, model, 350)) goto done;
        if (s->model >= 0 && s->mcu >= 0) break;
    }
    if (s->model >= 0 && s->model != 1 && s->model != 2) {
        result = LinkOther;
        goto done;
    }
    if (s->model < 0 && !knownMCU(s->mcu) && !(wakeFirst && s->acknowledged)) {
        result = LinkSilent;
        goto done;
    }
    if (!exchange(s, awake, 200)) goto done;
    return LinkActive;
done:
    link_stop(s);
    return result;
}

bool link_tick(Link *s) {
    if (s->fd < 0) { errno = EBADF; return false; }
    return exchange(s, awake, 100);
}
