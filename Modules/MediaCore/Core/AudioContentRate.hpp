// KhuaPlayer audio content-rate estimator (pure, no FFmpeg/Objective-C dependency).
//
// A stream's declared sample rate is not always the rate its content was sampled at;
// for example, 44.1 kHz AAC whose header claims 48 kHz plays 8.8% fast and drifts
// ahead of the picture. When there is a picture to sync with, the container timeline
// is the truth: the ratio of packet timestamp gaps to declared-rate packet durations
// becomes the correction, and the decoder resamples from the corrected input rate.
// The ratio's error comes from per-pair remainders (with several frames per PES the
// whole difference lands on the last pair). Remainders cancel only within a contiguous
// run of counted pairs, so the bound is largest remainder x runs / span. One rule:
// after at least 1 s, adopt the cumulative ratio when it deviates from the current
// correction by more than twice that bound (and by more than 0.01%), then start over.
// Constant deviations settle within a second, PES-quantized ones converge step by step,
// healthy streams never trigger, and a ratio within the bound of 1 returns to the
// declared rate. The PTS discipline absorbs the transition and any residual on the
// cumulative sample timeline, so A/V sync stays bounded. Audio-only playback is
// excluded: raw ADTS/AC-3 timestamps are synthesized from the initial rate.
//
// Pairs whose timestamp gap exceeds the packet duration by more than 100 ms (holes,
// timeline jumps) or is negative (rewinds) are ignored. Zero and small gaps must be
// counted: when a packet is shorter than the container's timestamp step (TrueHD/MLP in
// Matroska, 0.833 ms packets on a millisecond grid), rounding turns some gaps into zero
// and stretches the rest, and only together do they give the true rate. Dropping the
// zero gaps once left a constant 1.2 ratio that lowered the pitch of every such track.
// Real overlaps still raise the error bound through their remainder. Losses the
// audio thread knows about break the pair. Container-level losses are invisible to the
// decoder but leave a whole-number multiple of the packet duration (within 0.1 packet),
// unlike rate stretch, so those pairs are ignored too; an 11-frame-PES 44.1 kHz mislabel
// (remainder 0.97) is therefore missed and left to the PTS discipline.
#pragma once

#include <cmath>
#include <cstdint>

namespace sp {

struct AudioContentRateEstimator {
    static constexpr int kOutRate = 48000;
    static constexpr double kHoleUs = 100000.0;
    static constexpr double kMinSpanUs = 1000000.0;
    static constexpr double kMinDev = 0.0001;

    double scale = 1.0;

    void resetWindows() {
        prevPtsUs_ = -1;
        prevDeclUs_ = 0;
        cumPts_ = cumDecl_ = maxCarryUs_ = 0;
        runs_ = 0;
        lastIncluded_ = false;
    }

    void resetAll() {
        resetWindows();
        scale = 1.0;
    }

    void notePacketLost() {
        prevPtsUs_ = -1;
        prevDeclUs_ = 0;
        lastIncluded_ = false;
    }

    bool feed(int64_t ptsUs, int64_t outFrames, double appliedScale) {
        if (outFrames <= 0 || appliedScale <= 0) return false;
        const double declUs = (double)outFrames * 1e6 / kOutRate / appliedScale;
        bool changed = false;
        if (prevPtsUs_ >= 0) {
            const double raw = (double)(ptsUs - prevPtsUs_);
            const double lostPackets = (raw - prevDeclUs_) / prevDeclUs_;
            const bool wholePacketsLost =
                lostPackets >= 0.9 && std::fabs(lostPackets - std::round(lostPackets)) <= 0.1;
            if (raw >= 0 && raw <= prevDeclUs_ + kHoleUs && !wholePacketsLost) {
                if (!lastIncluded_) ++runs_;
                lastIncluded_ = true;
                cumPts_ += raw;
                cumDecl_ += prevDeclUs_;
                maxCarryUs_ = std::fmax(maxCarryUs_, std::fabs(raw - prevDeclUs_));
                changed = evaluate();
            } else {
                lastIncluded_ = false;
            }
        }
        if (changed) {

            prevPtsUs_ = -1;
            prevDeclUs_ = 0;
        } else {
            prevPtsUs_ = ptsUs;
            prevDeclUs_ = declUs;
        }
        return changed;
    }

private:
    int64_t prevPtsUs_ = -1;
    double prevDeclUs_ = 0;
    double cumPts_ = 0, cumDecl_ = 0;
    double maxCarryUs_ = 0;
    int runs_ = 0;
    bool lastIncluded_ = false;

    bool evaluate() {
        if (cumDecl_ < kMinSpanUs) return false;
        const double ratio = cumPts_ / cumDecl_;
        const double bound = 2.0 * maxCarryUs_ * (runs_ > 0 ? runs_ : 1) / cumDecl_;
        const double target = std::fabs(ratio - 1.0) <= bound ? 1.0 : ratio;
        const double dev = std::fabs(target / scale - 1.0);
        if (dev <= bound || dev <= kMinDev || target < 0.5 || target > 2.0) return false;
        scale = target;
        cumPts_ = cumDecl_ = maxCarryUs_ = 0;
        runs_ = 0;
        lastIncluded_ = false;
        return true;
    }
};

} // namespace sp
