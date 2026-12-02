// KhuaPlayer — Blu-ray PGS bitmap subtitles: parser + RLE decoder.
//
// Pure C++ with no FFmpeg or libass dependency. External .sup files need no
// extra FFmpeg components (neither the pgssub decoder nor the sup demuxer is in
// the component allowlist), and embedded PGS tracks use only the packets the
// Matroska and MPEG-TS demuxers already deliver. Neither path loads the libass
// subtitle chain.
//
// Model: PGS is a sequence of segments (PCS/WDS/PDS/ODS/END). A display set is
// PCS ... END. It takes effect at the PTS of its PCS and lasts until the next
// display set (a set without objects clears the screen). Objects (ODS RLE
// bitmaps) and palettes (PDS) persist across sets within an epoch and are all
// discarded when the PCS composition state is nonzero (epoch start or
// acquisition point), matching the flush rule of FFmpeg's pgssubdec.
//
// Both input modes share the same segment handling:
// - Whole file (external .sup, parse): builds only an index (the cue table, the
//   fragment offsets of each object version in the source bytes, and palette
//   versions) and decodes no bitmap. RLE is decoded on demand in render, so the
//   source bytes must stay valid for the lifetime of the track. The caller owns
//   them; this class does not copy them.
// - Stream (embedded tracks, beginStream + feedPacket): segments in container
//   packets have no 13-byte "PG"+PTS+DTS header, so timing comes from the packet
//   PTS. A packet is invalid once the call returns, so object RLE is copied into
//   memory owned by this class. The end of the newest cue is known only when the
//   next display set arrives (until then it is kOpenEndUs). On a seek,
//   discontinuity() discards the epoch and any open cue but keeps cues whose end
//   is known, so a caption that began before the keyframe a backward seek lands
//   on stays visible. A re-read set with the same start is the same cue. Only
//   cues within kStreamRetainUs of the read position are kept, so memory follows
//   that window rather than the length of the film.
#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <memory>
#include <vector>

namespace sp {

// One composition object as shown on the PGS canvas (crop already applied).
struct PgsPlacement {
    uint32_t object = 0; // index into the track's object versions
    int x = 0, y = 0;    // canvas position of the shown region's top-left
    int cropX = 0, cropY = 0, cropW = 0, cropH = 0; // shown region inside the object
};

struct PgsCue {
    int64_t startUs = 0;
    int64_t endUs = 0;
    int canvasW = 0, canvasH = 0; // PCS video size (the canvas the positions refer to)
    uint32_t palette = 0;         // index into the track's palette versions
    int placementCount = 0;
    PgsPlacement placements[2];
    // Bounding box of all placements, clipped to the canvas (always non-empty).
    int bboxX = 0, bboxY = 0, bboxW = 0, bboxH = 0;
};

enum class PgsParseResult {
    Ok,
    NotPgs,      // the stream does not start with a PGS segment
    NoCues,      // well-formed framing, but nothing displayable
    TooManyCues, // more display sets than any real disc carries (bomb guard)
};

class PgsSubtitleTrack {
public:
    // Upper bounds (bomb guards; real Blu-ray PGS: canvas 1920x1080 or
    // 3840x2160, objects ≤ canvas, a feature film has a few thousand sets).
    static constexpr int kMaxCanvasDimension = 4096;
    static constexpr size_t kMaxCues = 200000;
    // A stream that ends while a caption is still shown (truncated .sup; a disc
    // always closes with an empty set) holds the last caption this long.
    static constexpr int64_t kLastCueHoldUs = 10 * 1000000LL;
    // Stream mode: endUs of the newest cue until the next display set arrives.
    static constexpr int64_t kOpenEndUs = std::numeric_limits<int64_t>::max();
    // Stream mode: packet without a timestamp (its display set cannot be placed).
    static constexpr int64_t kNoPts = std::numeric_limits<int64_t>::min();
    // Stream mode: cues are kept while they overlap [read position ± this].
    static constexpr int64_t kStreamRetainUs = 5 * 60 * 1000000LL;
    // Stream mode: owned RLE bytes (a film's whole track is ~20–60 MB; the
    // retention window keeps a few MB). New objects past this are dropped.
    static constexpr size_t kMaxStreamBytes = 64u << 20;

    PgsSubtitleTrack();
    ~PgsSubtitleTrack();
    PgsSubtitleTrack(const PgsSubtitleTrack &) = delete;
    PgsSubtitleTrack &operator=(const PgsSubtitleTrack &) = delete;

