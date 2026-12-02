// KhuaPlayer — Blu-ray PGS bitmap subtitles: .sup files and embedded tracks (see SPPgsSubtitle.hpp).
#include "SPPgsSubtitle.hpp"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <limits>

namespace sp {
namespace {

constexpr uint8_t kSegmentPDS = 0x14; // palette definition
constexpr uint8_t kSegmentODS = 0x15; // object (RLE bitmap) definition
constexpr uint8_t kSegmentPCS = 0x16; // presentation composition
constexpr uint8_t kSegmentWDS = 0x17; // window definition
constexpr uint8_t kSegmentEND = 0x80; // end of display set
// "PG" + PTS(4) + DTS(4) + type(1) + payload size(2)
constexpr size_t kSegmentHeaderBytes = 13;
constexpr int kMaxEpochPalettes = 8;  // palette ids 0..7
constexpr size_t kMaxEpochObjects = 64;
// Bomb guards beyond the cue cap: every ODS adds one object version and every
// segment at most one fragment. Real films: a few thousand of each.
constexpr size_t kMaxObjectVersions = 4 * PgsSubtitleTrack::kMaxCues;
constexpr size_t kMaxFragments = 2u * 1000 * 1000;

inline uint16_t be16(const uint8_t *p) { return (uint16_t)((p[0] << 8) | p[1]); }
inline uint32_t be24(const uint8_t *p) {
    return ((uint32_t)p[0] << 16) | ((uint32_t)p[1] << 8) | p[2];
}
inline uint32_t be32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
}

inline bool isSegmentType(uint8_t type) {
    return type == kSegmentPDS || type == kSegmentODS || type == kSegmentPCS ||
           type == kSegmentWDS || type == kSegmentEND;
}

inline bool isSegmentHeader(const uint8_t *p) {
    return p[0] == 'P' && p[1] == 'G' && isSegmentType(p[10]);
}

inline bool validDimension(int value) {
    return value > 0 && value <= PgsSubtitleTrack::kMaxCanvasDimension;
}

// 90 kHz → µs (PTS is 32 bits in the .sup framing: no overflow in int64).
inline int64_t ptsToUs(uint32_t pts) { return (int64_t)pts * 100 / 9; }

inline uint8_t clampByte(double v) {
    if (!(v > 0.0)) return 0;
    if (v >= 255.0) return 255;
    return (uint8_t)std::lround(v);
}

} // namespace

uint32_t pgsPaletteEntryToBGRA(uint32_t ycrcba, bool bt709) {
    const uint32_t alpha = ycrcba & 0xff;
    if (alpha == 0) return 0;
    const double y = 255.0 / 219.0 * ((double)((ycrcba >> 24) & 0xff) - 16.0);
    const double cr = (double)((ycrcba >> 16) & 0xff) - 128.0;
    const double cb = (double)((ycrcba >> 8) & 0xff) - 128.0;
    double r, g, b;
    if (bt709) {
        r = y + 1.792741071 * cr;
        g = y - 0.213248614 * cb - 0.532909329 * cr;
        b = y + 2.112401786 * cb;
    } else {
        r = y + 1.596026786 * cr;
        g = y - 0.391762290 * cb - 0.812967647 * cr;
        b = y + 2.017232143 * cb;
    }
    auto premultiply = [alpha](uint8_t c) -> uint32_t {
        return ((uint32_t)c * alpha + 127) / 255;
    };
    return (alpha << 24) | (premultiply(clampByte(r)) << 16) |
           (premultiply(clampByte(g)) << 8) | premultiply(clampByte(b));
}

// ── per-epoch decoder state ──
// Working palettes are copy-on-write: a version is stored only when a display
// set actually uses it, so palette memory grows with cues, not with PDS count.
struct PgsSubtitleTrack::Epoch {
    std::array<std::array<uint32_t, 256>, kMaxEpochPalettes> workPalette{};
    std::array<bool, kMaxEpochPalettes> paletteDefined{};
    std::array<int64_t, kMaxEpochPalettes> paletteVersion{}; // −1 = working copy not stored yet
    std::vector<std::pair<uint16_t, uint32_t>> objects;      // object id → object version

