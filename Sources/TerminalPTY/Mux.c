// OpenSSH multiplex v4 passes stdin, stdout and stderr as three separate
// SCM_RIGHTS messages. Only the local tty and the tab's private socket are used.
#include "TerminalPTY.h"
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <termios.h>
#include <unistd.h>

int term_mux_connect(const char *path, pid_t expected) {
    struct sockaddr_un addr = {.sun_family = AF_UNIX};
    if (strlcpy(addr.sun_path, path, sizeof(addr.sun_path)) >= sizeof(addr.sun_path)) {
        errno = ENAMETOOLONG; return -1;
    }
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int yes = 1;
    // The listener is local; never wait on a full socket or its listen queue.
    if (fcntl(fd, F_SETFD, FD_CLOEXEC) < 0 || fcntl(fd, F_SETFL, O_NONBLOCK) < 0 ||
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes)) < 0 ||
        connect(fd, (struct sockaddr *)&addr, (socklen_t)SUN_LEN(&addr)) < 0) {
        int err = errno; close(fd); errno = err; return -1;
    }
    pid_t peer = 0;
    socklen_t len = sizeof(peer);
    if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peer, &len) < 0 || peer != expected) {
        close(fd); errno = EPERM; return -1;
    }
    return fd;
}

int term_mux_stdio(int sock, int master) {
    char path[128];
    if (ioctl(master, TIOCPTYGNAME, path) < 0) return -1;
    int slave = open(path, O_RDWR | O_NOCTTY | O_CLOEXEC);
    if (slave < 0) return -1;
    char byte = 0;
    struct iovec iov = {&byte, 1};
    union { struct cmsghdr align; char buf[CMSG_SPACE(sizeof(int))]; } rights = {0};
    struct msghdr msg = {.msg_iov = &iov, .msg_iovlen = 1,
                         .msg_control = rights.buf, .msg_controllen = sizeof(rights.buf)};
    struct cmsghdr *c = CMSG_FIRSTHDR(&msg);
    c->cmsg_level = SOL_SOCKET; c->cmsg_type = SCM_RIGHTS; c->cmsg_len = CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(c), &slave, sizeof(slave));
    for (int i = 0; i < 3; ++i) {
        ssize_t n;
        do { n = sendmsg(sock, &msg, 0); } while (n < 0 && errno == EINTR);
        if (n != 1) { int err = errno; close(slave); errno = err; return -1; }
    }
    close(slave);
    return 0;
}

int term_mux_raw(int master) {
    struct termios t;
    if (tcgetattr(master, &t) < 0) return -1;
    cfmakeraw(&t);
    return tcsetattr(master, TCSANOW, &t);
}