    // Parse a complete .sup byte stream. `data` must stay valid and unchanged
    // for the lifetime of this object (render() decodes from it lazily).
    PgsParseResult parse(const uint8_t *data, size_t size);

    // ── Stream mode (embedded tracks) ──
    // Start an empty track fed packet by packet; drops whatever was loaded.
    void beginStream();
    // One container packet: segments as type(1) + size(2) + payload (Matroska
    // S_HDMV/PGS blocks, M2TS PES payloads; .sup-framed packets are accepted
    // too). Segments split across packets are not reassembled (as pgssubdec).
    // A display set starts at the PTS of the packet that carries its PCS.
    // The bytes are copied; returns true when the cue table changed.
    bool feedPacket(const uint8_t *data, size_t size, int64_t ptsUs);
    // The demuxer jumped (seek): the following packets do not continue the
    // previous ones. Returns true when the cue table changed.
    bool discontinuity();
    bool isStream() const { return stream_; }
    // A stream-mode cap (cue count / owned bytes) dropped something.
    bool capExceeded() const { return capExceeded_; }
    // Stream mode: RLE bytes currently owned (diagnostics and tests).
    size_t streamBytes() const { return streamBytes_; }

    size_t cueCount() const { return cues_.size(); }
    const PgsCue &cue(size_t index) const { return cues_[index]; }

    // Cue visible at `us` (−1 = none). The interval [fromUs, toUs) is the span
    // over which the answer stays the same: the cue's own span, or the silent
    // gap around `us` (toUs = INT64_MAX after the last cue).
    long cueAt(int64_t us, int64_t *fromUs, int64_t *toUs) const;

    // Decode cue `index` into its bounding box as premultiplied BGRA8
    // (uint32 = A<<24 | R<<16 | G<<8 | B, i.e. MTLPixelFormatBGRA8Unorm bytes on
    // little-endian). `dst` must hold bboxH rows of `strideInPixels` (≥ bboxW).
    // The box is cleared first; colors are sRGB-encoded like libass output.
    void render(size_t index, uint32_t *dst, size_t strideInPixels) const;

private:
    struct Fragment {
        uint32_t offset; // into the source bytes
        uint32_t length;
    };
    struct Object {
        int width = 0, height = 0;
        uint32_t firstFragment = 0, fragmentCount = 0; // .sup: slices of the source bytes
        std::vector<uint8_t> rle;                      // stream mode: owned copy
    };
    struct Epoch; // per-epoch decoder state (SPPgsSubtitle.cpp)

    void clearAll();
    // Returns false when a .sup bomb guard trips (parse gives up).
    bool handleSegment(uint8_t type, const uint8_t *payload, size_t length,
                       int64_t ptsUs, size_t sourceOffset);
    void finishSet();
    bool storeObject(Object &&object);
    void streamAppendSet(const PgsCue &set);
    bool dropOpenCue();
    bool pruneStream();
    void compactStream();

    void decodeObject(const Object &object, const PgsPlacement &placement,
                      int originX, int originY, int boxW, int boxH,
                      const uint32_t lut[256], uint32_t *dst,
                      size_t strideInPixels) const;

    const uint8_t *data_ = nullptr;
    size_t size_ = 0;
    std::vector<PgsCue> cues_;
    std::vector<Object> objects_;
    std::vector<Fragment> fragments_;
    // Raw palette entries per version: Y<<24 | Cr<<16 | Cb<<8 | Alpha.
    std::vector<std::array<uint32_t, 256>> palettes_;
    std::unique_ptr<Epoch> epoch_;
    std::vector<PgsCue> fileSets_; // parse(): every display set in stream order

    // Stream mode
    bool stream_ = false;
    bool changed_ = false;     // the current feed changed the cue table
    bool capExceeded_ = false;
    bool hasOpenCue_ = false;  // the newest cue still waits for its end
    int64_t openStartUs_ = 0;
    bool runHasSet_ = false;   // a display set arrived since the last discontinuity
    int64_t runLastSetUs_ = 0; // its start (the read position)
    size_t streamBytes_ = 0;
    size_t compactAtObjects_ = 64; // compact once this many object versions exist
};

// YCbCr (limited range) + alpha → premultiplied BGRA8, BT.709 for HD canvases
// and BT.601 for SD (height ≤ 576), the same convention as FFmpeg's pgssubdec.
uint32_t pgsPaletteEntryToBGRA(uint32_t ycrcba, bool bt709);

} // namespace sp