    struct PendingObject {
        bool active = false;
        uint16_t id = 0;
        int width = 0, height = 0;
        uint32_t expected = 0, received = 0;
        uint32_t firstFragment = 0; // .sup
        std::vector<uint8_t> bytes; // stream mode
    } ods;

    struct CompositionRef {
        uint16_t id = 0;
        bool cropped = false;
        int x = 0, y = 0, cropX = 0, cropY = 0, cropW = 0, cropH = 0;
    };
    struct PendingSet {
        bool active = false;
        int64_t startUs = 0;
        int width = 0, height = 0;
        int paletteId = 0;
        int refCount = 0;
        CompositionRef refs[2];
    } set;

    Epoch() {
        objects.reserve(kMaxEpochObjects);
        flush();
    }
    // Epoch start / acquisition point: objects and palettes defined so far are released.
    void flush() {
        paletteDefined.fill(false);
        paletteVersion.fill(-1);
        objects.clear();
    }
    void dropObject() {
        ods.active = false;
        std::vector<uint8_t>().swap(ods.bytes);
    }
    void reset() {
        flush();
        dropObject();
        set = PendingSet{};
    }
};

PgsSubtitleTrack::PgsSubtitleTrack() : epoch_(std::make_unique<Epoch>()) {}
PgsSubtitleTrack::~PgsSubtitleTrack() = default;

void PgsSubtitleTrack::clearAll() {
    data_ = nullptr;
    size_ = 0;
    cues_.clear();
    objects_.clear();
    fragments_.clear();
    palettes_.clear();
    fileSets_.clear();
    epoch_->reset();
    stream_ = false;
    changed_ = false;
    capExceeded_ = false;
    hasOpenCue_ = false;
    runHasSet_ = false;
    streamBytes_ = 0;
    compactAtObjects_ = 64;
}

// Close the pending display set: resolve its composition objects against the
// epoch and hand the result (possibly empty: a clear) to the mode's collector.
void PgsSubtitleTrack::finishSet() {
    Epoch &e = *epoch_;
    if (!e.set.active) return;
    e.set.active = false;
    const Epoch::PendingSet &set = e.set;
    PgsCue cue;
    cue.startUs = set.startUs;
    cue.canvasW = set.width;
    cue.canvasH = set.height;
    const bool canvasOk = validDimension(set.width) && validDimension(set.height);
    const bool paletteOk = set.paletteId >= 0 && set.paletteId < kMaxEpochPalettes &&
                           e.paletteDefined[(size_t)set.paletteId];
    if (canvasOk && paletteOk) {
        for (int i = 0; i < set.refCount; ++i) {
            const Epoch::CompositionRef &ref = set.refs[i];
            auto hit = std::find_if(e.objects.begin(), e.objects.end(),
                                    [&](const auto &entry) { return entry.first == ref.id; });
            if (hit == e.objects.end()) continue; // undefined object: nothing to show
            const Object &object = objects_[hit->second];
            PgsPlacement placement;
            placement.object = hit->second;
            placement.x = ref.x;
            placement.y = ref.y;
            if (ref.cropped) {
                placement.cropX = std::min(ref.cropX, object.width);
                placement.cropY = std::min(ref.cropY, object.height);
                placement.cropW = std::min(ref.cropW, object.width - placement.cropX);
                placement.cropH = std::min(ref.cropH, object.height - placement.cropY);
            } else {
                placement.cropW = object.width;
                placement.cropH = object.height;
            }
            // Visible part on the canvas; skip regions entirely off-canvas.
            const int x0 = std::max(placement.x, 0);
            const int y0 = std::max(placement.y, 0);
            const int x1 = std::min(placement.x + placement.cropW, set.width);
            const int y1 = std::min(placement.y + placement.cropH, set.height);
            if (placement.cropW <= 0 || placement.cropH <= 0 || x0 >= x1 || y0 >= y1) continue;
            if (cue.placementCount == 0) {
                cue.bboxX = x0; cue.bboxY = y0;
                cue.bboxW = x1 - x0; cue.bboxH = y1 - y0;
            } else {
                const int bx1 = std::max(cue.bboxX + cue.bboxW, x1);
                const int by1 = std::max(cue.bboxY + cue.bboxH, y1);
                cue.bboxX = std::min(cue.bboxX, x0);
                cue.bboxY = std::min(cue.bboxY, y0);
                cue.bboxW = bx1 - cue.bboxX;
                cue.bboxH = by1 - cue.bboxY;
            }
            cue.placements[cue.placementCount++] = placement;
        }
        if (cue.placementCount > 0) {
            const size_t pid = (size_t)set.paletteId;
            if (e.paletteVersion[pid] < 0) {
                e.paletteVersion[pid] = (int64_t)palettes_.size();
                palettes_.push_back(e.workPalette[pid]);
            }
            cue.palette = (uint32_t)e.paletteVersion[pid];
        }
    }
    if (stream_) {
        streamAppendSet(cue);
    } else {
        fileSets_.push_back(cue); // empty sets included: they end the previous caption
    }
}

