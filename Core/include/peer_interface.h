#ifndef LINGJU_PEER_INTERFACE_H
#define LINGJU_PEER_INTERFACE_H
#ifdef __APPLE__
#include <sys/types.h>
#include <sys/socket.h>
#include <sys/ioctl.h>
#include <net/if.h>
#include <netinet/in.h>
#include <netinet6/in6_var.h>
#include <string.h>
#include <unistd.h>

// Read address lifetime flags only. This datagram descriptor is never bound
// or connected; the query neither sends traffic nor changes the interface.
static inline int lj_ipv6_address_kind(const char *name, const struct sockaddr *address) {
    if (!name || !address || address->sa_family != AF_INET6 ||
        address->sa_len < sizeof(struct sockaddr_in6)) return -1;
    struct in6_ifreq query = {0};
    if (strlcpy(query.ifr_name, name, sizeof(query.ifr_name)) >= sizeof(query.ifr_name)) return -1;
    memcpy(&query.ifr_ifru.ifru_addr, address, sizeof(struct sockaddr_in6));
    int fd = socket(AF_INET6, SOCK_DGRAM, 0);
    if (fd < 0) return -1;
    int rc = ioctl(fd, SIOCGIFAFLAG_IN6, &query);
    close(fd);
    if (rc != 0) return -1;
    int flags = query.ifr_ifru.ifru_flags6;
    if (flags & (IN6_IFF_DEPRECATED | IN6_IFF_NOTREADY | IN6_IFF_DETACHED | IN6_IFF_ANYCAST)) return 0;
    return (flags & IN6_IFF_TEMPORARY) ? 2 : 1;
}
#endif
#endif
