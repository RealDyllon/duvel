#import "AppleReader.h"
#import "Audio.h"

#include <errno.h>
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include <libavformat/avformat.h>
#include <libavutil/common.h>
#include <libavutil/dovi_meta.h>
#include <libavutil/error.h>
#include <libavutil/mastering_display_metadata.h>
#include <libavutil/mathematics.h>

#define DV_TIME_SCALE 1000000000
#define DV_MAX_NAL_UNITS 4096
#define DV_MAX_PARAMETER_SETS 64

typedef struct {
    const uint8_t *data;
    size_t size;
} DVSlice;

typedef struct {
    DVSlice *items;
    size_t count;
} DVSlices;

typedef struct {
    uint8_t *data;
    size_t size;
} DVOwnedNAL;

typedef struct {
    DVOwnedNAL *items;
    size_t count;
} DVParameterSets;

struct DVReader {
    AVFormatContext *format;
    AVIOContext *io;
    AVPacket *packet;
    int videoIndex;
    int audioIndex;
    AVRational timeBase;
    int64_t originPTS;
    double originSeconds;
    double duration;
    int nalLengthSize;
    int profile;
    int compatibility;
    bool failed;
    bool eof;
    bool drainingAudio;
    bool hevc;
    bool prerollActive;
    bool prerollEmitted;
    double prerollTarget;
    AVDOVIDecoderConfigurationRecord dovi;
    DVParameterSets parameterSets;
    CMFormatDescriptionRef formatDescription;
    DVAudio *audio;
    CFMutableArrayRef audioBuffers;
};

static void dv_slices_free(DVSlices *slices) {
    free(slices->items);
    slices->items = NULL;
    slices->count = 0;
}

static bool dv_slices_append(DVSlices *slices, const uint8_t *data, size_t size) {
    if (!size || slices->count >= DV_MAX_NAL_UNITS) {
        return false;
    }
    size_t count = slices->count + 1;
    DVSlice *items = realloc(slices->items, count * sizeof(*items));
    if (!items) {
        return false;
    }
    slices->items = items;
    slices->items[slices->count] = (DVSlice){data, size};
    slices->count = count;
    return true;
}

static uint32_t dv_read_length(const uint8_t *data, int lengthSize) {
    uint32_t value = 0;
    for (int i = 0; i < lengthSize; i++) {
        value = (value << 8) | data[i];
    }
    return value;
}

static bool dv_length_prefixed_slices(const uint8_t *data, size_t size,
                                      int lengthSize, DVSlices *slices,
                                      bool requireComplete) {
    size_t offset = 0;
    while (offset < size) {
        if (size - offset < (size_t)lengthSize) {
            return !requireComplete && slices->count == 0;
        }
        uint32_t length = dv_read_length(data + offset, lengthSize);
        offset += (size_t)lengthSize;
        if (!length || length > size - offset) {
            return false;
        }
        if (!dv_slices_append(slices, data + offset, length)) {
            return false;
        }
        offset += length;
    }
    return slices->count > 0;
}

static bool dv_annex_b_slices(const uint8_t *data, size_t size, DVSlices *slices) {
    size_t cursor = 0;
    size_t nalStart = 0;
    bool inNAL = false;

    while (cursor + 2 < size) {
        if (data[cursor] || data[cursor + 1] || data[cursor + 2] != 1) {
            cursor++;
            continue;
        }
        size_t prefixStart = cursor > 0 && data[cursor - 1] == 0 ? cursor - 1 : cursor;
        if (!inNAL) {
            for (size_t i = 0; i < prefixStart; i++) {
                if (data[i] != 0) {
                    return false;
                }
            }
        } else {
            if (prefixStart <= nalStart ||
                !dv_slices_append(slices, data + nalStart, prefixStart - nalStart)) {
                return false;
            }
        }
        nalStart = cursor + 3;
        cursor = nalStart;
        inNAL = true;
    }

    if (!inNAL || nalStart >= size) {
        return false;
    }
    return dv_slices_append(slices, data + nalStart, size - nalStart);
}

static bool dv_parse_slices(const uint8_t *data, size_t size, int lengthSize,
                            DVSlices *slices) {
    if (!data || !size) {
        return false;
    }
    // Some QuickTime writers leave lengthSizeMinusOne at zero while emitting
    // four-byte sample lengths. Accept only a complete, exact alternative parse.
    const int candidates[4] = {lengthSize, 4, 2, 1};
    for (int i = 0; i < 4; i++) {
        if (i > 0 && candidates[i] == lengthSize) {
            continue;
        }
        if (dv_length_prefixed_slices(data, size, candidates[i], slices, true)) {
            return true;
        }
        dv_slices_free(slices);
    }
    return dv_annex_b_slices(data, size, slices);
}

static void dv_parameter_sets_free(DVParameterSets *sets) {
    for (size_t i = 0; i < sets->count; i++) {
        free(sets->items[i].data);
    }
    free(sets->items);
    sets->items = NULL;
    sets->count = 0;
}

static bool dv_parameter_sets_append(DVParameterSets *sets,
                                     const uint8_t *data, size_t size) {
    if (!size || sets->count >= DV_MAX_PARAMETER_SETS) {
        return false;
    }
    uint8_t *copy = malloc(size);
    if (!copy) {
        return false;
    }
    memcpy(copy, data, size);
    size_t count = sets->count + 1;
    DVOwnedNAL *items = realloc(sets->items, count * sizeof(*items));
    if (!items) {
        free(copy);
        return false;
    }
    sets->items = items;
    sets->items[sets->count] = (DVOwnedNAL){copy, size};
    sets->count = count;
    return true;
}

static bool dv_parameter_sets_copy(const DVParameterSets *source,
                                   DVParameterSets *destination) {
    for (size_t i = 0; i < source->count; i++) {
        if (!dv_parameter_sets_append(destination, source->items[i].data,
                                      source->items[i].size)) {
            return false;
        }
    }
    return true;
}

static int dv_nal_type(bool hevc, const uint8_t *data, size_t size) {
    if (!size) {
        return -1;
    }
    return hevc ? ((data[0] >> 1) & 0x3f) : (data[0] & 0x1f);
}

static bool dv_is_parameter_set(bool hevc, int type) {
    if (hevc) {
        return type >= 32 && type <= 34;
    }
    return type == 7 || type == 8 || type == 13;
}

static bool dv_is_extradata_set(bool hevc, int type) {
    if (hevc) {
        return (type >= 32 && type <= 34) || type == 39 || type == 40;
    }
    return type == 7 || type == 8 || type == 13;
}