bool PgsSubtitleTrack::storeObject(Object &&object) {
    if (!stream_) {
        objects_.push_back(std::move(object));
        return true;
    }
    const size_t bytes = object.rle.size();
    if (objects_.size() >= compactAtObjects_ || streamBytes_ + bytes > kMaxStreamBytes) {
        compactStream(); // versions only the past referenced (re-reads, finished epochs)
    }
    if (objects_.size() >= kMaxObjectVersions || streamBytes_ + bytes > kMaxStreamBytes) {
        capExceeded_ = true;
        return false;
    }
    object.rle.shrink_to_fit();
    streamBytes_ += bytes;
    objects_.push_back(std::move(object));
    return true;
}

bool PgsSubtitleTrack::handleSegment(uint8_t type, const uint8_t *payload, size_t length,
                                     int64_t ptsUs, size_t sourceOffset) {
    Epoch &e = *epoch_;
    switch (type) {
    case kSegmentPCS: {
        if (length < 11) break;
        finishSet(); // a set without END still ends where the next one starts
        e.set = Epoch::PendingSet{};
        // A packet without a timestamp cannot place its set; the segments
        // still update the epoch so the following sets decode correctly.
        e.set.active = ptsUs != kNoPts;
        e.set.startUs = ptsUs;
        e.set.width = be16(payload);
        e.set.height = be16(payload + 2);
        // payload[4] frame rate, [5..6] composition number
        const uint8_t state = payload[7];
        // payload[8] palette update flag
        e.set.paletteId = payload[9];
        const int objectCount = payload[10];
        // Epoch start / acquisition point / epoch continue: previously
        // defined objects and palettes may be released (as in FFmpeg's pgssubdec).
        if (state & 0xC0) {
            e.flush();
            e.dropObject();
        }
        size_t offset = 11;
        for (int i = 0; i < objectCount && offset + 8 <= length; ++i) {
            Epoch::CompositionRef ref;
            ref.id = be16(payload + offset);
            const uint8_t flags = payload[offset + 3];
            ref.x = be16(payload + offset + 4);
            ref.y = be16(payload + offset + 6);
            offset += 8;
            if (flags & 0x80) {
                if (offset + 8 > length) break;
                ref.cropped = true;
                ref.cropX = be16(payload + offset);
                ref.cropY = be16(payload + offset + 2);
                ref.cropW = be16(payload + offset + 4);
                ref.cropH = be16(payload + offset + 6);
                offset += 8;
            }
            // The format allows two composition objects; extras are ignored.
            if (e.set.refCount < 2) e.set.refs[e.set.refCount++] = ref;
        }
        break;
    }
    case kSegmentPDS: {
        if (length < 2) break;
        const uint8_t id = payload[0];
        if (id >= kMaxEpochPalettes) break;
        if (!e.paletteDefined[id]) {
            e.workPalette[id].fill(0);
            e.paletteDefined[id] = true;
        }
        for (size_t offset = 2; offset + 5 <= length; offset += 5) {
            const uint8_t *entry = payload + offset;
            e.workPalette[id][entry[0]] = ((uint32_t)entry[1] << 24) | ((uint32_t)entry[2] << 16) |
                                          ((uint32_t)entry[3] << 8) | entry[4];
        }
        e.paletteVersion[id] = -1; // modified: store a new version on next use
        break;
    }
    case kSegmentODS: {
        if (length < 4) break;
        const uint16_t id = be16(payload);
        const uint8_t sequence = payload[3];
        size_t offset = 4;
        Epoch::PendingObject &ods = e.ods;
        if (sequence & 0x80) { // first fragment carries the object header
            e.dropObject();
            if (length < 11) break;
            const uint32_t dataLength = be24(payload + 4); // includes width + height
            const int width = be16(payload + 7);
            const int height = be16(payload + 9);
            offset = 11;
            if (!validDimension(width) || !validDimension(height)) break;
            ods.active = true;
            ods.id = id;
            ods.width = width;
            ods.height = height;
            ods.expected = dataLength > 4 ? dataLength - 4 : 0;
            ods.received = 0;
            ods.firstFragment = (uint32_t)fragments_.size();
        } else if (!ods.active || ods.id != id) {
            break; // continuation of an object we are not assembling
        }
        if (length > offset) {
            if (stream_) {
                ods.bytes.insert(ods.bytes.end(), payload + offset, payload + length);
            } else {
                if (fragments_.size() >= kMaxFragments) return false;
                fragments_.push_back({(uint32_t)(sourceOffset + offset), (uint32_t)(length - offset)});
            }
            ods.received += (uint32_t)(length - offset);
        }
        if ((sequence & 0x40) || ods.received >= ods.expected) {
            if (!stream_ && objects_.size() >= kMaxObjectVersions) return false;
            Object object;
            object.width = ods.width;
            object.height = ods.height;
            if (stream_) {
                object.rle = std::move(ods.bytes);
            } else {
                object.firstFragment = ods.firstFragment;
                object.fragmentCount = (uint32_t)fragments_.size() - ods.firstFragment;
            }
            e.dropObject();
            auto hit = std::find_if(e.objects.begin(), e.objects.end(),
                                    [&](const auto &entry) { return entry.first == id; });
            if (!storeObject(std::move(object))) {
                // Over the stream cap: the id shows nothing rather than its stale bitmap.
                if (hit != e.objects.end()) e.objects.erase(hit);
                break;
            }
            const uint32_t version = (uint32_t)objects_.size() - 1;
            if (hit != e.objects.end()) {
                hit->second = version;
            } else if (e.objects.size() < kMaxEpochObjects) {
                e.objects.emplace_back(id, version);
            }
        }
        break;
    }
    case kSegmentEND:
        finishSet();
        break;
    default: // WDS: windows only bound the objects; positions come from the PCS
        break;
    }
    return true;
}

