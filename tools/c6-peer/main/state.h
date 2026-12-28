#include <stdint.h>
#include <stdbool.h>

enum { max_links = 50 };

struct peer {
    uint8_t mode, counter;
    unsigned links;
    bool connected, subscribed, written;
};

static bool connect_peer(struct peer *p)
{
    if (p->connected || p->links >= max_links)
        return false;
    ++p->links;
    p->connected = true;
    return true;
}

static void disconnect_peer(struct peer *p)
{
    p->connected = p->subscribed = false;
}

static bool set_mode(struct peer *p, unsigned length, uint8_t value)
{
    if (!p->connected || p->written || length != 1 || value != 9)
        return false;
    p->mode = value;
    p->written = true;
    return true;
}

static bool tick(struct peer *p)
{
    ++p->counter;
    return p->connected && p->subscribed;
}