static void dv_parameter_sets_remove_type(DVParameterSets *sets, bool hevc,
                                          int type) {
    size_t output = 0;
    for (size_t i = 0; i < sets->count; i++) {
        if (dv_nal_type(hevc, sets->items[i].data, sets->items[i].size) == type) {
            free(sets->items[i].data);
        } else {
            sets->items[output++] = sets->items[i];
        }
    }
    sets->count = output;
}

static bool dv_parameter_sets_equal(const DVParameterSets *a,
                                    const DVParameterSets *b, bool hevc) {
    if (a->count != b->count) {
        return false;
    }
    bool matched[DV_MAX_PARAMETER_SETS] = {0};
    for (size_t i = 0; i < a->count; i++) {
        const DVOwnedNAL *left = &a->items[i];
        bool found = false;
        for (size_t j = 0; j < b->count; j++) {
            const DVOwnedNAL *right = &b->items[j];
            if (!matched[j] && left->size == right->size &&
                dv_nal_type(hevc, left->data, left->size) ==
                    dv_nal_type(hevc, right->data, right->size) &&
                memcmp(left->data, right->data, left->size) == 0) {
                matched[j] = true;
                found = true;
                break;
            }
        }
        if (!found) {
            return false;
        }
    }
    return true;
}

// Applies complete generations of in-band parameter sets. A packet containing
// one new SPS therefore retains the current VPS/PPS without retaining its old SPS.
static bool dv_parameter_sets_apply(const DVParameterSets *current,
                                    const DVSlices *slices, bool hevc,
                                    DVParameterSets *result, bool *changed) {
    *changed = false;
    bool seen[64] = {0};
    if (!dv_parameter_sets_copy(current, result)) {
        return false;
    }
    for (size_t i = 0; i < slices->count; i++) {
        DVSlice slice = slices->items[i];
        int type = dv_nal_type(hevc, slice.data, slice.size);
        if (!dv_is_parameter_set(hevc, type)) {
            continue;
        }
        if (!seen[type]) {
            dv_parameter_sets_remove_type(result, hevc, type);
            seen[type] = true;
        }
        if (!dv_parameter_sets_append(result, slice.data, slice.size)) {
            return false;
        }
        *changed = true;
    }
    return true;
}

static bool dv_has_required_sets(const DVParameterSets *sets, bool hevc) {
    bool first = false, second = false, third = !hevc;
    for (size_t i = 0; i < sets->count; i++) {
        int type = dv_nal_type(hevc, sets->items[i].data, sets->items[i].size);
        if (hevc) {
            first |= type == 32;
            second |= type == 33;
            third |= type == 34;
        } else {
            first |= type == 7;
            second |= type == 8;
        }
    }
    return first && second && third;
}

static bool dv_load_avc_config(DVReader *reader, const uint8_t *data, size_t size) {
    if (size < 7 || data[0] != 1) {
        return false;
    }
    int lengthSize = (data[4] & 3) + 1;
    if (lengthSize == 3) {
        return false;
    }
    reader->nalLengthSize = lengthSize;
    size_t offset = 5;
    unsigned count = data[offset++] & 0x1f;
    for (unsigned pass = 0; pass < 2; pass++) {
        if (pass == 1) {
            if (offset >= size) {
                return false;
            }
            count = data[offset++];
        }
        for (unsigned i = 0; i < count; i++) {
            if (size - offset < 2) {
                return false;
            }
            size_t length = ((size_t)data[offset] << 8) | data[offset + 1];
            offset += 2;
            if (!length || length > size - offset ||
                !dv_parameter_sets_append(&reader->parameterSets, data + offset,
                                          length)) {
                return false;
            }
            offset += length;
        }
    }
    return true;
}

static bool dv_load_hevc_config(DVReader *reader, const uint8_t *data, size_t size) {
    if (size < 23 || data[0] != 1) {
        return false;
    }
    int lengthSize = (data[4] & 3) + 1;
    if (lengthSize == 3) {
        return false;
    }
    reader->nalLengthSize = lengthSize;
    size_t offset = 22;
    unsigned arrayCount = data[offset++];
    for (unsigned array = 0; array < arrayCount; array++) {
        if (size - offset < 3) {
            return false;
        }
        int type = data[offset] & 0x3f;
        unsigned count = ((unsigned)data[offset + 1] << 8) | data[offset + 2];
        offset += 3;
        for (unsigned i = 0; i < count; i++) {
            if (size - offset < 2) {
                return false;
            }
            size_t length = ((size_t)data[offset] << 8) | data[offset + 1];
            offset += 2;
            if (!length || length > size - offset) {
                return false;
            }
            if (dv_is_extradata_set(true, type) &&
                !dv_parameter_sets_append(&reader->parameterSets, data + offset,
                                          length)) {
                return false;
            }
            offset += length;
        }
    }
    return true;
}

static bool dv_load_extradata(DVReader *reader, const uint8_t *data, size_t size) {
    if (!data || !size) {
        return true;
    }
    reader->nalLengthSize = 4;
    if (data[0] == 1) {
        return reader->hevc ? dv_load_hevc_config(reader, data, size)
                            : dv_load_avc_config(reader, data, size);
    }

    DVSlices slices = {0};
    DVParameterSets sets = {0};
    bool changed = false;
    bool ok = dv_parse_slices(data, size, reader->nalLengthSize, &slices) &&
              dv_parameter_sets_apply(&reader->parameterSets, &slices,
                                      reader->hevc, &sets, &changed);
    if (ok && changed) {
        dv_parameter_sets_free(&reader->parameterSets);
        reader->parameterSets = sets;
        memset(&sets, 0, sizeof(sets));
    }
    dv_parameter_sets_free(&sets);
    dv_slices_free(&slices);
    return ok;
}

static uint32_t dv_rational_u32(AVRational value, unsigned scale) {
    if (value.num <= 0 || value.den <= 0) {
        return 0;
    }
    int64_t converted = av_rescale_rnd(value.num, scale, value.den,
                                       AV_ROUND_NEAR_INF);
    return (uint32_t)FFMIN(FFMAX(converted, 0), UINT32_MAX);
}

static void dv_write_u16(uint8_t *data, size_t offset, uint32_t value) {
    data[offset] = (uint8_t)(value >> 8);
    data[offset + 1] = (uint8_t)value;
}

