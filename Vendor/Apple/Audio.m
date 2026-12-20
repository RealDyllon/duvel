#import "Audio.h"

#import <CoreAudio/CoreAudioTypes.h>
#include <libavutil/audio_fifo.h>
#include <libavutil/channel_layout.h>
#include <libavutil/mathematics.h>
#include <libavutil/mem.h>
#include <libavutil/opt.h>
#include <libavutil/samplefmt.h>
#include <libswresample/swresample.h>
#include <math.h>
#include <string.h>

#define DV_AUDIO_CHUNK_SAMPLES 4096

typedef struct DVAudioRun {
    struct DVAudioRun *next;
    int64_t nextPTS;
    int64_t endPTS;
    int samples;
} DVAudioRun;

struct DVAudio {
    AVCodecContext *decoder;
    AVFrame *frame;
    SwrContext *resampler;
    AVAudioFifo *fifo;
    CMFormatDescriptionRef format;
    AVChannelLayout outputLayout;
    AVRational timeBase;
    double originSeconds;
    int sampleRate;
    int channels;
    DVAudioRun *firstRun;
    DVAudioRun *lastRun;
    bool flushing;
    bool failed;
};

static void dv_audio_free_runs(DVAudio *audio) {
    DVAudioRun *run = audio->firstRun;
    while (run) {
        DVAudioRun *next = run->next;
        free(run);
        run = next;
    }
    audio->firstRun = NULL;
    audio->lastRun = NULL;
}

static bool dv_audio_start_run(DVAudio *audio, int64_t pts) {
    DVAudioRun *run = calloc(1, sizeof(*run));
    if (!run) {
        return false;
    }
    run->nextPTS = pts;
    run->endPTS = pts;
    if (audio->lastRun) {
        audio->lastRun->next = run;
    } else {
        audio->firstRun = run;
    }
    audio->lastRun = run;
    return true;
}

static bool dv_audio_append(DVAudio *audio, const uint8_t *const *input,
                            int inputSamples) {
    int64_t delayed = swr_get_delay(audio->resampler, audio->sampleRate);
    int outputCapacity = (int)av_rescale_rnd(delayed + inputSamples,
                                              audio->sampleRate,
                                              audio->sampleRate,
                                              AV_ROUND_UP);
    if (outputCapacity < 1) {
        outputCapacity = 1;
    }

    uint8_t *output[1] = {NULL};
    int lineSize = 0;
    int result = av_samples_alloc(output, &lineSize, audio->channels,
                                  outputCapacity, AV_SAMPLE_FMT_FLT, 0);
    if (result < 0) {
        return false;
    }

    int converted = swr_convert(audio->resampler, output, outputCapacity,
                                input, inputSamples);
    bool success = converted >= 0 &&
        av_audio_fifo_write(audio->fifo, (void **)output, converted) == converted;
    if (success) {
        audio->lastRun->samples += converted;
        audio->lastRun->endPTS += converted;
    }
    av_freep(&output[0]);
    return success;
}

static bool dv_audio_configure(DVAudio *audio, const AVFrame *frame) {
    int sampleRate = frame->sample_rate > 0 ? frame->sample_rate
                                            : audio->decoder->sample_rate;
    int channels = frame->ch_layout.nb_channels;
    if (sampleRate <= 0 || channels <= 0) {
        return false;
    }
    if (audio->resampler) {
        return sampleRate == audio->sampleRate && channels == audio->channels &&
            av_channel_layout_compare(&frame->ch_layout,
                                      &audio->outputLayout) == 0;
    }

    if (av_channel_layout_copy(&audio->outputLayout, &frame->ch_layout) < 0) {
        return false;
    }

    int result = swr_alloc_set_opts2(&audio->resampler,
                                     &audio->outputLayout, AV_SAMPLE_FMT_FLT, sampleRate,
                                     &audio->outputLayout, frame->format, sampleRate,
                                     0, NULL);
    if (result < 0 || swr_init(audio->resampler) < 0) {
        return false;
    }

    audio->fifo = av_audio_fifo_alloc(AV_SAMPLE_FMT_FLT, channels,
                                      DV_AUDIO_CHUNK_SAMPLES);
    if (!audio->fifo) {
        return false;
    }

    AudioStreamBasicDescription description = {0};
    description.mSampleRate = sampleRate;
    description.mFormatID = kAudioFormatLinearPCM;
    description.mFormatFlags = kAudioFormatFlagIsFloat |
        kAudioFormatFlagIsPacked | kAudioFormatFlagsNativeEndian;
    description.mBytesPerPacket = (UInt32)(channels * sizeof(float));
    description.mFramesPerPacket = 1;
    description.mBytesPerFrame = description.mBytesPerPacket;
    description.mChannelsPerFrame = (UInt32)channels;
    description.mBitsPerChannel = 8 * sizeof(float);

    OSStatus status = CMAudioFormatDescriptionCreate(kCFAllocatorDefault,
                                                      &description, 0, NULL,
                                                      0, NULL, NULL,
                                                      &audio->format);
    if (status != noErr) {
        return false;
    }

    audio->sampleRate = sampleRate;
    audio->channels = channels;
    return true;
}

