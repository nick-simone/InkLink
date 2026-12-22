#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <termios.h>

typedef struct {
    int fd;
    struct termios original;
    unsigned char packet[24];
    size_t used;
    int mcu, model;
    unsigned frames, sent;
    bool acknowledged;
} Link;

#define LINK_INIT ((Link){.fd = -1, .mcu = -1, .model = -1})

typedef enum { LinkError, LinkSilent, LinkOther, LinkActive } LinkResult;
LinkResult link_start(Link *s, const char *path, bool wakeFirst);
bool link_tick(Link *s);
void link_stop(Link *s);