static void dv_write_u32(uint8_t *data, size_t offset, uint32_t value) {
    data[offset] = (uint8_t)(value >> 24);
    data[offset + 1] = (uint8_t)(value >> 16);
    data[offset + 2] = (uint8_t)(value >> 8);
    data[offset + 3] = (uint8_t)value;
}

static void dv_add_data_extension(CFMutableDictionaryRef extensions,
                                  CFStringRef key, const uint8_t *data,
                                  CFIndex size) {
    CFDataRef value = CFDataCreate(kCFAllocatorDefault, data, size);
    if (value) {
        CFDictionarySetValue(extensions, key, value);
        CFRelease(value);
    }
}

static CFMutableDictionaryRef dv_format_extensions(DVReader *reader) {
    const AVCodecParameters *parameters =
        reader->format->streams[reader->videoIndex]->codecpar;
    CFMutableDictionaryRef extensions = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks);
    if (!extensions) {
        return NULL;
    }

    CFStringRef primaries = NULL, transfer = NULL, matrix = NULL;
    switch (parameters->color_primaries) {
        case AVCOL_PRI_BT709: primaries = kCMFormatDescriptionColorPrimaries_ITU_R_709_2; break;
        case AVCOL_PRI_BT2020: primaries = kCMFormatDescriptionColorPrimaries_ITU_R_2020; break;
        case AVCOL_PRI_SMPTE431: primaries = kCMFormatDescriptionColorPrimaries_DCI_P3; break;
        case AVCOL_PRI_SMPTE432: primaries = kCMFormatDescriptionColorPrimaries_P3_D65; break;
        case AVCOL_PRI_BT470BG: primaries = kCMFormatDescriptionColorPrimaries_EBU_3213; break;
        case AVCOL_PRI_SMPTE170M: primaries = kCMFormatDescriptionColorPrimaries_SMPTE_C; break;
        default: break;
    }
    switch (parameters->color_trc) {
        case AVCOL_TRC_BT709: transfer = kCMFormatDescriptionTransferFunction_ITU_R_709_2; break;
        case AVCOL_TRC_SMPTE2084: transfer = kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ; break;
        case AVCOL_TRC_ARIB_STD_B67: transfer = kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG; break;
        case AVCOL_TRC_SMPTE240M: transfer = kCMFormatDescriptionTransferFunction_SMPTE_240M_1995; break;
        case AVCOL_TRC_IEC61966_2_1: transfer = kCMFormatDescriptionTransferFunction_sRGB; break;
        default: break;
    }
    switch (parameters->color_space) {
        case AVCOL_SPC_BT709: matrix = kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2; break;
        case AVCOL_SPC_BT2020_NCL:
        case AVCOL_SPC_BT2020_CL: matrix = kCMFormatDescriptionYCbCrMatrix_ITU_R_2020; break;
        case AVCOL_SPC_BT470BG:
        case AVCOL_SPC_SMPTE170M: matrix = kCMFormatDescriptionYCbCrMatrix_ITU_R_601_4; break;
        case AVCOL_SPC_SMPTE240M: matrix = kCMFormatDescriptionYCbCrMatrix_SMPTE_240M_1995; break;
        default: break;
    }
    // Profile 5 uses Dolby's IPTc2 color pipeline; its sample description must
    // leave the legacy HEVC color fields unspecified rather than advertising PQ/HLG.
    if (reader->profile != 5) {
        if (primaries) CFDictionarySetValue(extensions, kCMFormatDescriptionExtension_ColorPrimaries, primaries);
        if (transfer) CFDictionarySetValue(extensions, kCMFormatDescriptionExtension_TransferFunction, transfer);
        if (matrix) CFDictionarySetValue(extensions, kCMFormatDescriptionExtension_YCbCrMatrix, matrix);
    }
    // Dolby Profile 5 carries full-range IPTc2, independently of legacy CICP.
    CFDictionarySetValue(extensions, kCMFormatDescriptionExtension_FullRangeVideo,
                         reader->profile == 5 || parameters->color_range == AVCOL_RANGE_JPEG
                             ? kCFBooleanTrue : kCFBooleanFalse);

    AVRational aspect = parameters->sample_aspect_ratio;
    if (aspect.num > 0 && aspect.den > 0) {
        CFNumberRef horizontal = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &aspect.num);
        CFNumberRef vertical = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &aspect.den);
        CFMutableDictionaryRef ratio = CFDictionaryCreateMutable(
            kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks,
            &kCFTypeDictionaryValueCallBacks);
        if (horizontal && vertical && ratio) {
            CFDictionarySetValue(ratio, kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing, horizontal);
            CFDictionarySetValue(ratio, kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing, vertical);
            CFDictionarySetValue(extensions, kCMFormatDescriptionExtension_PixelAspectRatio, ratio);
        }
        if (horizontal) CFRelease(horizontal);
        if (vertical) CFRelease(vertical);
        if (ratio) CFRelease(ratio);
    }

    const AVPacketSideData *sd = av_packet_side_data_get(
        parameters->coded_side_data, parameters->nb_coded_side_data,
        AV_PKT_DATA_MASTERING_DISPLAY_METADATA);
    if (sd && sd->size >= sizeof(AVMasteringDisplayMetadata)) {
        const AVMasteringDisplayMetadata *metadata = (const void *)sd->data;
        uint8_t payload[24] = {0};
        // CoreMedia expects the ISO/SEI order: green, blue, red, white, luminance.
        const int order[3] = {1, 2, 0};
        for (int i = 0; i < 3; i++) {
            for (int axis = 0; axis < 2; axis++) {
                uint32_t value = metadata->has_primaries
                    ? dv_rational_u32(metadata->display_primaries[order[i]][axis], 50000) : 0;
                dv_write_u16(payload, (i * 2 + axis) * 2, FFMIN(value, UINT16_MAX));
            }
        }
        for (int axis = 0; axis < 2; axis++) {
            uint32_t value = metadata->has_primaries
                ? dv_rational_u32(metadata->white_point[axis], 50000) : 0;
            dv_write_u16(payload, 12 + axis * 2, FFMIN(value, UINT16_MAX));
        }
        dv_write_u32(payload, 16, metadata->has_luminance
            ? dv_rational_u32(metadata->max_luminance, 10000) : 0);
        dv_write_u32(payload, 20, metadata->has_luminance
            ? dv_rational_u32(metadata->min_luminance, 10000) : 0);
        dv_add_data_extension(extensions,
                              kCMFormatDescriptionExtension_MasteringDisplayColorVolume,
                              payload, sizeof(payload));
    }

    sd = av_packet_side_data_get(parameters->coded_side_data,
                                 parameters->nb_coded_side_data,
                                 AV_PKT_DATA_CONTENT_LIGHT_LEVEL);
    if (sd && sd->size >= sizeof(AVContentLightMetadata)) {
        const AVContentLightMetadata *metadata = (const void *)sd->data;
        uint8_t payload[4];
        dv_write_u16(payload, 0, FFMIN(metadata->MaxCLL, UINT16_MAX));
        dv_write_u16(payload, 2, FFMIN(metadata->MaxFALL, UINT16_MAX));
        dv_add_data_extension(extensions, kCMFormatDescriptionExtension_ContentLightLevelInfo,
                              payload, sizeof(payload));
    }

    if (reader->profile) {
        const AVDOVIDecoderConfigurationRecord *dovi = &reader->dovi;
        uint8_t payload[24] = {0};
        payload[0] = dovi->dv_version_major;
        payload[1] = dovi->dv_version_minor;
        payload[2] = (uint8_t)((dovi->dv_profile & 0x7f) << 1 |
                               (dovi->dv_level & 0x3f) >> 5);
        payload[3] = (uint8_t)((dovi->dv_level & 0x1f) << 3 |
                               (!!dovi->rpu_present_flag << 2) |
                               (!!dovi->el_present_flag << 1) |
                               !!dovi->bl_present_flag);
        payload[4] = (uint8_t)((dovi->dv_bl_signal_compatibility_id & 0x0f) << 4 |
                               (dovi->dv_md_compression & 0x03) << 2);
        CFDataRef record = CFDataCreate(kCFAllocatorDefault, payload, sizeof(payload));
        CFMutableDictionaryRef atoms = CFDictionaryCreateMutable(
            kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks,
            &kCFTypeDictionaryValueCallBacks);
        if (!record || !atoms) {
            if (record) CFRelease(record);
            if (atoms) CFRelease(atoms);
            CFRelease(extensions);
            return NULL;
        }
        CFDictionarySetValue(atoms, reader->profile > 7 ? CFSTR("dvvC") : CFSTR("dvcC"), record);
        CFDictionarySetValue(extensions,
                             kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms,
                             atoms);
        CFRelease(record);
        CFRelease(atoms);
    }
    return extensions;
}