static bool dv_audio_decode_frame(DVAudio *audio) {
    const AVFrame *frame = audio->frame;
    if (frame->nb_samples <= 0) {
        return true;
    }
    if (!dv_audio_configure(audio, frame)) {
        return false;
    }

    int64_t timestamp = frame->best_effort_timestamp;
    if (timestamp == AV_NOPTS_VALUE) {
        timestamp = frame->pts;
    }
    bool hasTimestamp = false;
    int64_t pts = 0;
    if (timestamp != AV_NOPTS_VALUE) {
        AVRational timeBase = frame->time_base.num > 0 &&
            frame->time_base.den > 0 ? frame->time_base : audio->timeBase;
        if (timeBase.num > 0 && timeBase.den > 0) {
            pts = av_rescale_q(timestamp, timeBase,
                               (AVRational){1, audio->sampleRate}) -
                (int64_t)llround(audio->originSeconds * audio->sampleRate);
            hasTimestamp = true;
        }
    }

    if (!audio->lastRun) {
        if (!dv_audio_start_run(audio, hasTimestamp ? pts : 0)) {
            return false;
        }
    } else if (hasTimestamp) {
        int64_t tolerance = audio->sampleRate > 1000
            ? audio->sampleRate / 1000 : 1;
        int64_t delta = pts - audio->lastRun->endPTS;
        if (llabs(delta) > tolerance &&
            !dv_audio_start_run(audio, pts)) {
            return false;
        }
    }

    return dv_audio_append(audio, (const uint8_t *const *)frame->extended_data,
                           frame->nb_samples);
}

static bool dv_audio_drain_resampler(DVAudio *audio) {
    if (!audio->resampler) {
        return true;
    }
    while (swr_get_delay(audio->resampler, audio->sampleRate) > 0) {
        int before = av_audio_fifo_size(audio->fifo);
        if (!dv_audio_append(audio, NULL, 0)) {
            return false;
        }
        if (av_audio_fifo_size(audio->fifo) == before) {
            break;
        }
    }
    return true;
}

static bool dv_audio_flush(DVAudio *audio) {
    if (audio->failed) {
        return false;
    }
    if (audio->flushing) {
        return true;
    }
    audio->flushing = true;

    int result = avcodec_send_packet(audio->decoder, NULL);
    if (result < 0 && result != AVERROR_EOF) {
        audio->failed = true;
        return false;
    }

    while (result != AVERROR_EOF) {
        result = avcodec_receive_frame(audio->decoder, audio->frame);
        if (result == 0) {
            bool success = dv_audio_decode_frame(audio);
            av_frame_unref(audio->frame);
            if (!success) {
                audio->failed = true;
                return false;
            }
        } else if (result != AVERROR_EOF) {
            audio->failed = true;
            return false;
        }
    }

    if (!dv_audio_drain_resampler(audio)) {
        audio->failed = true;
        return false;
    }
    return true;
}

DVAudio *dv_audio_create(const AVCodecParameters *parameters,
                         AVRational timeBase,
                         double originSeconds) {
    if (!parameters || parameters->codec_type != AVMEDIA_TYPE_AUDIO ||
        timeBase.num <= 0 || timeBase.den <= 0 || !isfinite(originSeconds)) {
        return NULL;
    }

    const AVCodec *codec = avcodec_find_decoder(parameters->codec_id);
    if (!codec) {
        return NULL;
    }

    DVAudio *audio = calloc(1, sizeof(*audio));
    if (!audio) {
        return NULL;
    }
    audio->timeBase = timeBase;
    audio->originSeconds = originSeconds;
    audio->decoder = avcodec_alloc_context3(codec);
    audio->frame = av_frame_alloc();
    if (!audio->decoder || !audio->frame ||
        avcodec_parameters_to_context(audio->decoder, parameters) < 0 ||
        avcodec_open2(audio->decoder, codec, NULL) < 0) {
        dv_audio_free(audio);
        return NULL;
    }
    return audio;
}