PgsParseResult PgsSubtitleTrack::parse(const uint8_t *data, size_t size) {
    clearAll();
    data_ = data;
    size_ = size;
    if (!data || size < kSegmentHeaderBytes || !isSegmentHeader(data)) {
        return PgsParseResult::NotPgs;
    }
    // Fragment offsets are 32-bit; callers cap .sup files far below this.
    if (size > std::numeric_limits<uint32_t>::max()) return PgsParseResult::NotPgs;

    size_t pos = 0;
    while (pos + kSegmentHeaderBytes <= size) {
        const uint8_t *header = data + pos;
        if (!isSegmentHeader(header)) {
            // Damaged framing: resynchronise on the next plausible segment header.
            const void *next = std::memchr(data + pos + 1, 'P', size - pos - 1);
            if (!next) break;
            pos = (size_t)((const uint8_t *)next - data);
            continue;
        }
        const uint32_t pts = be32(header + 2);
        const uint8_t type = header[10];
        const size_t length = be16(header + 11);
        const size_t payloadOffset = pos + kSegmentHeaderBytes;
        if (payloadOffset + length > size) break; // truncated tail
        pos = payloadOffset + length;
        if (!handleSegment(type, data + payloadOffset, length, ptsToUs(pts), payloadOffset)) {
            return PgsParseResult::TooManyCues;
        }
        if (fileSets_.size() > kMaxCues) return PgsParseResult::TooManyCues;
    }
    finishSet();

    // A caption lasts until the next display set (an empty set clears the screen).
    std::vector<PgsCue> sets;
    sets.swap(fileSets_);
    std::stable_sort(sets.begin(), sets.end(),
                     [](const PgsCue &a, const PgsCue &b) { return a.startUs < b.startUs; });
    cues_.reserve(sets.size());
    for (size_t i = 0; i < sets.size(); ++i) {
        PgsCue cue = sets[i];
        cue.endUs = i + 1 < sets.size() ? sets[i + 1].startUs : cue.startUs + kLastCueHoldUs;
        if (cue.placementCount > 0 && cue.endUs > cue.startUs) cues_.push_back(cue);
    }
    if (cues_.empty()) {
        objects_.clear();
        fragments_.clear();
        palettes_.clear();
        return PgsParseResult::NoCues;
    }
    cues_.shrink_to_fit();
    return PgsParseResult::Ok;
}