static CFStringRef dv_dolby_atom_name(int profile) {
    return profile > 7 ? CFSTR("dvvC") : CFSTR("dvcC");
}

static bool dv_dolby_atoms_valid(int profile, CMFormatDescriptionRef description) {
    CFDictionaryRef atoms = (CFDictionaryRef)CMFormatDescriptionGetExtension(
        description, kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms);
    if (!atoms || CFGetTypeID(atoms) != CFDictionaryGetTypeID()) {
        return false;
    }
    CFTypeRef hvcC = CFDictionaryGetValue(atoms, CFSTR("hvcC"));
    CFTypeRef dovi = CFDictionaryGetValue(atoms, dv_dolby_atom_name(profile));
    return hvcC && CFGetTypeID(hvcC) == CFDataGetTypeID() &&
           dovi && CFGetTypeID(dovi) == CFDataGetTypeID();
}

static void dv_merge_atom(const void *key, const void *value, void *context) {
    CFDictionarySetValue((CFMutableDictionaryRef)context, key, value);
}

// The parameter-set convenience constructor commonly produces hvc1 even when
// passed dvcC/dvvC. Rebuild the original hvcC with current parameter sets and
// merge it into an explicit dvh1 description.
static CFDataRef dv_create_hevc_config(DVReader *reader) {
    AVCodecParameters *parameters =
        reader->format->streams[reader->videoIndex]->codecpar;
    if (parameters->extradata_size < 23 || !parameters->extradata ||
        parameters->extradata[0] != 1) {
        return NULL;
    }

    static const int types[] = {32, 33, 34, 39, 40};
    size_t size = 23;
    unsigned arrayCount = 0;
    for (size_t type = 0; type < sizeof(types) / sizeof(types[0]); type++) {
        size_t count = 0;
        for (size_t i = 0; i < reader->parameterSets.count; i++) {
            DVOwnedNAL *nal = &reader->parameterSets.items[i];
            if (dv_nal_type(true, nal->data, nal->size) == types[type]) {
                count++;
                size += 2 + nal->size;
            }
        }
        if (count) {
            arrayCount++;
            size += 3;
        }
    }

    uint8_t *bytes = CFAllocatorAllocate(kCFAllocatorDefault, size, 0);
    if (!bytes) {
        return NULL;
    }
    memcpy(bytes, parameters->extradata, 23);
    bytes[4] |= 3;       // Decoder samples below always use four-byte lengths.
    bytes[21] |= 3;
    bytes[22] = (uint8_t)arrayCount;
    size_t offset = 23;
    for (size_t type = 0; type < sizeof(types) / sizeof(types[0]); type++) {
        size_t count = 0;
        for (size_t i = 0; i < reader->parameterSets.count; i++) {
            DVOwnedNAL *nal = &reader->parameterSets.items[i];
            count += dv_nal_type(true, nal->data, nal->size) == types[type];
        }
        if (!count) {
            continue;
        }
        bytes[offset++] = (uint8_t)(0x80 | types[type]);
        dv_write_u16(bytes, offset, (uint32_t)count);
        offset += 2;
        for (size_t i = 0; i < reader->parameterSets.count; i++) {
            DVOwnedNAL *nal = &reader->parameterSets.items[i];
            if (dv_nal_type(true, nal->data, nal->size) != types[type]) {
                continue;
            }
            dv_write_u16(bytes, offset, (uint32_t)nal->size);
            offset += 2;
            memcpy(bytes + offset, nal->data, nal->size);
            offset += nal->size;
        }
    }
    CFDataRef result = CFDataCreate(kCFAllocatorDefault, bytes, (CFIndex)size);
    CFAllocatorDeallocate(kCFAllocatorDefault, bytes);
    return result;
}

