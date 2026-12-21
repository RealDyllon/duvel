/*
 * Embedded macOS Vulkan context for Duvel.
 * Based on mpv's video/out/vulkan/context_mac.m (LGPL-2.1-or-later).
 */

#import <QuartzCore/QuartzCore.h>
#import <CoreVideo/CoreVideo.h>

#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>

#include "Bridge.h"
#include "options/options.h"
#include "osdep/timer.h"
#include "video/out/gpu/context.h"
#include "video/out/vo.h"

#include "common.h"
#include "context.h"
#include "utils.h"

struct duvel_vsync {
    int64_t time;
    int64_t duration;
};

struct DuvelSurface {
    pthread_mutex_t lock;
    pthread_mutex_t link_lock;
    CAMetalLayer *layer;
    CVDisplayLinkRef display_link;
    int width;
    int height;
    double scale;
    uint32_t display_id;
    double refresh_hz;
    bool visible;
    uint64_t generation;
    uint64_t frames;
    struct duvel_vsync vsync;
    bool has_vsync;
    struct vo *active_vo;
};

struct duvel_snapshot {
    int width;
    int height;
    double scale;
    uint32_t display_id;
    double refresh_hz;
    bool visible;
    uint64_t generation;
};

static CVReturn duvel_display_link(CVDisplayLinkRef link,
                                   const CVTimeStamp *now,
                                   const CVTimeStamp *output,
                                   CVOptionFlags flags_in,
                                   CVOptionFlags *flags_out,
                                   void *context)
{
    DuvelSurface *surface = context;
    pthread_mutex_lock(&surface->lock);
    struct duvel_vsync sample = {
        .time = mp_time_ns_from_raw_time(mp_raw_time_ns_from_mach(output->hostTime)),
        .duration = output->videoTimeScale > 0
            ? (double)output->videoRefreshPeriod * 1e9 *
              output->rateScalar / output->videoTimeScale
            : 1e9 / surface->refresh_hz,
    };
    surface->vsync = sample;
    surface->has_vsync = true;
    pthread_mutex_unlock(&surface->lock);
    return kCVReturnSuccess;
}

static struct duvel_snapshot duvel_snapshot(DuvelSurface *surface)
{
    pthread_mutex_lock(&surface->lock);
    struct duvel_snapshot snapshot = {
        .width = surface->width,
        .height = surface->height,
        .scale = surface->scale,
        .display_id = surface->display_id,
        .refresh_hz = surface->refresh_hz,
        .visible = surface->visible,
        .generation = surface->generation,
    };
    pthread_mutex_unlock(&surface->lock);
    return snapshot;
}

DUVEL_EXPORT DuvelSurface *duvel_create(void *layer)
{
    if (!layer)
        return NULL;

    DuvelSurface *surface = calloc(1, sizeof(*surface));
    if (!surface)
        return NULL;
    if (pthread_mutex_init(&surface->lock, NULL) != 0) {
        free(surface);
        return NULL;
    }
    if (pthread_mutex_init(&surface->link_lock, NULL) != 0) {
        pthread_mutex_destroy(&surface->lock);
        free(surface);
        return NULL;
    }

    surface->layer = [(CAMetalLayer *)layer retain];
    surface->scale = 1;
    surface->refresh_hz = 60;
    surface->generation = 1;
    return surface;
}

DUVEL_EXPORT void duvel_update(DuvelSurface *surface, int width, int height,
                               double scale, uint32_t displayID,
                               double refreshHz, bool visible)
{
    if (!surface)
        return;

    width = width > 0 ? width : 0;
    height = height > 0 ? height : 0;
    scale = scale > 0 ? scale : 1;
    refreshHz = refreshHz > 0 ? refreshHz : 60;

    pthread_mutex_lock(&surface->lock);
    bool changed = surface->width != width || surface->height != height ||
                   surface->scale != scale || surface->display_id != displayID ||
                   surface->refresh_hz != refreshHz || surface->visible != visible;
    bool display_changed = surface->display_id != displayID;
    if (changed) {
        surface->width = width;
        surface->height = height;
        surface->scale = scale;
        surface->display_id = displayID;
        surface->refresh_hz = refreshHz;
        surface->visible = visible;
        surface->generation++;
        if (display_changed)
            surface->has_vsync = false;
    }
    pthread_mutex_unlock(&surface->lock);

    if (changed) {
        if (display_changed && displayID) {
            pthread_mutex_lock(&surface->link_lock);
            if (surface->display_link)
                CVDisplayLinkSetCurrentCGDisplay(surface->display_link, displayID);
            pthread_mutex_unlock(&surface->link_lock);
        }
        pthread_mutex_lock(&surface->lock);
        if (surface->active_vo)
            vo_wakeup(surface->active_vo);
        pthread_mutex_unlock(&surface->lock);
    }
}

