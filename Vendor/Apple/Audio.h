#ifndef DUVEL_APPLE_AUDIO_H
#define DUVEL_APPLE_AUDIO_H

#include <CoreMedia/CoreMedia.h>
#include <libavcodec/avcodec.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct DVAudio DVAudio;

DVAudio *dv_audio_create(const AVCodecParameters *parameters,
                         AVRational timeBase,
                         double originSeconds);
void dv_audio_free(DVAudio *audio);
void dv_audio_reset(DVAudio *audio);

// The packet is borrowed for the duration of the call. Passing NULL drains
// the decoder and resampler; receive must then be called until it returns 0.
bool dv_audio_send(DVAudio *audio, const AVPacket *packet);

// Returns 1 with a +1 retained sample buffer, 0 when more input is needed or
// draining is complete, and -1 on failure.
int dv_audio_receive(DVAudio *audio, CMSampleBufferRef *out);

#ifdef __cplusplus
}
#endif

#endif