static CMFormatDescriptionRef dv_create_dolby_description(
    DVReader *reader, CMFormatDescriptionRef base,
    CFDictionaryRef extensions) {
    CFDictionaryRef baseAtoms = (CFDictionaryRef)CMFormatDescriptionGetExtension(
        base, kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms);
    CFDictionaryRef dolbyAtoms = CFDictionaryGetValue(
        extensions, kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms);
    if (!dolbyAtoms || CFGetTypeID(dolbyAtoms) != CFDictionaryGetTypeID()) {
        return NULL;
    }
    CFDataRef hvcC = dv_create_hevc_config(reader);
    if (!hvcC) {
        return NULL;
    }

    CFMutableDictionaryRef atoms = baseAtoms &&
            CFGetTypeID(baseAtoms) == CFDictionaryGetTypeID()
        ? CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, baseAtoms)
        : CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
                                    &kCFTypeDictionaryKeyCallBacks,
                                    &kCFTypeDictionaryValueCallBacks);
    CFMutableDictionaryRef merged = CFDictionaryCreateMutableCopy(
        kCFAllocatorDefault, 0, extensions);
    if (!atoms || !merged) {
        if (atoms) CFRelease(atoms);
        if (merged) CFRelease(merged);
        CFRelease(hvcC);
        return NULL;
    }
    CFDictionarySetValue(atoms, CFSTR("hvcC"), hvcC);
    CFRelease(hvcC);
    CFDictionaryApplyFunction(dolbyAtoms, dv_merge_atom, atoms);
    CFDictionarySetValue(merged,
                         kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms,
                         atoms);
    // A stale verbatim hvc1 entry would override the explicit Dolby subtype.
    CFDictionaryRemoveValue(merged, kCMFormatDescriptionExtension_VerbatimSampleDescription);
    CFDictionaryRemoveValue(merged, kCMFormatDescriptionExtension_VerbatimISOSampleEntry);
    CFRelease(atoms);

    AVCodecParameters *parameters =
        reader->format->streams[reader->videoIndex]->codecpar;
    CMFormatDescriptionRef description = NULL;
    OSStatus status = CMVideoFormatDescriptionCreate(
        kCFAllocatorDefault, kCMVideoCodecType_DolbyVisionHEVC,
        parameters->width, parameters->height, merged, &description);
    CFRelease(merged);
    if (status != noErr || !description ||
        CMFormatDescriptionGetMediaSubType(description) != kCMVideoCodecType_DolbyVisionHEVC ||
        !dv_dolby_atoms_valid(reader->profile, description)) {
        if (description) CFRelease(description);
        return NULL;
    }
    return description;
}

static bool dv_ensure_format(DVReader *reader) {
    if (reader->formatDescription) {
        return true;
    }
    if (!dv_has_required_sets(&reader->parameterSets, reader->hevc)) {
        return false;
    }

    size_t count = reader->parameterSets.count;
    const uint8_t **pointers = malloc(count * sizeof(*pointers));
    size_t *sizes = malloc(count * sizeof(*sizes));
    CFMutableDictionaryRef extensions = dv_format_extensions(reader);
    if (!pointers || !sizes || !extensions) {
        free(pointers);
        free(sizes);
        if (extensions) CFRelease(extensions);
        return false;
    }
    for (size_t i = 0; i < count; i++) {
        pointers[i] = reader->parameterSets.items[i].data;
        sizes[i] = reader->parameterSets.items[i].size;
    }

    CMFormatDescriptionRef description = NULL;
    OSStatus status;
    if (reader->hevc) {
        status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
            kCFAllocatorDefault, count, pointers, sizes, 4, extensions, &description);
    } else {
        status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
            kCFAllocatorDefault, count, pointers, sizes, 4, &description);
    }
    free(pointers);
    free(sizes);
    if (status != noErr || !description) {
        CFRelease(extensions);
        return false;
    }
    if (reader->profile &&
        (CMFormatDescriptionGetMediaSubType(description) != kCMVideoCodecType_DolbyVisionHEVC ||
         !dv_dolby_atoms_valid(reader->profile, description))) {
        CMFormatDescriptionRef dolby = dv_create_dolby_description(
            reader, description, extensions);
        CFRelease(description);
        description = dolby;
        if (!description) {
            CFRelease(extensions);
            return false;
        }
    }
    CFRelease(extensions);
    reader->formatDescription = description;
    return true;
}

static bool dv_dovi_supported(const AVDOVIDecoderConfigurationRecord *dovi) {
    if (dovi->dv_profile == 5) {
        return true;
    }
    return dovi->dv_profile == 8 &&
           (dovi->dv_bl_signal_compatibility_id == 1 ||
            dovi->dv_bl_signal_compatibility_id == 4);
}

static bool dv_read_dovi(DVReader *reader, const AVPacketSideData *sd) {
    if (!sd) {
        return true;
    }
    if (sd->size < sizeof(AVDOVIDecoderConfigurationRecord)) {
        return false;
    }
    const AVDOVIDecoderConfigurationRecord *record = (const void *)sd->data;
    reader->compatibility = record->dv_bl_signal_compatibility_id;
    if (!dv_dovi_supported(record)) {
        return false;
    }
    if (!reader->profile || memcmp(&reader->dovi, record, sizeof(reader->dovi)) != 0) {
        reader->dovi = *record;
        reader->profile = record->dv_profile;
        if (reader->formatDescription) {
            CFRelease(reader->formatDescription);
            reader->formatDescription = NULL;
        }
    }
    return true;
}

static CMTime dv_timestamp(DVReader *reader, int64_t timestamp) {
    int64_t relative = av_sat_sub64(timestamp, reader->originPTS);
    int64_t scaled = av_rescale_q_rnd(relative, reader->timeBase,
                                      (AVRational){1, DV_TIME_SCALE},
                                      AV_ROUND_NEAR_INF);
    return CMTimeMake(scaled, DV_TIME_SCALE);
}

static bool dv_convert_sample(DVReader *reader, const DVSlices *slices,
                              uint8_t **output, size_t *outputSize) {
    size_t size = 0;
    for (size_t i = 0; i < slices->count; i++) {
        DVSlice slice = slices->items[i];
        int type = dv_nal_type(reader->hevc, slice.data, slice.size);
        if (dv_is_parameter_set(reader->hevc, type)) {
            continue;
        }
        if (slice.size > SIZE_MAX - size - 4 || slice.size > UINT32_MAX) {
            return false;
        }
        size += slice.size + 4;
    }
    if (!size) {
        *output = NULL;
        *outputSize = 0;
        return true;
    }
    uint8_t *bytes = CFAllocatorAllocate(kCFAllocatorDefault, size, 0);
    if (!bytes) {
        return false;
    }
    size_t offset = 0;
    for (size_t i = 0; i < slices->count; i++) {
        DVSlice slice = slices->items[i];
        int type = dv_nal_type(reader->hevc, slice.data, slice.size);
        if (dv_is_parameter_set(reader->hevc, type)) {
            continue;
        }
        dv_write_u32(bytes, offset, (uint32_t)slice.size);
        offset += 4;
        memcpy(bytes + offset, slice.data, slice.size);
        offset += slice.size;
    }
    *output = bytes;
    *outputSize = size;
    return true;
}

