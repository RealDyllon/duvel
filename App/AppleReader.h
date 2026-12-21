#ifndef DUVEL_APPLE_READER_H
#define DUVEL_APPLE_READER_H

#include <CoreMedia/CoreMedia.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct DVReader DVReader;

// Opens a local media file. No network or nested URL demuxing is permitted.
DVReader *dv_open(const char *path);
void dv_close(DVReader *reader);

// Dolby Vision profile, or 0 for ordinary H.264/HEVC. Unsupported profiles are
// rejected by dv_open/dv_probe rather than being presented as ordinary video.
int dv_profile(DVReader *reader);

// Dolby Vision dv_bl_signal_compatibility_id, or 0 for ordinary video.
// A negative value indicates an invalid reader.
int dv_compatibility(DVReader *reader);
bool dv_has_audio(DVReader *reader);
// FFmpeg stream index for the selected audio stream, or -1 when unavailable.
int dv_audio_index(DVReader *reader);
double dv_duration(DVReader *reader);

// Seeks to a zero-based presentation time, backward to the preceding keyframe.
// Post-seek samples retain their original PTS, including decoder preroll.
bool dv_seek(DVReader *reader, double seconds);

// Returns 1 for video, 2 for audio, 0 for drained EOF, and -1 for failure.
// On success, *out is a +1 retained CMSampleBufferRef owned by the caller.
// EOF remains permanent until a successful seek.
int dv_next(DVReader *reader, CMSampleBufferRef *out);

// Lightweight header/stream-info probe. Returns the Dolby Vision profile
// (including profiles unsupported for playback), 0 for ordinary H.264/HEVC,
// or -1 for malformed/unsupported media. compatibility is optional and receives
// the actual dv_bl_signal_compatibility_id.
int dv_probe(const char *path, int *compatibility);

#ifdef __cplusplus
}
#endif

#endif
