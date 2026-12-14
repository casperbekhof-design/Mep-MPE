// Mep-MPE: curve model (no REAPER or Cocoa code here, so it is easy to test)
// Written from scratch for Mep-MPE by Moksie Meppie.
#pragma once
#include <vector>
#include <cmath>
#include <algorithm>

namespace mep {

// REAPER CC shapes
enum Shape { kSquare = 0, kLinear = 1, kSmooth = 2, kFastStart = 3, kFastEnd = 4, kBezier = 5 };

struct CurvePoint {
  double ppq = 0;   // position (take PPQ)
  double v = 0;     // value: semitones for pitch, 0..127 for slide/pressure
  int shape = kSmooth;  // shape of the segment that starts here
};

struct Note {
  int idx = -1;
  double s = 0, e = 0;    // start/end PPQ
  int ch = 0, pitch = 60, vel = 100;
  bool sel = false, muted = false;
  std::vector<CurvePoint> pts; // pitch points inside the note (sorted)
};

inline double clampd(double v, double a, double b) { return v < a ? a : (v > b ? b : v); }

// value of a curve at ppq
inline double eval(const std::vector<CurvePoint>& pts, double ppq, double neutral = 0) {
  if (pts.empty()) return neutral;
  if (ppq <= pts.front().ppq) return pts.front().v;
  for (size_t i = 0; i + 1 < pts.size(); ++i) {
    const CurvePoint& a = pts[i];
    const CurvePoint& b = pts[i + 1];
    if (ppq < b.ppq) {
      double t = (ppq - a.ppq) / std::max(1e-9, b.ppq - a.ppq);
      switch (a.shape) {
        case kSquare: return a.v;
        case kSmooth: t = t * t * (3 - 2 * t); break;
        case kFastStart: t = 1 - (1 - t) * (1 - t); break;
        case kFastEnd: t = t * t; break;
        default: break;
      }
      return a.v + (b.v - a.v) * t;
    }
  }
  return pts.back().v;
}

// 14-bit pitch bend <-> semitones
inline int pb_raw(double semis, double range) {
  int raw = (int)std::lround(semis / range * 8192.0 + 8192.0);
  return raw < 0 ? 0 : (raw > 16383 ? 16383 : raw);
}
inline double pb_semis(int raw, double range) { return (raw - 8192) / 8192.0 * range; }

// Vibrato on top of a base curve, sampled into points.
// start/end are 0..1 of the note, rate in Hz (uses seconds via secs()), depth in cents.
struct Vibrato { double start = 0.15, end = 1.0, rate = 5.5, depth = 35; };

} // namespace mep