// Returns 1 with a sample, 0 when this packet has no displayable payload, -1 on error.
static int dv_video_sample(DVReader *reader, const AVPacket *packet,
                           CMSampleBufferRef *out) {
    const AVPacketSideData *dovi = av_packet_side_data_get(
        packet->side_data, packet->side_data_elems, AV_PKT_DATA_DOVI_CONF);
    if (!dv_read_dovi(reader, dovi)) {
        return -1;
    }

    const AVPacketSideData *extra = av_packet_side_data_get(
        packet->side_data, packet->side_data_elems, AV_PKT_DATA_NEW_EXTRADATA);
    if (extra) {
        DVParameterSets previous = reader->parameterSets;
        memset(&reader->parameterSets, 0, sizeof(reader->parameterSets));
        reader->nalLengthSize = 4;
        if (!dv_load_extradata(reader, extra->data, extra->size)) {
            dv_parameter_sets_free(&reader->parameterSets);
            reader->parameterSets = previous;
            return -1;
        }
        dv_parameter_sets_free(&previous);
        if (reader->formatDescription) {
            CFRelease(reader->formatDescription);
            reader->formatDescription = NULL;
        }
    }

    DVSlices slices = {0};
    if (!dv_parse_slices(packet->data, packet->size, reader->nalLengthSize, &slices)) {
        return -1;
    }
    DVParameterSets updated = {0};
    bool changed = false;
    bool ok = dv_parameter_sets_apply(&reader->parameterSets, &slices,
                                      reader->hevc, &updated, &changed);
    if (!ok) {
        dv_parameter_sets_free(&updated);
        dv_slices_free(&slices);
        return -1;
    }
    if (changed && !dv_parameter_sets_equal(&updated, &reader->parameterSets,
                                             reader->hevc)) {
        dv_parameter_sets_free(&reader->parameterSets);
        reader->parameterSets = updated;
        memset(&updated, 0, sizeof(updated));
        if (reader->formatDescription) {
            CFRelease(reader->formatDescription);
            reader->formatDescription = NULL;
        }
    }
    dv_parameter_sets_free(&updated);
    if (!dv_ensure_format(reader)) {
        dv_slices_free(&slices);
        // MPEG-TS can begin between random access points. Skip those packets,
        // but never emit compressed data without a valid format description.
        return reader->parameterSets.count ? -1 : 0;
    }

    uint8_t *bytes = NULL;
    size_t size = 0;
    if (!dv_convert_sample(reader, &slices, &bytes, &size)) {
        dv_slices_free(&slices);
        return -1;
    }
    dv_slices_free(&slices);
    if (!bytes) {
        return 0;
    }

    int64_t ptsValue = packet->pts != AV_NOPTS_VALUE ? packet->pts : packet->dts;
    if (ptsValue == AV_NOPTS_VALUE) {
        CFAllocatorDeallocate(kCFAllocatorDefault, bytes);
        return -1;
    }
    CMSampleTimingInfo timing = {
        .duration = packet->duration > 0
            ? CMTimeMake(av_rescale_q_rnd(packet->duration, reader->timeBase,
                                          (AVRational){1, DV_TIME_SCALE},
                                          AV_ROUND_NEAR_INF), DV_TIME_SCALE)
            : kCMTimeInvalid,
        .presentationTimeStamp = dv_timestamp(reader, ptsValue),
        .decodeTimeStamp = packet->dts != AV_NOPTS_VALUE
            ? dv_timestamp(reader, packet->dts) : kCMTimeInvalid,
    };

    CMBlockBufferRef block = NULL;
    OSStatus status = CMBlockBufferCreateWithMemoryBlock(
        kCFAllocatorDefault, bytes, size, kCFAllocatorDefault, NULL, 0, size,
        kCMBlockBufferAssureMemoryNowFlag, &block);
    if (status != noErr || !block) {
        CFAllocatorDeallocate(kCFAllocatorDefault, bytes);
        return -1;
    }
    CMSampleBufferRef sample = NULL;
    status = CMSampleBufferCreateReady(kCFAllocatorDefault, block,
                                       reader->formatDescription, 1, 1, &timing,
                                       1, &size, &sample);
    CFRelease(block);
    if (status != noErr || !sample) {
        return -1;
    }

    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sample, true);
    if (!attachments || CFArrayGetCount(attachments) != 1) {
        CFRelease(sample);
        return -1;
    }
    CFMutableDictionaryRef values = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
    if (!(packet->flags & AV_PKT_FLAG_KEY)) {
        CFDictionarySetValue(values, kCMSampleAttachmentKey_NotSync, kCFBooleanTrue);
    }
    CFDictionarySetValue(values, kCMSampleAttachmentKey_DependsOnOthers,
                         (packet->flags & AV_PKT_FLAG_KEY) ? kCFBooleanFalse : kCFBooleanTrue);
    if (reader->prerollActive) {
        double presentation = CMTimeGetSeconds(timing.presentationTimeStamp);
        if (isfinite(presentation) && presentation + 0.000001 < reader->prerollTarget) {
            // A backward seek must decode its GOP without exposing old frames.
            // Keep this on every pre-target packet because B-frames arrive out
            // of presentation order, including after the target packet.
            CFDictionarySetValue(values, kCMSampleAttachmentKey_DoNotDisplay,
                                 kCFBooleanTrue);
        } else if (!reader->prerollEmitted) {
            // A paused synchronizer cannot advance to a future target PTS.
            // Display that decoded target immediately; later frames retain
            // their ordinary presentation timing.
            CFDictionarySetValue(values, kCMSampleAttachmentKey_DoNotDisplay,
                                 kCFBooleanFalse);
            CFDictionarySetValue(values, kCMSampleAttachmentKey_DisplayImmediately,
                                 kCFBooleanTrue);
            reader->prerollEmitted = true;
        }
    }
    if (packet->pts != AV_NOPTS_VALUE && packet->dts != AV_NOPTS_VALUE &&
        packet->pts != packet->dts) {
        CFDictionarySetValue(values, kCMSampleAttachmentKey_EarlierDisplayTimesAllowed,
                             kCFBooleanTrue);
    }
    *out = sample;
    return 1;
}

