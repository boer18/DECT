#include "VorbisPreview.h"
#define STB_VORBIS_NO_PUSHDATA_API
#include "../Vendor/stb_vorbis.c"

double dect_vorbis_duration(const char *path) {
    stb_vorbis *stream = stb_vorbis_open_filename(path, NULL, NULL);
    if (!stream) return 0;
    double duration = stb_vorbis_stream_length_in_seconds(stream);
    stb_vorbis_close(stream);
    return duration;
}

int16_t *dect_vorbis_decode(const char *path, int *rate, int *channels, int *frames) {
    stb_vorbis *stream = stb_vorbis_open_filename(path, NULL, NULL);
    if (!stream) return NULL;
    stb_vorbis_info info = stb_vorbis_get_info(stream);
    unsigned int length = stb_vorbis_stream_length_in_samples(stream);
    // Bound peak preview memory, including malformed streams that claim a huge duration.
    const unsigned int max_samples = 64 * 1024 * 1024;
    if (!info.sample_rate || info.channels < 1 || info.channels > 8 ||
        !length || length > max_samples / (unsigned int)info.channels) {
        stb_vorbis_close(stream);
        return NULL;
    }
    int sample_count = (int)length * info.channels;
    int16_t *pcm = malloc((size_t)sample_count * sizeof(*pcm));
    if (pcm) {
        int decoded = stb_vorbis_get_samples_short_interleaved(stream, info.channels, pcm, sample_count);
        if (decoded == (int)length) {
            *rate = (int)info.sample_rate;
            *channels = info.channels;
            *frames = decoded;
        } else {
            free(pcm);
            pcm = NULL;
        }
    }
    stb_vorbis_close(stream);
    return pcm;
}
