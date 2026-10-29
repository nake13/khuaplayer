// Shared by the caption audio and subtitle readers: decide at a demuxer EOF
// whether the file really ended. Captions publish a file only for complete
// input, so an EOF that is really "the download has not arrived yet" must not
// look like a clean end. Only the container's own declaration is used, never
// how far the last cue or packet is from the declared duration: sparse
// subtitles and audio that stops early are both legitimate.
#pragma once

#include <stdint.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

typedef enum {
    SPCaptionSourceEndComplete = 0, // complete, or nothing declared to compare against
    SPCaptionSourceEndTruncated = 1, // the container declares data past the physical end
    SPCaptionSourceEndGrowing = 2,  // the file grew after it was opened (still downloading/recording)
} SPCaptionSourceEnd;

// NSError domain the readers use for these two outcomes (code = SPCaptionSourceEnd).
#define SPCaptionSourceErrorDomain @"SPCaptionSource"

static inline bool spCapSourcePread(int fd, int64_t pos, uint8_t *buf, size_t len) {
    size_t done = 0;
    while (done < len) {
        ssize_t n = pread(fd, buf + done, len - done, (off_t)(pos + (int64_t)done));
        if (n <= 0) return false;
        done += (size_t)n;
    }
    return true;
}

// EBML variable-length size. Returns its length in bytes (0 = invalid);
// `unknown` is set for the all-ones "unknown size" value used by live writers.
static inline int spCapEbmlSize(const uint8_t *p, size_t avail, uint64_t *value, bool *unknown) {
    if (avail == 0 || p[0] == 0) return 0;
    int len = 1;
    while (len <= 8 && !(p[0] & (0x80 >> (len - 1)))) ++len;
    if (len > 8 || (size_t)len > avail) return 0;
    uint64_t v = p[0] & (0xFF >> len);
    bool allOnes = v == (uint64_t)(0xFF >> len);
    for (int i = 1; i < len; ++i) {
        v = (v << 8) | p[i];
        allOnes = allOnes && p[i] == 0xFF;
    }
    *value = v;
    *unknown = allOnes;
    return len;
}

// Matroska/WebM: the Segment element's declared size runs past the file end.
static inline bool spCapMatroskaTruncated(int fd, int64_t size) {
    uint8_t head[64];
    if (size < (int64_t)sizeof(head) || !spCapSourcePread(fd, 0, head, sizeof(head))) return false;
    if (!(head[0] == 0x1A && head[1] == 0x45 && head[2] == 0xDF && head[3] == 0xA3)) return false;
    uint64_t hsz = 0; bool hun = false;
    int hsl = spCapEbmlSize(head + 4, sizeof(head) - 4, &hsz, &hun);
    if (hsl == 0 || hun || hsz > 4096) return false;
    int64_t segPos = 4 + hsl + (int64_t)hsz;
    uint8_t seg[16];
    if (segPos + (int64_t)sizeof(seg) > size || !spCapSourcePread(fd, segPos, seg, sizeof(seg))) return false;
    if (!(seg[0] == 0x18 && seg[1] == 0x53 && seg[2] == 0x80 && seg[3] == 0x67)) return false;
    uint64_t ssz = 0; bool sun = false;
    int ssl = spCapEbmlSize(seg + 4, sizeof(seg) - 4, &ssz, &sun);
    if (ssl == 0 || sun) return false; // unknown size: nothing declared
    int64_t segData = segPos + 4 + ssl;
    return ssz > (uint64_t)(size > segData ? size - segData : 0);
}

static inline bool spCapIsMp4BoxType(const uint8_t *t) {
    static const char *const known[] = {"ftyp", "styp", "moov", "mdat", "moof", "mfra", "free", "skip",
                                        "wide", "uuid", "meta", "sidx", "pdin", "pnot", "emsg", "prft"};
    for (const char *k : known) if (memcmp(t, k, 4) == 0) return true;
    return false;
}

// ISO BMFF / QuickTime: a known top-level box declares a size past the file end
// (moov-first files cut inside mdat, fragmented files cut inside a fragment).
static inline bool spCapMp4Truncated(int fd, int64_t size) {
    uint8_t h[16];
    if (size < 16 || !spCapSourcePread(fd, 0, h, 16) || !spCapIsMp4BoxType(h + 4)) return false;
    int64_t pos = 0;
    for (int boxes = 0; boxes < 100000 && pos + 8 <= size; ++boxes) {
        if (!spCapSourcePread(fd, pos, h, 8)) return false;
        if (!spCapIsMp4BoxType(h + 4)) return false; // trailing data we do not understand
        uint64_t box = ((uint64_t)h[0] << 24) | ((uint64_t)h[1] << 16) | ((uint64_t)h[2] << 8) | h[3];
        if (box == 0) return false; // extends to the end of the file by definition
        if (box == 1) {
            if (pos + 16 > size) return true;
            if (!spCapSourcePread(fd, pos + 8, h + 8, 8)) return false;
            box = 0;
            for (int i = 8; i < 16; ++i) box = (box << 8) | h[i];
            if (box < 16) return false;
        } else if (box < 8) {
            return false;
        }
        if (box > (uint64_t)(size - pos)) return true;
        pos += (int64_t)box;
    }
    return false;
}

// Called once per demuxer EOF. `openedSize` is the size the reader's I/O layer
// was bounded to when it opened the file.
static inline SPCaptionSourceEnd spCapSourceEndState(int fd, int64_t openedSize) {
    if (fd < 0 || openedSize <= 0) return SPCaptionSourceEndComplete;
    struct stat sb;
    if (fstat(fd, &sb) == 0 && (int64_t)sb.st_size > openedSize) return SPCaptionSourceEndGrowing;
    if (spCapMatroskaTruncated(fd, openedSize) || spCapMp4Truncated(fd, openedSize)) return SPCaptionSourceEndTruncated;
    return SPCaptionSourceEndComplete;
}
