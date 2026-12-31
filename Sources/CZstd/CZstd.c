#include "CZstd.h"
#include <errno.h>
#include <stdlib.h>
#include <unistd.h>

#undef DEBUGLEVEL
#undef ZSTD_LEGACY_SUPPORT
#undef ZSTD_MULTITHREAD
#undef ZSTD_TRACE
#undef ZSTD_DISABLE_ASM
// Use upstream's checked Huffman path even for frames without a content checksum.
#undef HUF_DISABLE_FAST_DECODE
#define HUF_DISABLE_FAST_DECODE 1
#define ZSTD_HEAPMODE 1
#include "zstddeclib.inc"

#define AMZSTD_WINDOW_LOG 23

struct AMZstdReader {
    ZSTD_DCtx *context;
    int fd;
    int status; // 0 = active, 1 = clean EOF, <0 = latched error
    ZSTD_inBuffer input;
    unsigned char bytes[128 * 1024];
};

AMZstdReader *AMZstdCreate(void) {
    AMZstdReader *reader = calloc(1, sizeof(*reader));
    if (!reader) return NULL;
    reader->fd = -1;
    reader->status = -1;
    reader->context = ZSTD_createDCtx();
    if (!reader->context) {
        free(reader);
        return NULL;
    }
    return reader;
}

void AMZstdFree(AMZstdReader *reader) {
    if (!reader) return;
    ZSTD_freeDCtx(reader->context);
    free(reader);
}

static ssize_t readMore(AMZstdReader *reader, size_t offset) {
    ssize_t count;
    do {
        count = read(reader->fd, reader->bytes + offset, sizeof(reader->bytes) - offset);
    } while (count < 0 && errno == EINTR);
    return count < 0 ? -2 : count;
}

static ssize_t refill(AMZstdReader *reader) {
    ssize_t count = readMore(reader, 0);
    if (count < 0) return count;
    reader->input = (ZSTD_inBuffer){reader->bytes, (size_t)count, 0};
    return count;
}

int AMZstdReset(AMZstdReader *reader, int fd) {
    if (!reader || fd < 0) return -2;
    reader->fd = fd;
    reader->status = -1;
    reader->input = (ZSTD_inBuffer){reader->bytes, 0, 0};
    if (ZSTD_isError(ZSTD_DCtx_reset(reader->context, ZSTD_reset_session_only)) ||
        ZSTD_isError(ZSTD_DCtx_setParameter(reader->context, ZSTD_d_windowLogMax, AMZSTD_WINDOW_LOG))) {
        reader->status = -2;
        return -2;
    }
    size_t buffered = 0;
    while (buffered < ZSTD_FRAMEHEADERSIZE_MAX) {
        ssize_t count = readMore(reader, buffered);
        if (count < 0) {
            reader->status = (int)count;
            return (int)count;
        }
        if (count == 0) break;
        buffered += (size_t)count;
    }
    reader->input = (ZSTD_inBuffer){reader->bytes, buffered, 0};
    // Validate the frame header up front, rejecting skippable frames and windows above 8 MiB.
    ZSTD_FrameHeader header;
    if (ZSTD_getFrameHeader(&header, reader->bytes, reader->input.size) != 0 ||
        header.frameType != ZSTD_frame ||
        header.windowSize > (1ULL << AMZSTD_WINDOW_LOG)) {
        reader->status = -1;
        return -1;
    }
    reader->status = 0;
    return 0;
}

ssize_t AMZstdRead(AMZstdReader *reader, void *buffer, size_t capacity) {
    if (!reader || (!buffer && capacity > 0)) return -2;
    if (reader->status < 0) return reader->status;
    if (reader->status > 0 || capacity == 0) return 0;
    ZSTD_outBuffer output = {buffer, capacity, 0};
    while (reader->status == 0 && !output.pos) {
        if (reader->input.pos == reader->input.size) {
            ssize_t count = refill(reader);
            if (count < 0) {
                reader->status = (int)count;
                return count;
            }
        }
        size_t remaining = ZSTD_decompressStream(reader->context, &output, &reader->input);
        if (ZSTD_isError(remaining)) {
            reader->status = -1;
            return -1;
        }
        if (!remaining) {
            // Codex writes one Zstandard frame per rollout; reject trailing bytes across read boundaries too.
            if (reader->input.pos != reader->input.size) {
                reader->status = -1;
                return -1;
            }
            ssize_t count = refill(reader);
            if (count != 0) {
                reader->status = count < 0 ? (int)count : -1;
                return reader->status;
            }
            reader->status = 1;
        } else if (!reader->input.size && !output.pos) {
            reader->status = -1;
            return -1;
        }
    }
    return (ssize_t)output.pos;
}
