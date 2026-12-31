#ifndef LINGJU_H
#define LINGJU_H
#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// Process-local generation handles. Zero means closed/failure. A successful retry
// retires its input handle. Closing a stale or already closed handle is harmless.
uint64_t lj_session_create(void);
uint64_t lj_session_retry(uint64_t handle);
void lj_session_close(uint64_t handle);
uint8_t lj_session_stage(uint64_t handle); // 0 closed, 1 connecting, 2 connected, 3 disconnected

typedef struct {
    const uint8_t *pixels; // BGRA8, little-endian macOS
    size_t count, width, height, stride;
} LJFrameView;

// Synchronous, once at most, on the calling thread. The pointer is borrowed
// for the callback only. The callback may close its own session.
typedef void (*LJFrameVisitor)(void *context, LJFrameView frame);
bool lj_session_read(uint64_t handle, void *context, LJFrameVisitor visitor);

// Packet kind: 0 protobuf envelope, 1 H.264, 2 HEVC, 3 pointer,
// 4 UTF-8 text, 5 backspace, 6 return, 7 VP8, 8 VP9, 9 AV1. Borrowed for the call only.
typedef struct {
    uint8_t kind, key;
    int32_t display, x, y, mask;
    int64_t pts;
    const uint8_t *data;
    size_t count;
} LJPacket;
typedef void (*LJPacketVisitor)(void *context, LJPacket packet);
// Kind 0 decodes to one or more packets. Other kinds encode to one envelope.
// No transport or UI dispatch is performed. A false result yields no callbacks.
bool lj_wire_transform(LJPacket input, void *context, LJPacketVisitor visitor);

// Only the fixed-size framing around one H.264 / HEVC payload, by value.
// prefix_len == 0 rejects malformed or oversized video before allocation.
typedef struct {
    uint8_t prefix[32], suffix[16];
    uint8_t prefix_len, suffix_len;
} LJVideoLayout;
LJVideoLayout lj_video_layout(uint8_t kind, int32_t display, int64_t pts,
                              uint8_t key, size_t length);

// One canonical hardware frame. The range refers to the synchronous
// caller's own storage. length == 0 selects the general protobuf decoder.
typedef struct {
    size_t offset, length;
    int64_t pts;
    int32_t display;
    uint8_t kind, key;
} LJVideoSpan;
LJVideoSpan lj_video_span(const uint8_t *bytes, size_t count);

typedef struct LJSoftwareDecoder LJSoftwareDecoder;
LJSoftwareDecoder *lj_decoder_create(uint8_t kind);
void lj_decoder_destroy(LJSoftwareDecoder *decoder);
bool lj_decoder_decode(LJSoftwareDecoder *decoder, const uint8_t *bytes, size_t count,
                       uint32_t *width, uint32_t *height);
bool lj_decoder_copy(LJSoftwareDecoder *decoder, uint8_t *dst, size_t stride, size_t length);

#ifdef LINGJU_TESTS
// Only linked into offline tests, absent from the shipping archive.
bool lj_fixture_frame(uint64_t handle, uint8_t marker);
#endif

#ifdef __cplusplus
}
#endif
#endif
