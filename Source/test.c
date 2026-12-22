// Portable harness for the serial worker. Takes a pseudo-terminal slave.
#include "link.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>
int main(int argc, char *argv[]) {
    assert(argc == 3);
    Link s = LINK_INIT;
    const char *mode = argv[2];
    LinkResult result = link_start(&s, argv[1], !strcmp(mode, "wake"));
    if (!strcmp(mode, "silent") || !strcmp(mode, "corrupt")) {
        assert(result == LinkSilent && s.sent == 0 && s.fd == -1);
    } else if (!strcmp(mode, "other")) {
        assert(result == LinkOther && s.sent == 0 && s.fd == -1);
    } else if (!strcmp(mode, "drop")) {
        assert(result == LinkError && s.fd == -1);
    } else {
        assert(result == LinkActive && s.fd >= 0);
        assert(s.mcu == 0x31 && s.model == 2 && s.acknowledged);
        assert(link_tick(&s));
        assert(s.sent == (!strcmp(mode, "wake") ? 3u : 2u));
    }
    link_stop(&s);
    assert(s.fd == -1);
    assert(!link_tick(&s));
    puts("OK");
}