static int dv_reject_nested_open(AVFormatContext *context, AVIOContext **pb,
                                 const char *url, int flags, AVDictionary **options) {
    (void)context;
    (void)pb;
    (void)url;
    (void)flags;
    (void)options;
    return AVERROR(EPERM);
}

static int dv_select_video(AVFormatContext *format) {
    int fallback = -1;
    for (unsigned i = 0; i < format->nb_streams; i++) {
        AVStream *stream = format->streams[i];
        AVCodecParameters *parameters = stream->codecpar;
        if (parameters->codec_type != AVMEDIA_TYPE_VIDEO ||
            (stream->disposition & AV_DISPOSITION_ATTACHED_PIC)) {
            continue;
        }
        if (fallback < 0) {
            fallback = (int)i;
        }
        if (stream->disposition & AV_DISPOSITION_DEFAULT) {
            return (int)i;
        }
    }
    return fallback;
}

static int dv_local_input_open(const char *path, AVFormatContext **outFormat,
                               AVIOContext **outIO) {
    *outFormat = NULL;
    *outIO = NULL;
    if (!path || !*path) {
        return -1;
    }

    AVIOContext *io = NULL;
    AVDictionary *options = NULL;
    int result = av_dict_set(&options, "protocol_whitelist", "file", 0);
    if (result >= 0) {
        result = avio_open2(&io, path, AVIO_FLAG_READ, NULL, &options);
    }
    av_dict_free(&options);
    if (result < 0 || !io) {
        avio_closep(&io);
        return -1;
    }

    AVFormatContext *format = avformat_alloc_context();
    if (!format) {
        avio_closep(&io);
        return -1;
    }
    format->pb = io;
    format->flags |= AVFMT_FLAG_CUSTOM_IO;
    format->io_open = dv_reject_nested_open;
    format->recursion_limit = 0;
    result = avformat_open_input(&format, path, NULL, NULL);
    if (result >= 0) {
        result = avformat_find_stream_info(format, NULL);
    }
    if (result < 0) {
        avformat_close_input(&format);
        avio_closep(&io);
        return -1;
    }
    *outFormat = format;
    *outIO = io;
    return 0;
}

static int dv_reader_open(const char *path, DVReader **out) {
    if (!path || !*path || !out) {
        return -1;
    }
    *out = NULL;
    DVReader *reader = calloc(1, sizeof(*reader));
    if (!reader) {
        return -1;
    }
    reader->videoIndex = -1;
    reader->audioIndex = -1;
    reader->nalLengthSize = 4;
    reader->compatibility = 0;
    reader->packet = av_packet_alloc();
    reader->audioBuffers = CFArrayCreateMutable(kCFAllocatorDefault, 0,
                                                &kCFTypeArrayCallBacks);
    if (!reader->packet || !reader->audioBuffers) {
        dv_close(reader);
        return -1;
    }

    if (dv_local_input_open(path, &reader->format, &reader->io) < 0) {
        dv_close(reader);
        return -1;
    }

    reader->videoIndex = dv_select_video(reader->format);
    if (reader->videoIndex < 0) {
        dv_close(reader);
        return -1;
    }
    AVStream *video = reader->format->streams[reader->videoIndex];
    AVCodecParameters *parameters = video->codecpar;
    if ((parameters->codec_id != AV_CODEC_ID_HEVC &&
         parameters->codec_id != AV_CODEC_ID_H264) ||
        video->time_base.num <= 0 || video->time_base.den <= 0 ||
        parameters->width <= 0 || parameters->height <= 0 ||
        parameters->extradata_size < 0) {
        dv_close(reader);
        return -1;
    }
    reader->hevc = parameters->codec_id == AV_CODEC_ID_HEVC;
    reader->timeBase = video->time_base;

    const AVPacketSideData *dovi = av_packet_side_data_get(
        parameters->coded_side_data, parameters->nb_coded_side_data,
        AV_PKT_DATA_DOVI_CONF);
    if (dovi && (!reader->hevc || !dv_read_dovi(reader, dovi))) {
        dv_close(reader);
        return -1;
    }
    if (!dv_load_extradata(reader, parameters->extradata,
                           (size_t)parameters->extradata_size) ||
        (parameters->extradata_size > 0 && parameters->extradata[0] == 1 &&
         !dv_has_required_sets(&reader->parameterSets, reader->hevc))) {
        dv_close(reader);
        return -1;
    }

    if (video->start_time != AV_NOPTS_VALUE) {
        reader->originPTS = video->start_time;
    } else if (reader->format->start_time != AV_NOPTS_VALUE) {
        reader->originPTS = av_rescale_q(reader->format->start_time,
                                         AV_TIME_BASE_Q, reader->timeBase);
    } else {
        reader->originPTS = 0;
    }
    reader->originSeconds = reader->originPTS * av_q2d(reader->timeBase);

    // Fragmented MP4 can report the final unnormalized timestamp as the stream
    // duration. Remove the shared origin instead of exposing that offset again.
    if (video->duration != AV_NOPTS_VALUE && video->duration > 0) {
        int64_t duration = video->duration;
        if (reader->originPTS > 0 && duration > reader->originPTS) {
            duration -= reader->originPTS;
        }
        reader->duration = duration * av_q2d(reader->timeBase);
    } else if (reader->format->duration != AV_NOPTS_VALUE && reader->format->duration > 0) {
        double duration = reader->format->duration / (double)AV_TIME_BASE;
        if (reader->originSeconds > 0 && duration > reader->originSeconds) {
            duration -= reader->originSeconds;
        }
        reader->duration = duration;
    }

    int result = av_find_best_stream(reader->format, AVMEDIA_TYPE_AUDIO, -1,
                                     reader->videoIndex, NULL, 0);
    if (result >= 0) {
        reader->audioIndex = result;
        AVStream *audio = reader->format->streams[result];
        reader->audio = dv_audio_create(audio->codecpar, audio->time_base,
                                        reader->originSeconds);
        if (!reader->audio) {
            // A present but undecodable audio track is never silently dropped.
            dv_close(reader);
            return -1;
        }
    } else if (result != AVERROR_STREAM_NOT_FOUND) {
        dv_close(reader);
        return -1;
    }

    if (reader->parameterSets.count && !dv_ensure_format(reader)) {
        dv_close(reader);
        return -1;
    }
    reader->prerollActive = true;
    reader->prerollTarget = 0;
    *out = reader;
    return 0;
}