DUVEL_EXPORT uint64_t duvel_frames(DuvelSurface *surface)
{
    if (!surface)
        return 0;
    pthread_mutex_lock(&surface->lock);
    uint64_t frames = surface->frames;
    pthread_mutex_unlock(&surface->lock);
    return frames;
}

DUVEL_EXPORT void duvel_release(DuvelSurface *surface)
{
    if (!surface)
        return;
    pthread_mutex_lock(&surface->link_lock);
    if (surface->display_link) {
        if (CVDisplayLinkIsRunning(surface->display_link))
            CVDisplayLinkStop(surface->display_link);
        CVDisplayLinkRelease(surface->display_link);
    }
    pthread_mutex_unlock(&surface->link_lock);
    [surface->layer release];
    pthread_mutex_destroy(&surface->link_lock);
    pthread_mutex_destroy(&surface->lock);
    free(surface);
}

struct priv {
    struct mpvk_ctx vk;
    DuvelSurface *surface;
    uint64_t generation;
    uint32_t display_id;
    double refresh_hz;
    double scale;
};

static void mac_vk_uninit(struct ra_ctx *ctx)
{
    struct priv *p = ctx->priv;
    pthread_mutex_lock(&p->surface->lock);
    p->surface->active_vo = NULL;
    pthread_mutex_unlock(&p->surface->lock);
    ra_vk_ctx_uninit(ctx);
    mpvk_uninit(&p->vk);
    pthread_mutex_lock(&p->surface->link_lock);
    if (p->surface->display_link &&
        CVDisplayLinkIsRunning(p->surface->display_link))
        CVDisplayLinkStop(p->surface->display_link);
    pthread_mutex_unlock(&p->surface->link_lock);
}

static void mac_vk_swap_buffers(struct ra_ctx *ctx)
{
    struct priv *p = ctx->priv;
    pthread_mutex_lock(&p->surface->lock);
    p->surface->frames++;
    pthread_mutex_unlock(&p->surface->lock);
}

static void mac_vk_get_vsync(struct ra_ctx *ctx, struct vo_vsync_info *info)
{
    struct priv *p = ctx->priv;
    DuvelSurface *surface = p->surface;
    int64_t now = mp_time_ns();

    pthread_mutex_lock(&surface->lock);
    if (surface->has_vsync && surface->vsync.time > now) {
        info->last_queue_display_time = surface->vsync.time;
        info->vsync_duration = surface->vsync.duration;
    } else {
        info->last_queue_display_time = -1;
        info->vsync_duration = -1;
    }
    info->skipped_vsyncs = -1;
    pthread_mutex_unlock(&surface->lock);
}

static int mac_vk_color_depth(struct ra_ctx *ctx)
{
    return 0;
}

static bool mac_vk_check_visible(struct ra_ctx *ctx)
{
    struct priv *p = ctx->priv;
    struct duvel_snapshot snapshot = duvel_snapshot(p->surface);
    return snapshot.visible && snapshot.width > 1 && snapshot.height > 1;
}

static bool resize(struct ra_ctx *ctx, struct duvel_snapshot snapshot)
{
    if (snapshot.width <= 1 || snapshot.height <= 1)
        return true;
    // Apply one snapshot between frames, before Vulkan queries the surface.
    struct priv *p = ctx->priv;
    p->surface->layer.drawableSize = CGSizeMake(snapshot.width, snapshot.height);
    return ra_vk_ctx_resize(ctx, snapshot.width, snapshot.height);
}

