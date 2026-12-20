#ifndef DUVEL_BRIDGE_H
#define DUVEL_BRIDGE_H

#include <stdbool.h>
#include <stdint.h>
#include <mpv/client.h>
#include <mpv/stream_cb.h>
#include "AppleReader.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct DuvelSurface DuvelSurface;

#if defined(__APPLE__)
#define DUVEL_EXPORT __attribute__((visibility("default")))
#else
#define DUVEL_EXPORT
#endif

DUVEL_EXPORT DuvelSurface *duvel_create(void *layer);
DUVEL_EXPORT void duvel_update(DuvelSurface *surface, int width, int height,
                               double scale, uint32_t displayID,
                               double refreshHz, bool visible);
DUVEL_EXPORT void duvel_release(DuvelSurface *surface);
DUVEL_EXPORT uint64_t duvel_frames(DuvelSurface *surface);

#ifdef __cplusplus
}
#endif

#endif
