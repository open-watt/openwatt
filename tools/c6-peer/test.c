#include <assert.h>
#include "main/state.h"

int main(void)
{
    struct peer p = { .mode = 7 };
    assert(!set_mode(&p, 1, 9));
    assert(connect_peer(&p) && !connect_peer(&p));
    assert(!set_mode(&p, 1, '9') && !set_mode(&p, 2, 9) && p.mode == 7);
    assert(set_mode(&p, 1, 9) && p.mode == 9 && !set_mode(&p, 1, 9));
    p.subscribed = true;
    p.counter = 255;
    assert(tick(&p) && p.counter == 0);
    disconnect_peer(&p);
    assert(!tick(&p) && connect_peer(&p) && p.mode == 9 && !tick(&p));
    p.subscribed = true;
    assert(tick(&p) && p.counter == 3);
    disconnect_peer(&p);
    while (p.links < max_links) {
        assert(connect_peer(&p));
        disconnect_peer(&p);
    }
    assert(!connect_peer(&p));
}
