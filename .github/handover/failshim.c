// while /tmp/faildel exists, aim RTM_DELLINK at lo, which the kernel refuses to delete
#define _GNU_SOURCE
#include <dlfcn.h>
#include <string.h>
#include <unistd.h>
#include <sys/socket.h>
#include <linux/netlink.h>
#include <linux/rtnetlink.h>
ssize_t sendto(int fd, const void *p, size_t n, int f, const struct sockaddr *a, socklen_t l)
{
    static ssize_t (*real)(int, const void *, size_t, int, const struct sockaddr *, socklen_t);
    if (!real) real = dlsym(RTLD_NEXT, "sendto");
    char b[256];
    if (a && a->sa_family == AF_NETLINK && n <= sizeof b && ((const struct nlmsghdr *)p)->nlmsg_type == RTM_DELLINK && !access("/tmp/faildel", F_OK))
    {
        memcpy(b, p, n);
        ((struct ifinfomsg *)(b + NLMSG_HDRLEN))->ifi_index = 1;
        return real(fd, b, n, f, a, l);
    }
    return real(fd, p, n, f, a, l);
}