// ── stream mode ──

void PgsSubtitleTrack::beginStream() {
    clearAll();
    stream_ = true;
}

bool PgsSubtitleTrack::feedPacket(const uint8_t *data, size_t size, int64_t ptsUs) {
    if (!stream_ || !data) return false;
    changed_ = false;
    // Container packets carry bare segments; tolerate a muxer that kept the
    // .sup framing (a bare segment never starts with 'P': types are 0x14–0x80).
    const bool supFraming = size >= kSegmentHeaderBytes && isSegmentHeader(data);
    const size_t headerBytes = supFraming ? kSegmentHeaderBytes : 3;
    size_t pos = 0;
    while (pos + headerBytes <= size) {
        const uint8_t *header = data + pos;
        if (supFraming ? !isSegmentHeader(header) : !isSegmentType(header[0])) break;
        const uint8_t type = header[headerBytes - 3];
        const size_t length = be16(header + headerBytes - 2);
        const size_t payloadOffset = pos + headerBytes;
        if (payloadOffset + length > size) break; // a segment cut by the packet end is dropped
        handleSegment(type, data + payloadOffset, length, ptsUs, 0);
        pos = payloadOffset + length;
    }
    return changed_;
}

bool PgsSubtitleTrack::discontinuity() {
    if (!stream_) return false;
    // Partial sets/objects and the epoch belong to the old position; so does
    // the open caption (its end lies somewhere the new position may never read).
    epoch_->reset();
    runHasSet_ = false;
    const bool changed = dropOpenCue();
    compactStream();
    return changed;
}

namespace {
std::vector<PgsCue>::iterator cueStartingAt(std::vector<PgsCue> &cues, int64_t startUs) {
    return std::lower_bound(cues.begin(), cues.end(), startUs,
                            [](const PgsCue &cue, int64_t value) { return cue.startUs < value; });
}
} // namespace

bool PgsSubtitleTrack::dropOpenCue() {
    if (!hasOpenCue_) return false;
    hasOpenCue_ = false;
    auto it = cueStartingAt(cues_, openStartUs_);
    if (it == cues_.end() || it->startUs != openStartUs_) return false;
    cues_.erase(it);
    return true;
}