static bool mac_vk_init(struct ra_ctx *ctx)
{
    struct priv *p = ctx->priv = talloc_zero(ctx, struct priv);
    struct mpvk_ctx *vk = &p->vk;
    int msgl = ctx->opts.probing ? MSGL_V : MSGL_ERR;

    p->surface = (DuvelSurface *)(uintptr_t)ctx->vo->opts->WinID;
    if (!p->surface || ctx->vo->opts->WinID == -1 || !p->surface->layer) {
        MP_MSG(ctx, msgl, "macvk requires a Duvel Metal layer surface\n");
        return false;
    }

    DuvelSurface *surface = p->surface;
    struct duvel_snapshot snapshot = duvel_snapshot(surface);
    pthread_mutex_lock(&surface->lock);
    surface->active_vo = ctx->vo;
    pthread_mutex_unlock(&surface->lock);
    pthread_mutex_lock(&surface->link_lock);
    if (!surface->display_link) {
        CVDisplayLinkRef link = NULL;
        CVReturn cvret = snapshot.display_id
            ? CVDisplayLinkCreateWithCGDisplay(snapshot.display_id, &link)
            : CVDisplayLinkCreateWithActiveCGDisplays(&link);
        if (cvret == kCVReturnSuccess)
            surface->display_link = link;
    }
    if (surface->display_link) {
        CVDisplayLinkSetOutputCallback(surface->display_link, duvel_display_link,
                                       surface);
        pthread_mutex_lock(&surface->lock);
        uint32_t display_id = surface->display_id;
        pthread_mutex_unlock(&surface->lock);
        if (display_id)
            CVDisplayLinkSetCurrentCGDisplay(surface->display_link, display_id);
        if (!CVDisplayLinkIsRunning(surface->display_link))
            CVDisplayLinkStart(surface->display_link);
    } else {
        MP_WARN(ctx, "Couldn't start Metal presentation display link\n");
    }
    pthread_mutex_unlock(&surface->link_lock);

    if (!mpvk_init(vk, ctx, VK_EXT_METAL_SURFACE_EXTENSION_NAME))
        goto error;

    VkMetalSurfaceCreateInfoEXT metal_info = {
        .sType = VK_STRUCTURE_TYPE_METAL_SURFACE_CREATE_INFO_EXT,
        .pLayer = surface->layer,
    };
    VkResult res = vkCreateMetalSurfaceEXT(vk->vkinst->instance, &metal_info,
                                           NULL, &vk->surface);
    if (res != VK_SUCCESS) {
        MP_MSG(ctx, msgl, "Failed creating Metal surface\n");
        goto error;
    }

    struct ra_ctx_params params = {
        .swap_buffers = mac_vk_swap_buffers,
        .get_vsync = mac_vk_get_vsync,
        .color_depth = mac_vk_color_depth,
        .check_visible = mac_vk_check_visible,
    };
    if (!ra_vk_ctx_init(ctx, vk, params, VK_PRESENT_MODE_FIFO_KHR))
        goto error;

    return true;

error:
    mpvk_uninit(&p->vk);
    pthread_mutex_lock(&surface->lock);
    surface->active_vo = NULL;
    pthread_mutex_unlock(&surface->lock);
    pthread_mutex_lock(&surface->link_lock);
    if (surface->display_link && CVDisplayLinkIsRunning(surface->display_link))
        CVDisplayLinkStop(surface->display_link);
    pthread_mutex_unlock(&surface->link_lock);
    return false;
}

static bool mac_vk_reconfig(struct ra_ctx *ctx)
{
    struct priv *p = ctx->priv;
    struct duvel_snapshot snapshot = duvel_snapshot(p->surface);
    p->generation = snapshot.generation;
    p->display_id = snapshot.display_id;
    p->refresh_hz = snapshot.refresh_hz;
    p->scale = snapshot.scale;
    return resize(ctx, snapshot);
}

static int mac_vk_control(struct ra_ctx *ctx, int *events, int request, void *arg)
{
    struct priv *p = ctx->priv;
    struct duvel_snapshot snapshot = duvel_snapshot(p->surface);

    switch (request) {
    case VOCTRL_GET_DISPLAY_FPS:
        *(double *)arg = snapshot.refresh_hz;
        return VO_TRUE;
    case VOCTRL_GET_HIDPI_SCALE:
        *(double *)arg = snapshot.scale;
        return VO_TRUE;
    case VOCTRL_CHECK_EVENTS:
        break;
    default:
        return VO_NOTIMPL;
    }

    if (snapshot.generation != p->generation) {
        *events |= VO_EVENT_RESIZE | VO_EVENT_EXPOSE;
        if (snapshot.display_id != p->display_id ||
            snapshot.refresh_hz != p->refresh_hz)
            *events |= VO_EVENT_WIN_STATE;
        if (snapshot.scale != p->scale)
            *events |= VO_EVENT_DPI;
        p->generation = snapshot.generation;
        p->display_id = snapshot.display_id;
        p->refresh_hz = snapshot.refresh_hz;
        p->scale = snapshot.scale;
    }
    if (*events & VO_EVENT_RESIZE && !resize(ctx, snapshot))
        return VO_ERROR;
    return VO_TRUE;
}

const struct ra_ctx_fns ra_ctx_vulkan_mac = {
    .type        = "vulkan",
    .name        = "macvk",
    .description = "mac/Vulkan (embedded Metal layer)",
    .reconfig    = mac_vk_reconfig,
    .control     = mac_vk_control,
    .init        = mac_vk_init,
    .uninit      = mac_vk_uninit,
};
