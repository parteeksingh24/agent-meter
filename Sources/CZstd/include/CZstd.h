#ifndef AGENT_METER_CZSTD_H
#define AGENT_METER_CZSTD_H

#include <stddef.h>
#include <sys/types.h>

typedef struct AMZstdReader AMZstdReader;

AMZstdReader *AMZstdCreate(void);
void AMZstdFree(AMZstdReader *reader);

/// Prepares the decoder for a borrowed file descriptor at byte 0.
/// Returns 0 on success, -1 for an invalid or unsupported frame header (>8 MiB window), -2 for I/O or internal error.
int AMZstdReset(AMZstdReader *reader, int fd);

/// Decodes up to `capacity` bytes into `buffer`.
/// Returns >0 byte count, 0 at clean EOF of a single complete frame, -1 for corrupt, truncated, or trailing data, -2 for I/O error.
ssize_t AMZstdRead(AMZstdReader *reader, void *buffer, size_t capacity);

#endif