// A display set decoded from the stream (empty = clear). Starts are unique in
// the table: a set at the start of a cue already present is a re-read.
void PgsSubtitleTrack::streamAppendSet(const PgsCue &set) {
    if (runHasSet_ && set.startUs < runLastSetUs_) {
        // Timestamps went backwards inside one run (timestamp reset): the open
        // caption's end is unknown.
        changed_ |= dropOpenCue();
    } else if (hasOpenCue_) {
        auto open = cueStartingAt(cues_, openStartUs_);
        if (set.startUs > openStartUs_ && open != cues_.end() && open->startUs == openStartUs_) {
            open->endUs = set.startUs; // the next set ends the caption
            hasOpenCue_ = false;
            changed_ = true;
        } else {
            changed_ |= dropOpenCue(); // a set at the same instant replaces it
        }
    }
    runHasSet_ = true;
    runLastSetUs_ = set.startUs;
    if (set.placementCount > 0) {
        auto it = cueStartingAt(cues_, set.startUs);
        if (it != cues_.end() && it->startUs == set.startUs) {
            // Re-read after a backward seek: the stored cue already has its end.
        } else if (cues_.size() >= kMaxCues) {
            capExceeded_ = true;
        } else {
            PgsCue cue = set;
            cue.endUs = kOpenEndUs;
            cues_.insert(it, cue);
            hasOpenCue_ = true;
            openStartUs_ = set.startUs;
            changed_ = true;
        }
    }
    if (pruneStream()) {
        changed_ = true;
        compactStream();
    }
}

// Forget cues outside [read position ± kStreamRetainUs]; the demuxer reads
// them again when playback gets there. The open cue starts at the read
// position, so it always stays.
bool PgsSubtitleTrack::pruneStream() {
    if (!runHasSet_) return false;
    constexpr int64_t kMin = std::numeric_limits<int64_t>::min();
    constexpr int64_t kMax = std::numeric_limits<int64_t>::max();
    const int64_t lo = runLastSetUs_ >= kMin + kStreamRetainUs ? runLastSetUs_ - kStreamRetainUs : kMin;
    const int64_t hi = runLastSetUs_ <= kMax - kStreamRetainUs ? runLastSetUs_ + kStreamRetainUs : kMax;
    const size_t before = cues_.size();
    cues_.erase(std::remove_if(cues_.begin(), cues_.end(),
                               [&](const PgsCue &cue) { return cue.endUs <= lo || cue.startUs > hi; }),
                cues_.end());
    return cues_.size() != before;
}

// Keep only the object and palette versions a cue or the current epoch still
// uses; the owned RLE of everything else is released.
void PgsSubtitleTrack::compactStream() {
    constexpr uint32_t kUnmapped = std::numeric_limits<uint32_t>::max();
    Epoch &e = *epoch_;
    std::vector<uint32_t> objectMap(objects_.size(), kUnmapped);
    std::vector<Object> objects;
    size_t bytes = 0;
    auto keepObject = [&](uint32_t &version) {
        if (objectMap[version] == kUnmapped) {
            objectMap[version] = (uint32_t)objects.size();
            bytes += objects_[version].rle.size();
            objects.push_back(std::move(objects_[version]));
        }
        version = objectMap[version];
    };
    std::vector<uint32_t> paletteMap(palettes_.size(), kUnmapped);
    std::vector<std::array<uint32_t, 256>> palettes;
    auto keepPalette = [&](uint32_t &version) {
        if (paletteMap[version] == kUnmapped) {
            paletteMap[version] = (uint32_t)palettes.size();
            palettes.push_back(palettes_[version]);
        }
        version = paletteMap[version];
    };
    for (PgsCue &cue : cues_) {
        for (int i = 0; i < cue.placementCount; ++i) keepObject(cue.placements[i].object);
        if (cue.placementCount > 0) keepPalette(cue.palette);
    }
    for (auto &entry : e.objects) keepObject(entry.second);
    for (int64_t &version : e.paletteVersion) {
        if (version < 0) continue;
        uint32_t kept = (uint32_t)version;
        keepPalette(kept);
        version = kept;
    }
    objects_.swap(objects);
    palettes_.swap(palettes);
    streamBytes_ = bytes;
    compactAtObjects_ = std::max<size_t>(64, objects_.size() * 2);
}

long PgsSubtitleTrack::cueAt(int64_t us, int64_t *fromUs, int64_t *toUs) const {
    auto it = std::upper_bound(cues_.begin(), cues_.end(), us,
                               [](int64_t value, const PgsCue &cue) { return value < cue.startUs; });
    const size_t next = (size_t)(it - cues_.begin());
    if (next > 0 && us < cues_[next - 1].endUs) {
        if (fromUs) *fromUs = cues_[next - 1].startUs;
        if (toUs) *toUs = cues_[next - 1].endUs;
        return (long)(next - 1);
    }
    if (fromUs) *fromUs = next > 0 ? cues_[next - 1].endUs : std::numeric_limits<int64_t>::min();
    if (toUs) *toUs = next < cues_.size() ? cues_[next].startUs : std::numeric_limits<int64_t>::max();
    return -1;
}