void dv_audio_free(DVAudio *audio) {
    if (!audio) {
        return;
    }
    if (audio->format) {
        CFRelease(audio->format);
    }
    dv_audio_free_runs(audio);
    av_channel_layout_uninit(&audio->outputLayout);
    av_audio_fifo_free(audio->fifo);
    swr_free(&audio->resampler);
    av_frame_free(&audio->frame);
    avcodec_free_context(&audio->decoder);
    free(audio);
}

void dv_audio_reset(DVAudio *audio) {
    if (!audio) {
        return;
    }
    avcodec_flush_buffers(audio->decoder);
    if (audio->resampler) {
        swr_close(audio->resampler);
        if (swr_init(audio->resampler) < 0) {
            audio->failed = true;
            return;
        }
    }
    if (audio->fifo) {
        av_audio_fifo_reset(audio->fifo);
    }
    av_frame_unref(audio->frame);
    dv_audio_free_runs(audio);
    audio->flushing = false;
    audio->failed = false;
}

bool dv_audio_send(DVAudio *audio, const AVPacket *packet) {
    if (!audio || audio->failed || (audio->flushing && packet)) {
        return false;
    }
    if (!packet) {
        return dv_audio_flush(audio);
    }

    int result = avcodec_send_packet(audio->decoder, packet);
    if (result < 0) {
        audio->failed = true;
        return false;
    }

    while (true) {
        result = avcodec_receive_frame(audio->decoder, audio->frame);
        if (result == AVERROR(EAGAIN) || result == AVERROR_EOF) {
            return result == AVERROR(EAGAIN);
        }
        if (result < 0) {
            audio->failed = true;
            return false;
        }
        bool success = dv_audio_decode_frame(audio);
        av_frame_unref(audio->frame);
        if (!success) {
            audio->failed = true;
            return false;
        }
    }
}

int dv_audio_receive(DVAudio *audio, CMSampleBufferRef *out) {
    if (!audio || !out) {
        return -1;
    }
    *out = NULL;
    if (audio->failed) {
        return -1;
    }

    while (audio->firstRun && audio->firstRun != audio->lastRun &&
           audio->firstRun->samples == 0) {
        DVAudioRun *empty = audio->firstRun;
        audio->firstRun = empty->next;
        free(empty);
    }
    int available = audio->fifo && audio->firstRun
        ? av_audio_fifo_size(audio->fifo) : 0;
    if (available == 0) {
        return 0;
    }

    DVAudioRun *run = audio->firstRun;
    int sampleCount = run->samples < DV_AUDIO_CHUNK_SAMPLES
        ? run->samples : DV_AUDIO_CHUNK_SAMPLES;
    size_t byteCount = (size_t)sampleCount * audio->channels * sizeof(float);
    CMBlockBufferRef block = NULL;
    OSStatus status = CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault,
                                                          NULL, byteCount,
                                                          kCFAllocatorDefault,
                                                          NULL, 0, byteCount,
                                                          kCMBlockBufferAssureMemoryNowFlag,
                                                          &block);
    if (status != kCMBlockBufferNoErr) {
        audio->failed = true;
        return -1;
    }

    char *memory = NULL;
    status = CMBlockBufferGetDataPointer(block, 0, NULL, NULL, &memory);
    void *readBuffers[1] = {memory};
    int read = status == kCMBlockBufferNoErr
        ? av_audio_fifo_read(audio->fifo, readBuffers, sampleCount) : -1;
    if (read != sampleCount) {
        CFRelease(block);
        audio->failed = true;
        return -1;
    }

    CMTime presentation = CMTimeMake(run->nextPTS, audio->sampleRate);
    status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
        kCFAllocatorDefault, block, audio->format, sampleCount, presentation,
        NULL, out);
    CFRelease(block);
    if (status != noErr) {
        audio->failed = true;
        return -1;
    }

    run->nextPTS += sampleCount;
    run->samples -= sampleCount;
    return 1;
}