DVReader *dv_open(const char *path) {
    DVReader *reader = NULL;
    return dv_reader_open(path, &reader) == 0 ? reader : NULL;
}

void dv_close(DVReader *reader) {
    if (!reader) {
        return;
    }
    if (reader->format) {
        avformat_close_input(&reader->format);
    }
    if (reader->io) {
        avio_closep(&reader->io);
    }
    av_packet_free(&reader->packet);
    dv_parameter_sets_free(&reader->parameterSets);
    if (reader->formatDescription) {
        CFRelease(reader->formatDescription);
    }
    if (reader->audioBuffers) {
        CFRelease(reader->audioBuffers);
    }
    dv_audio_free(reader->audio);
    free(reader);
}

int dv_profile(DVReader *reader) {
    return reader ? reader->profile : -1;
}

int dv_compatibility(DVReader *reader) {
    return reader ? reader->compatibility : -1;
}

bool dv_has_audio(DVReader *reader) {
    return reader && reader->audio;
}

int dv_audio_index(DVReader *reader) {
    return reader ? reader->audioIndex : -1;
}

double dv_duration(DVReader *reader) {
    return reader ? reader->duration : 0;
}

bool dv_seek(DVReader *reader, double seconds) {
    if (!reader || reader->failed || !isfinite(seconds)) {
        return false;
    }
    if (seconds < 0) {
        seconds = 0;
    }
    if (reader->duration > 0 && seconds > reader->duration) {
        seconds = reader->duration;
    }
    if (seconds > INT64_MAX / (double)AV_TIME_BASE) {
        return false;
    }
    int64_t delta = av_rescale_q_rnd((int64_t)llround(seconds * AV_TIME_BASE),
                                     AV_TIME_BASE_Q, reader->timeBase,
                                     AV_ROUND_NEAR_INF);
    int64_t timestamp = av_sat_add64(reader->originPTS, delta);
    if (av_seek_frame(reader->format, reader->videoIndex, timestamp,
                      AVSEEK_FLAG_BACKWARD) < 0) {
        return false;
    }
    avformat_flush(reader->format);
    av_packet_unref(reader->packet);
    CFArrayRemoveAllValues(reader->audioBuffers);
    dv_audio_reset(reader->audio);
    reader->eof = false;
    reader->drainingAudio = false;
    reader->prerollActive = true;
    reader->prerollEmitted = false;
    reader->prerollTarget = seconds;
    return true;
}

static int dv_dequeue_audio(DVReader *reader, CMSampleBufferRef *out) {
    if (!CFArrayGetCount(reader->audioBuffers)) {
        return 0;
    }
    CMSampleBufferRef sample = (CMSampleBufferRef)CFArrayGetValueAtIndex(
        reader->audioBuffers, 0);
    CFRetain(sample);
    CFArrayRemoveValueAtIndex(reader->audioBuffers, 0);
    *out = sample;
    return 2;
}

static bool dv_receive_audio(DVReader *reader) {
    while (true) {
        CMSampleBufferRef sample = NULL;
        int result = dv_audio_receive(reader->audio, &sample);
        if (result < 0) {
            return false;
        }
        if (result == 0) {
            return true;
        }
        if (!sample) {
            return false;
        }
        CFArrayAppendValue(reader->audioBuffers, sample);
        CFRelease(sample);
    }
}

static int dv_drain_audio(DVReader *reader, CMSampleBufferRef *out) {
    if (reader->audio && !reader->drainingAudio) {
        if (!dv_audio_send(reader->audio, NULL)) {
            return -1;
        }
        reader->drainingAudio = true;
    }
    if (reader->audio && !dv_receive_audio(reader)) {
        return -1;
    }
    reader->eof = true;
    return dv_dequeue_audio(reader, out);
}

int dv_next(DVReader *reader, CMSampleBufferRef *out) {
    if (!out) {
        return -1;
    }
    *out = NULL;
    if (!reader || reader->failed) {
        return -1;
    }

    while (true) {
        int queued = dv_dequeue_audio(reader, out);
        if (queued || reader->eof) {
            return queued;
        }

        av_packet_unref(reader->packet);
        int result = av_read_frame(reader->format, reader->packet);
        if (result == AVERROR_EOF) {
            result = dv_drain_audio(reader, out);
            if (result < 0) {
                reader->failed = true;
            }
            return result;
        }
        if (result < 0) {
            reader->failed = true;
            return -1;
        }

        if (reader->packet->stream_index == reader->audioIndex) {
            if (!dv_audio_send(reader->audio, reader->packet)) {
                reader->failed = true;
                return -1;
            }
            if (!dv_receive_audio(reader)) {
                reader->failed = true;
                return -1;
            }
            int audioResult = dv_dequeue_audio(reader, out);
            if (audioResult) {
                return audioResult;
            }
            continue;
        }

        if (reader->packet->stream_index == reader->videoIndex) {
            int videoResult = dv_video_sample(reader, reader->packet, out);
            if (videoResult > 0) {
                return 1;
            }
            if (videoResult < 0) {
                reader->failed = true;
                return -1;
            }
        }
    }
}

int dv_probe(const char *path, int *compatibility) {
    if (compatibility) {
        *compatibility = -1;
    }
    AVFormatContext *format = NULL;
    AVIOContext *io = NULL;
    if (dv_local_input_open(path, &format, &io) < 0) {
        return -1;
    }

    int profile = -1;
    int videoIndex = dv_select_video(format);
    if (videoIndex >= 0) {
        AVCodecParameters *parameters = format->streams[videoIndex]->codecpar;
        if (parameters->codec_id == AV_CODEC_ID_HEVC ||
            parameters->codec_id == AV_CODEC_ID_H264) {
            const AVPacketSideData *sd = av_packet_side_data_get(
                parameters->coded_side_data, parameters->nb_coded_side_data,
                AV_PKT_DATA_DOVI_CONF);
            if (sd) {
                if (sd->size >= sizeof(AVDOVIDecoderConfigurationRecord)) {
                    const AVDOVIDecoderConfigurationRecord *record = (const void *)sd->data;
                    profile = record->dv_profile;
                    if (compatibility) {
                        *compatibility = record->dv_bl_signal_compatibility_id;
                    }
                }
            } else {
                profile = 0;
                if (compatibility) {
                    *compatibility = 0;
                }
            }
        }
    }
    avformat_close_input(&format);
    avio_closep(&io);
    return profile;
}