void PgsSubtitleTrack::render(size_t index, uint32_t *dst, size_t strideInPixels) const {
    const PgsCue &cue = cues_[index];
    for (int row = 0; row < cue.bboxH; ++row) {
        std::fill_n(dst + (size_t)row * strideInPixels, (size_t)cue.bboxW, 0u);
    }
    uint32_t lut[256];
    const bool bt709 = cue.canvasH > 576;
    const std::array<uint32_t, 256> &palette = palettes_[cue.palette];
    for (int i = 0; i < 256; ++i) lut[i] = pgsPaletteEntryToBGRA(palette[(size_t)i], bt709);
    for (int i = 0; i < cue.placementCount; ++i) {
        const PgsPlacement &placement = cue.placements[i];
        decodeObject(objects_[placement.object], placement, cue.bboxX, cue.bboxY,
                     cue.bboxW, cue.bboxH, lut, dst, strideInPixels);
    }
}

void PgsSubtitleTrack::decodeObject(const Object &object, const PgsPlacement &placement,
                                    int originX, int originY, int boxW, int boxH,
                                    const uint32_t lut[256], uint32_t *dst,
                                    size_t strideInPixels) const {
    // Object pixel (ox, oy) lands on box pixel (ox + shiftX, oy + shiftY) when it
    // lies inside the crop region.
    const int shiftX = placement.x - placement.cropX - originX;
    const int shiftY = placement.y - placement.cropY - originY;
    const int colLo = std::max(placement.cropX, -shiftX);
    const int colHi = std::min(placement.cropX + placement.cropW, boxW - shiftX);
    const int rowLo = std::max(placement.cropY, -shiftY);
    const int rowHi = std::min(placement.cropY + placement.cropH, boxH - shiftY);
    if (colLo >= colHi || rowLo >= rowHi) return;

    // Byte reader across the object's fragments in the source stream (.sup),
    // or over its owned copy (stream mode).
    const Fragment *fragment = fragments_.data() + object.firstFragment;
    const Fragment *fragmentEnd = fragment + object.fragmentCount;
    const uint8_t *p = nullptr, *end = nullptr;
    if (!object.rle.empty()) {
        p = object.rle.data();
        end = p + object.rle.size();
        fragment = fragmentEnd;
    }
    auto next = [&](uint8_t &out) -> bool {
        while (p == end) {
            if (fragment == fragmentEnd) return false;
            p = data_ + fragment->offset;
            end = p + fragment->length;
            ++fragment;
        }
        out = *p++;
        return true;
    };

    int ox = 0, oy = 0;
    uint8_t byte = 0;
    while (oy < rowHi && next(byte)) {
        uint32_t color = byte;
        int run = 1;
        if (byte == 0) {
            uint8_t flags = 0;
            if (!next(flags)) break;
            if (flags == 0) { // end of line
                ox = 0;
                ++oy;
                continue;
            }
            run = flags & 0x3f;
            if (flags & 0x40) {
                uint8_t low = 0;
                if (!next(low)) break;
                run = (run << 8) | low;
            }
            color = 0;
            if (flags & 0x80) {
                uint8_t c = 0;
                if (!next(c)) break;
                color = c;
            }
        }
        if (oy >= rowLo) {
            const int a = std::max(ox, colLo);
            const int b = std::min(ox + run, colHi);
            const uint32_t pixel = lut[color];
            if (a < b && pixel != 0) {
                std::fill_n(dst + (size_t)(oy + shiftY) * strideInPixels + (size_t)(a + shiftX),
                            (size_t)(b - a), pixel);
            }
        }
        // Overlong lines are cut at the object width; the rest waits for end-of-line.
        ox = std::min(ox + run, object.width);
    }
}

} // namespace sp
