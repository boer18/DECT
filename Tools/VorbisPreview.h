#include <stdint.h>

double dect_vorbis_duration(const char *path);
// The caller frees the returned interleaved PCM buffer.
int16_t *dect_vorbis_decode(const char *path, int *rate, int *channels, int *frames);
