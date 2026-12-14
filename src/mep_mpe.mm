// Mep-MPE — Ableton-style per-note expression (Pitch, Slide, Pressure) inside REAPER's own MIDI editor.
// Written from scratch for Mep-MPE by Moksie Meppie. MIT licence (see LICENSE).
//
// How it works
//  * A transparent Cocoa view is laid over the piano roll (child window 1001 of
//    the MIDI editor). It draws every note's pitch curve and a small toolbar.
//  * While editing is off, the view lets every click through to REAPER.
//    While it is on, clicks in the notes area are ours.
//  * Screen mapping comes from the take's CFGEDITVIEW (start ppq, px per ppq,
//    top row, row height); one piano-roll row = one semitone.
//  * Curves are plain MIDI: pitch bend points with REAPER's own CC shapes on a
//    member channel (2-16) of the note, so REAPER plays them without us.

#import <Cocoa/Cocoa.h>
#include <string>
#include <vector>
#include <cstring>
#include <cmath>
#include <cstdio>
#include <set>

#define SWELL_PROVIDED_BY_APP
#define REAPERAPI_IMPLEMENT
#define REAPERAPI_MINIMAL
#define REAPERAPI_WANT_ShowConsoleMsg
#define REAPERAPI_WANT_MIDIEditor_GetActive
#define REAPERAPI_WANT_MIDIEditor_GetTake
#define REAPERAPI_WANT_GetMediaItemTake_Item
#define REAPERAPI_WANT_GetMediaItemTakeInfo_Value
#define REAPERAPI_WANT_GetItemStateChunk
#define REAPERAPI_WANT_MIDI_CountEvts
#define REAPERAPI_WANT_MIDI_GetNote
#define REAPERAPI_WANT_MIDI_SetNote
#define REAPERAPI_WANT_MIDI_GetCC
#define REAPERAPI_WANT_MIDI_SetCC
#define REAPERAPI_WANT_MIDI_GetCCShape
#define REAPERAPI_WANT_MIDI_SetCCShape
#define REAPERAPI_WANT_MIDI_InsertCC
#define REAPERAPI_WANT_MIDI_DeleteCC
#define REAPERAPI_WANT_MIDI_Sort
#define REAPERAPI_WANT_MIDI_GetGrid
#define REAPERAPI_WANT_MIDI_GetHash
#define REAPERAPI_WANT_MIDI_GetProjQNFromPPQPos
#define REAPERAPI_WANT_MIDI_GetPPQPosFromProjQN
#define REAPERAPI_WANT_MIDI_GetProjTimeFromPPQPos
#define REAPERAPI_WANT_GetToggleCommandStateEx
#define REAPERAPI_WANT_Undo_OnStateChange_Item
#define REAPERAPI_WANT_GetExtState
#define REAPERAPI_WANT_SetExtState
#define REAPERAPI_WANT_RefreshToolbar2
#define REAPERAPI_WANT_GetSetMediaItemTakeInfo_String
#include "reaper_plugin_functions.h"
// SWELL defines min/max as macros; we use std::min/std::max
#undef min
#undef max

#include "model.h"

using namespace mep;

// ------------------------------------------------------------------
// State
// ------------------------------------------------------------------
static reaper_plugin_info_t* g_rec = nullptr;
static void* (*JS_FindChildByID)(void*, int) = nullptr;
static int g_cmdMain = 0, g_cmdMidi = 0;

enum Mode { kModePoints = 0, kModeSmooth = 1, kModeFlat = 2 };
static bool g_editing = false;
static int g_mode = kModePoints;
static int g_lane = kPitch;

static const char* EXT = "MepMIDI";            // shared with the Mep-MIDI scripts
static const double kPanelH = 96;               // Slide/Pressure panel height
static const char* kLaneNames[3] = { "Pitch", "Slide", "Pressure" };

static double bendRange() {
  const char* s = GetExtState(EXT, "mpe_bend_range");
  double v = (s && *s) ? atof(s) : 48.0;
  return v >= 1 ? v : 48.0;
}

struct View {
  bool ok = false;
  double start = 0, hzoom = 1, vscroll = 0, rowh = 10;
  int timebase = 0;
  double rulerH = 64;             // notes area starts below the ruler
  double lanesH = 0;              // REAPER's CC lanes at the bottom
};

struct Model {
  MediaItem_Take* take = nullptr;
  std::string hash;
  std::vector<Note> notes;
};

static Model g_model;
static View g_view;
static double g_viewReadT = 0;
static std::string g_viewSig;
static MediaItem_Take* g_viewTake = nullptr;

static double now() { return [NSDate timeIntervalSinceReferenceDate]; }

// Which notes carry a Mep-MPE curve ("start:pitch"), kept in the take so it survives restarts
static std::set<std::string> g_owned;
static MediaItem_Take* g_ownedTake = nullptr;
static std::string noteKey(double s, int pitch) { char b[64]; snprintf(b, sizeof(b), "%.0f:%d", s, pitch); return b; }

static void loadOwned(MediaItem_Take* take) {
  g_owned.clear(); g_ownedTake = take;
  static char buf[65536];
  buf[0] = 0;
  if (!GetSetMediaItemTakeInfo_String(take, "P_EXT:MepMPE_owned", buf, false)) return;
  std::string all(buf);
  size_t p = 0;
  while (p < all.size()) {
    size_t q = all.find(';', p);
    if (q == std::string::npos) q = all.size();
    if (q > p) g_owned.insert(all.substr(p, q - p));
    p = q + 1;
  }
}
static void saveOwned(MediaItem_Take* take) {
  std::string all;
  for (const std::string& k : g_owned) { if (all.size() > 60000) break; all += k; all += ';'; }
  std::vector<char> buf(all.begin(), all.end()); buf.push_back(0);
  GetSetMediaItemTakeInfo_String(take, "P_EXT:MepMPE_owned", buf.data(), true);
}

// ------------------------------------------------------------------
// MIDI messages per lane
// ------------------------------------------------------------------
// lane of a CC event, or -1; value in lane units
static int laneOf(int chanmsg, int m2, int m3, double range, double* v) {
  if (chanmsg == 0xE0) { *v = pb_semis(m3 * 128 + m2, range); return kPitch; }
  if (chanmsg == 0xB0 && m2 == 74) { *v = m3; return kSlide; }
  if (chanmsg == 0xD0) { *v = m2; return kPressure; }
  return -1;
}
static void laneMsg(int lane, double v, double range, int* chanmsg, int* m2, int* m3) {
  if (lane == kPitch) { int raw = pb_raw(v, range); *chanmsg = 0xE0; *m2 = raw & 127; *m3 = raw >> 7; }
  else if (lane == kSlide) { *chanmsg = 0xB0; *m2 = 74; *m3 = (int)clampd(std::lround(v), 0, 127); }
  else { *chanmsg = 0xD0; *m2 = (int)clampd(std::lround(v), 0, 127); *m3 = 0; }
}

// ------------------------------------------------------------------
// Reading REAPER
// ------------------------------------------------------------------
static View readView(MediaItem_Take* take) {
  View v;
  MediaItem* item = GetMediaItemTake_Item(take);
  if (!item) return v;
  std::vector<char> buf(1 << 20);
  if (!GetItemStateChunk(item, buf.data(), (int)buf.size(), false)) {
    buf.resize(16 << 20);
    if (!GetItemStateChunk(item, buf.data(), (int)buf.size(), false)) return v;
  }
  std::string chunk(buf.data());
  int takeNum = (int)GetMediaItemTakeInfo_Value(take, "IP_TAKENUMBER");
  size_t pos = 0;
  for (int i = 0; i < takeNum; ++i) {
    size_t n = chunk.find("\nTAKE", pos + 1);
    if (n == std::string::npos) break;
    pos = n;
  }
  size_t endPos = chunk.find("\nTAKE", pos + 1);
  std::string tc = chunk.substr(pos, endPos == std::string::npos ? std::string::npos : endPos - pos);

  size_t p = tc.find("CFGEDITVIEW ");
  if (p == std::string::npos) return v;
  double f[4] = {0, 0, 0, 0};
  if (sscanf(tc.c_str() + p + 12, "%lf %lf %lf %lf", &f[0], &f[1], &f[2], &f[3]) != 4) return v;
  v.start = f[0]; v.hzoom = f[1]; v.vscroll = f[2]; v.rowh = f[3];
  p = tc.find("CFGEDIT ");
  if (p != std::string::npos) {
    const char* c = tc.c_str() + p + 8;     // 19th field = timebase (0 = beats)
    int field = 1;
    while (*c && *c != '\n' && field < 19) { if (*c == ' ') ++field; ++c; }
    if (field == 19) v.timebase = atoi(c);
  }
  size_t lp = 0;                            // "VELLANE type height ..."
  while ((lp = tc.find("\nVELLANE ", lp + 1)) != std::string::npos) {
    int type = 0, h = 0;
    if (sscanf(tc.c_str() + lp + 9, "%d %d", &type, &h) == 2 && h > 0) v.lanesH += h;
  }
  const char* top = GetExtState(EXT, "pr_top");
  if (top && *top) v.rulerH = atof(top);
  v.ok = v.hzoom > 0 && v.rowh > 0 && (v.timebase == 0 || v.timebase == 4);
  return v;
}

static std::string takeHash(MediaItem_Take* take) {
  char h[256] = {0};
  MIDI_GetHash(take, false, h, sizeof(h));
  return std::string(h);
}

static void loadModel(MediaItem_Take* take) {
  if (take != g_ownedTake) loadOwned(take);
  g_model.take = take;
  g_model.hash = takeHash(take);
  g_model.notes.clear();
  int notecnt = 0, cccnt = 0, txtcnt = 0;
  MIDI_CountEvts(take, &notecnt, &cccnt, &txtcnt);
  for (int i = 0; i < notecnt; ++i) {
    Note n; n.idx = i;
    MIDI_GetNote(take, i, &n.sel, &n.muted, &n.s, &n.e, &n.ch, &n.pitch, &n.vel);
    g_model.notes.push_back(n);
  }
  double range = bendRange();
  for (int i = 0; i < cccnt; ++i) {
    bool sel, mut; double ppq; int chanmsg, chan, m2, m3;
    if (!MIDI_GetCC(take, i, &sel, &mut, &ppq, &chanmsg, &chan, &m2, &m3)) continue;
    if (chan < 1) continue;
    double v = 0;
    int lane = laneOf(chanmsg, m2, m3, range, &v);
    if (lane < 0) continue;
    // the event belongs to the note on this channel that started last before it
    Note* owner = nullptr;
    for (Note& n : g_model.notes) {
      if (n.ch == chan && ppq >= n.s - 0.5 && ppq < n.e - 0.5) {
        if (!owner || n.s > owner->s + 0.5 ||
            (std::fabs(n.s - owner->s) < 0.5 && g_owned.count(noteKey(n.s, n.pitch)))) owner = &n;
      }
    }
    if (!owner) continue;
    int shape = 0; double bz = 0;
    MIDI_GetCCShape(take, i, &shape, &bz);
    CurvePoint pt; pt.ppq = ppq; pt.v = v; pt.shape = shape; pt.tension = bz;
    owner->L[lane].push_back(pt);
  }
  for (Note& n : g_model.notes)
    for (int l = 0; l < 3; ++l)
      std::sort(n.L[l].begin(), n.L[l].end(), [](const CurvePoint& a, const CurvePoint& b) { return a.ppq < b.ppq; });
}

static bool hasAnyCurve(const Note& n) { return !n.L[0].empty() || !n.L[1].empty() || !n.L[2].empty(); }

// ------------------------------------------------------------------
// Writing
// ------------------------------------------------------------------
static bool overlapsSameChannel(const Note& n, int ch) {
  for (const Note& o : g_model.notes) {
    if (o.idx == n.idx || o.ch != ch) continue;
    if (o.s < n.e && o.e > n.s) return true;
  }
  return false;
}

// Move a note and its expression events to channel c
static void moveToChannel(MediaItem_Take* take, Note& n, int c) {
  int notecnt = 0, cccnt = 0, txt = 0;
  MIDI_CountEvts(take, &notecnt, &cccnt, &txt);
  double range = bendRange();
  if (n.ch >= 1 && hasAnyCurve(n)) {
    for (int i = 0; i < cccnt; ++i) {
      bool sel, mut; double ppq; int chanmsg, chan, m2, m3; double v;
      if (!MIDI_GetCC(take, i, &sel, &mut, &ppq, &chanmsg, &chan, &m2, &m3)) continue;
      if (chan != n.ch || ppq < n.s - 0.5 || ppq >= n.e - 0.5 || laneOf(chanmsg, m2, m3, range, &v) < 0) continue;
      bool ns = true;
      MIDI_SetCC(take, i, nullptr, nullptr, nullptr, nullptr, &c, nullptr, nullptr, &ns);
    }
  }
  MIDI_SetNote(take, n.idx, nullptr, nullptr, nullptr, nullptr, &c, nullptr, nullptr, nullptr);
  n.ch = c;
}

// make sure the note sits alone on a member channel (2-16); returns its channel or -1
static int ensureChannel(MediaItem_Take* take, Note& n) {
  if (n.ch >= 1 && !overlapsSameChannel(n, n.ch)) return n.ch;
  for (int c = 1; c < 16; ++c) {
    if (!overlapsSameChannel(n, c)) { moveToChannel(take, n, c); MIDI_Sort(take); return c; }
  }
  return -1;
}

// Replace one lane of one note with its points.
static void writeLane(MediaItem_Take* take, Note& n, int lane) {
  if (ensureChannel(take, n) < 0) return;
  g_owned.insert(noteKey(n.s, n.pitch));
  saveOwned(take);
  double range = bendRange();
  std::vector<CurvePoint>& pts = n.L[lane];
  int notecnt = 0, cccnt = 0, txt = 0;
  MIDI_CountEvts(take, &notecnt, &cccnt, &txt);
  for (int i = cccnt - 1; i >= 0; --i) {
    bool sel, mut; double ppq; int chanmsg, chan, m2, m3; double v;
    if (!MIDI_GetCC(take, i, &sel, &mut, &ppq, &chanmsg, &chan, &m2, &m3)) continue;
    if (chan == n.ch && ppq >= n.s - 0.5 && ppq < n.e - 0.5 && laneOf(chanmsg, m2, m3, range, &v) == lane)
      MIDI_DeleteCC(take, i);
  }
  for (const CurvePoint& p : pts) {
    int cm, m2, m3;
    laneMsg(lane, p.v, range, &cm, &m2, &m3);
    MIDI_InsertCC(take, false, n.muted, std::floor(p.ppq + 0.5), cm, n.ch, m2, m3);
  }
  MIDI_Sort(take);
  if (!pts.empty()) {                      // shapes: REAPER plays the curve between the points
    MIDI_CountEvts(take, &notecnt, &cccnt, &txt);
    for (int i = 0; i < cccnt; ++i) {
      bool sel, mut; double ppq; int chanmsg, chan, m2, m3; double v;
      if (!MIDI_GetCC(take, i, &sel, &mut, &ppq, &chanmsg, &chan, &m2, &m3)) continue;
      if (chan != n.ch || ppq < n.s - 0.5 || ppq >= n.e - 0.5 || laneOf(chanmsg, m2, m3, range, &v) != lane) continue;
      int shape = kSquare; double tension = 0;
      for (size_t k = 0; k < pts.size(); ++k)
        if (std::fabs(std::floor(pts[k].ppq + 0.5) - ppq) < 0.5 && k + 1 < pts.size()) {
          shape = pts[k].shape; tension = pts[k].tension;
        }
      bool ns = true;
      MIDI_SetCCShape(take, i, shape, tension, &ns);
    }
    MIDI_Sort(take);
  }
  // every other note on this channel starts neutral in this lane, so it inherits nothing
  for (Note& o : g_model.notes) {
    if (o.idx == n.idx || o.ch != n.ch) continue;
    bool hasStart = false;
    for (const CurvePoint& p : o.L[lane]) if (std::fabs(p.ppq - o.s) < 0.5) hasStart = true;
    if (!hasStart) {
      int cm, m2, m3;
      laneMsg(lane, laneNeutral(lane), range, &cm, &m2, &m3);
      MIDI_InsertCC(take, false, o.muted, o.s, cm, o.ch, m2, m3);
      CurvePoint z; z.ppq = o.s; z.v = laneNeutral(lane); z.shape = kSquare;
      o.L[lane].insert(o.L[lane].begin(), z);
    }
  }
  MIDI_Sort(take);
}

// ------------------------------------------------------------------
// Tidying up after normal editing (new or moved notes):
//  * two notes overlapping on one member channel: the one without a curve moves
//  * a note that would start with expression left over from an earlier note
//    gets a neutral value at its start (per lane)
// Runs after the MIDI changed, when no mouse button is down. No undo point of its own.
// ------------------------------------------------------------------
static bool reconcile(MediaItem_Take* take) {
  bool changed = false;
  double range = bendRange();
  std::vector<Note>& notes = g_model.notes;
  int notecnt = 0, cccnt = 0, txt = 0;
  MIDI_CountEvts(take, &notecnt, &cccnt, &txt);
  struct Ev { double ppq; double v; };
  std::vector<std::vector<Ev>> per[3];
  for (int l = 0; l < 3; ++l) per[l].resize(16);
  std::set<std::string> hasStartEv;
  for (int i = 0; i < cccnt; ++i) {
    bool sel, mut; double ppq; int chanmsg, chan, m2, m3; double v;
    if (!MIDI_GetCC(take, i, &sel, &mut, &ppq, &chanmsg, &chan, &m2, &m3)) continue;
    int l = laneOf(chanmsg, m2, m3, range, &v);
    if (l < 0 || chan < 1 || chan >= 16) continue;
    per[l][chan].push_back({ppq, v});
    char k[64]; snprintf(k, sizeof(k), "%d:%.0f", chan, ppq);
    hasStartEv.insert(k);
  }
  auto owns = [&](const Note& n) {
    if (g_owned.count(noteKey(n.s, n.pitch))) return 2;
    char k[64]; snprintf(k, sizeof(k), "%d:%.0f", n.ch, n.s);
    return hasStartEv.count(k) ? 1 : 0;
  };
  // 1. overlaps
  for (size_t i = 0; i < notes.size(); ++i) {
    for (size_t j = i + 1; j < notes.size(); ++j) {
      Note& a = notes[i]; Note& b = notes[j];
      if (a.ch < 1 || a.ch != b.ch || !(a.s < b.e && a.e > b.s)) continue;
      if (!hasAnyCurve(a) && !hasAnyCurve(b) && owns(a) == 0 && owns(b) == 0) continue;
      Note& mover = (owns(a) >= owns(b)) ? b : a;
      for (int c = 1; c < 16; ++c) {
        if (!overlapsSameChannel(mover, c)) {
          int cc = c;
          MIDI_SetNote(take, mover.idx, nullptr, nullptr, nullptr, nullptr, &cc, nullptr, nullptr, nullptr);
          mover.ch = c; for (int l = 0; l < 3; ++l) mover.L[l].clear();
          changed = true; break;
        }
      }
    }
  }
  // 2. leftovers
  for (int l = 0; l < 3; ++l) {
    for (auto& v : per[l]) std::sort(v.begin(), v.end(), [](const Ev& a, const Ev& b) { return a.ppq < b.ppq; });
    double neutral = laneNeutral(l);
    for (const Note& n : notes) {
      if (n.ch < 1 || n.ch >= 16) continue;
      const std::vector<Ev>& ev = per[l][n.ch];
      if (ev.empty()) continue;
      bool atStart = false; double before = neutral;
      for (const Ev& e : ev) {
        if (std::fabs(e.ppq - n.s) < 0.5) atStart = true;
        if (e.ppq < n.s - 0.5) before = e.v;
      }
      if (!atStart && std::fabs(before - neutral) > 0.01) {
        int cm, m2, m3;
        laneMsg(l, neutral, range, &cm, &m2, &m3);
        MIDI_InsertCC(take, false, n.muted, n.s, cm, n.ch, m2, m3);
        changed = true;
      }
    }
  }
  if (changed) MIDI_Sort(take);
  return changed;
}

// ------------------------------------------------------------------
// Screen mapping (overlay coordinates = piano roll client coordinates)
// ------------------------------------------------------------------
static double g_boundsH = 0;     // overlay height, set while drawing/handling
static double xOf(double ppq) { return (ppq - g_view.start) * g_view.hzoom; }
static double ppqOf(double x) { return x / g_view.hzoom + g_view.start; }
static double rowTop(int pitch) { return g_view.rulerH + (127 - g_view.vscroll - pitch) * g_view.rowh; }
static double notesBottom() { return g_boundsH - g_view.lanesH; }
static NSRect panelRect(double w) { return NSMakeRect(0, notesBottom() - kPanelH, w, kPanelH); }

// y of a value in the current lane, for a note
static double yOf(const Note& n, double v) {
  if (g_lane == kPitch) return rowTop(n.pitch) + g_view.rowh / 2 - v * g_view.rowh;
  double b = notesBottom() - 8, t = notesBottom() - kPanelH + 18;
  return b - v / 127.0 * (b - t);
}
static double valueAt(const Note& n, double y) {
  if (g_lane == kPitch) return ((rowTop(n.pitch) + g_view.rowh / 2) - y) / g_view.rowh;
  double b = notesBottom() - 8, t = notesBottom() - kPanelH + 18;
  return clampd((b - y) / (b - t) * 127.0, 0, 127);
}
static double snapValue(double v, bool free) {
  if (g_lane == kPitch) {
    double r = bendRange();
    return clampd(free ? v : std::round(v), -r, r);
  }
  return clampd(std::round(v), 0, 127);
}

static double snapPPQ(MediaItem_Take* take, double ppq, bool free) {
  if (free || GetToggleCommandStateEx(32060, 1014) != 1) return ppq;
  double g = MIDI_GetGrid(take, nullptr, nullptr);
  if (g <= 0) return ppq;
  double qn = MIDI_GetProjQNFromPPQPos(take, ppq);
  return MIDI_GetPPQPosFromProjQN(take, std::floor(qn / g + 0.5) * g);
}
static double gridPPQAt(MediaItem_Take* take, double ppq) {
  double g = MIDI_GetGrid(take, nullptr, nullptr);
  return MIDI_GetPPQPosFromProjQN(take, MIDI_GetProjQNFromPPQPos(take, ppq) + g) - ppq;
}

static std::vector<CurvePoint>& cur(Note& n) { return n.L[g_lane]; }
static const std::vector<CurvePoint>& cur(const Note& n) { return n.L[g_lane]; }

// ------------------------------------------------------------------
// Overlay view
// ------------------------------------------------------------------
enum DragKind { kDragNone, kDragPoint, kDragBend };

@interface MepOverlay : NSView {
@public
  int selNote;          // index in g_model.notes, -1 = none
  int dragPoint;        // point index while dragging
  int dragKind;
  int hoverPoint, hoverNote;
  bool dragging, changed;
  NSPoint downAt;
  double bendStart;
  double lastClickT; int lastClickPoint;
}
@end

static MepOverlay* g_overlay = nil;
static NSView* g_host = nil;

// toolbar: MPE | Pitch Slide Pressure | Points Smooth Flat
static const int kNumButtons = 7;
static const char* kButtons[kNumButtons] = { "MPE", "Pitch", "Slide", "Pressure", "Points [P]", "Smooth [S]", "Flat [0]" };
static const double kButtonW[kNumButtons] = { 58, 46, 46, 66, 82, 88, 70 };
static NSRect toolbarRect() {
  double w = 0; int n = g_editing ? kNumButtons : 1;
  for (int i = 0; i < n; ++i) w += kButtonW[i];
  return NSMakeRect(6, 4, w, 22);
}

static NSColor* rgb(int r, int g, int b, double a = 1) {
  return [NSColor colorWithCalibratedRed:r / 255.0 green:g / 255.0 blue:b / 255.0 alpha:a];
}

@implementation MepOverlay

- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent*)e { return YES; }

// --- hit tests -----------------------------------------------------
- (int)noteAt:(NSPoint)q {
  int best = -1;
  for (size_t i = 0; i < g_model.notes.size(); ++i) {
    const Note& n = g_model.notes[i];
    double top = rowTop(n.pitch);
    if (q.x >= xOf(n.s) && q.x < xOf(n.e) && q.y >= top && q.y < top + g_view.rowh) best = (int)i;
  }
  return best;
}
// a note sounding at x (for the Slide/Pressure panel): the selected one first, else the highest
- (int)noteAtX:(double)x {
  if (selNote >= 0 && x >= xOf(g_model.notes[selNote].s) && x < xOf(g_model.notes[selNote].e)) return selNote;
  int best = -1;
  for (size_t i = 0; i < g_model.notes.size(); ++i) {
    const Note& n = g_model.notes[i];
    if (x >= xOf(n.s) && x < xOf(n.e) && (best < 0 || n.pitch > g_model.notes[best].pitch)) best = (int)i;
  }
  return best;
}
- (int)pointAt:(NSPoint)q note:(int)ni {
  if (ni < 0) return -1;
  const Note& n = g_model.notes[ni];
  const std::vector<CurvePoint>& pts = cur(n);
  if (pts.size() > 24) return -1;          // dense curves (LFO, Glissando): no handles
  int best = -1; double bd = 10 * 10;
  for (size_t k = 0; k < pts.size(); ++k) {
    double dx = xOf(pts[k].ppq) - q.x, dy = yOf(n, pts[k].v) - q.y;
    double d = dx * dx + dy * dy;
    if (d < bd) { bd = d; best = (int)k; }
  }
  return best;
}
// segment of the selected note's curve under the mouse (index of its first point), or -1
- (int)segmentAt:(NSPoint)q note:(int)ni {
  if (ni < 0) return -1;
  const Note& n = g_model.notes[ni];
  const std::vector<CurvePoint>& pts = cur(n);
  if (pts.size() < 2 || pts.size() > 24) return -1;
  double ppq = ppqOf(q.x);
  for (size_t k = 0; k + 1 < pts.size(); ++k) {
    if (ppq > pts[k].ppq && ppq < pts[k + 1].ppq) {
      double y = yOf(n, eval(pts, ppq, laneNeutral(g_lane)));
      return std::fabs(y - q.y) < 7 ? (int)k : -1;
    }
  }
  return -1;
}
- (bool)inPanel:(NSPoint)q {
  return g_lane != kPitch && NSPointInRect(q, panelRect(self.bounds.size.width));
}

- (NSView*)hitTest:(NSPoint)p {
  NSPoint q = [self convertPoint:p fromView:[self superview]];
  g_boundsH = self.bounds.size.height;
  if (NSPointInRect(q, toolbarRect())) return self;
  if (!g_editing || !g_view.ok || q.y < g_view.rulerH || q.y >= notesBottom()) return nil;
  if ([self inPanel:q]) return self;
  // only notes, points and the selected curve are ours; empty space stays REAPER's
  if ([self pointAt:q note:selNote] >= 0 || [self segmentAt:q note:selNote] >= 0 || [self noteAt:q] >= 0) return self;
  return nil;
}

// --- toolbar -------------------------------------------------------
- (int)buttonAt:(NSPoint)q {
  NSRect r = toolbarRect();
  if (!NSPointInRect(q, r)) return -1;
  double x = r.origin.x;
  int count = g_editing ? kNumButtons : 1;
  for (int i = 0; i < count; ++i) {
    if (q.x >= x && q.x < x + kButtonW[i]) return i;
    x += kButtonW[i];
  }
  return -1;
}

- (void)drawToolbar {
  NSRect r = toolbarRect();
  [rgb(42, 42, 42, 0.95) setFill];
  [[NSBezierPath bezierPathWithRoundedRect:r xRadius:4 yRadius:4] fill];
  [rgb(31, 31, 31) setStroke];
  [[NSBezierPath bezierPathWithRoundedRect:r xRadius:4 yRadius:4] stroke];
  double x = r.origin.x;
  int count = g_editing ? kNumButtons : 1;
  for (int i = 0; i < count; ++i) {
    bool on = (i == 0) ? g_editing : (i <= 3 ? g_lane == i - 1 : g_mode == i - 4);
    NSColor* col = on ? rgb(103, 183, 248) : rgb(192, 192, 192);
    NSDictionary* attrs = @{ NSFontAttributeName: [NSFont systemFontOfSize:12], NSForegroundColorAttributeName: col };
    NSString* label = [NSString stringWithUTF8String:kButtons[i]];
    if (i == 0) label = g_editing ? @"☑ MPE" : @"☐ MPE";
    NSSize sz = [label sizeWithAttributes:attrs];
    [label drawAtPoint:NSMakePoint(x + (kButtonW[i] - sz.width) / 2, r.origin.y + (r.size.height - sz.height) / 2)
        withAttributes:attrs];
    if (i == 1 || i == 4) {                 // group dividers
      [rgb(90, 90, 90) setFill];
      NSRectFill(NSMakeRect(x, r.origin.y + 3, 1, r.size.height - 6));
    }
    x += kButtonW[i];
  }
}

// --- drawing -------------------------------------------------------
- (void)strokeCurve:(const Note&)n selected:(bool)selected alpha:(double)alpha {
  const std::vector<CurvePoint>& pts = cur(n);
  double x0 = xOf(n.s), x1 = xOf(n.e);
  NSBezierPath* path = [NSBezierPath bezierPath];
  int steps = std::max(2, (int)((x1 - x0) / 2));
  for (int k = 0; k <= steps; ++k) {
    double ppq = n.s + (n.e - n.s) * k / steps;
    NSPoint pt = NSMakePoint(xOf(ppq), yOf(n, eval(pts, ppq, laneNeutral(g_lane))));
    if (k == 0) [path moveToPoint:pt]; else [path lineToPoint:pt];
  }
  if (g_editing) {
    [path setLineWidth:selected ? 4.5 : 3.5];
    [rgb(20, 8, 14, alpha) setStroke];
    [path stroke];
  }
  [path setLineWidth:g_editing ? (selected ? 2.5 : 2.0) : 1.5];
  [(!pts.empty() ? rgb(255, 61, 165, alpha) : rgb(255, 255, 255, 0.35)) setStroke];
  [path stroke];
}

- (void)drawHandles:(const Note&)n index:(int)ni {
  const std::vector<CurvePoint>& pts = cur(n);
  if (pts.size() > 24) return;
  for (size_t k = 0; k < pts.size(); ++k) {
    double px = xOf(pts[k].ppq), py = yOf(n, pts[k].v);
    double r = ((int)k == hoverPoint && ni == hoverNote) ? 6 : 4.5;
    NSBezierPath* c = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(px - r, py - r, 2 * r, 2 * r)];
    [[NSColor whiteColor] setFill];
    [c fill];
    [rgb(20, 8, 14) setStroke];
    [c setLineWidth:1.5];
    [c stroke];
  }
}

- (void)drawRect:(NSRect)dirty {
  g_boundsH = self.bounds.size.height;
  if (g_view.ok && g_model.take) {
    NSRect b = self.bounds;
    double bottom = notesBottom();
    [NSGraphicsContext saveGraphicsState];
    NSRectClip(NSMakeRect(0, g_view.rulerH, b.size.width, std::max(0.0, bottom - g_view.rulerH)));
    if (g_lane == kPitch || !g_editing) {
      int saved = g_lane; g_lane = kPitch;   // preview always shows pitch
      for (size_t ni = 0; ni < g_model.notes.size(); ++ni) {
        const Note& n = g_model.notes[ni];
        if (xOf(n.e) < 0 || xOf(n.s) > b.size.width) continue;
        bool selected = ((int)ni == selNote) && g_editing;
        if (cur(n).empty() && !g_editing) continue;
        [self strokeCurve:n selected:selected alpha:g_editing ? (selected ? 1.0 : 0.75) : 0.45];
        if (selected) [self drawHandles:n index:(int)ni];
      }
      g_lane = saved;
    } else {
      // Slide / Pressure panel at the bottom of the notes area
      NSRect pr = panelRect(b.size.width);
      [rgb(24, 24, 26, 0.92) setFill];
      NSRectFill(pr);
      [rgb(70, 70, 75) setFill];
      NSRectFill(NSMakeRect(0, pr.origin.y, b.size.width, 1));
      NSDictionary* attrs = @{ NSFontAttributeName: [NSFont boldSystemFontOfSize:11],
                               NSForegroundColorAttributeName: rgb(192, 192, 192) };
      [[NSString stringWithUTF8String:kLaneNames[g_lane]] drawAtPoint:NSMakePoint(8, pr.origin.y + 3) withAttributes:attrs];
      for (size_t ni = 0; ni < g_model.notes.size(); ++ni) {
        const Note& n = g_model.notes[ni];
        if (xOf(n.e) < 0 || xOf(n.s) > b.size.width) continue;
        bool selected = ((int)ni == selNote);
        if (selected) {                      // span of the selected note
          [rgb(103, 183, 248, 0.10) setFill];
          NSRectFill(NSMakeRect(xOf(n.s), pr.origin.y + 1, xOf(n.e) - xOf(n.s), pr.size.height - 1));
        }
        if (cur(n).empty() && !selected) continue;
        [self strokeCurve:n selected:selected alpha:selected ? 1.0 : 0.5];
        if (selected) [self drawHandles:n index:(int)ni];
      }
    }
    [NSGraphicsContext restoreGraphicsState];
  }
  [self drawToolbar];
}

// --- editing -------------------------------------------------------
- (void)finishEdit:(const char*)what {
  if (changed && g_model.take) {
    std::string name = std::string("Mep-MPE: ") + what + " (" + kLaneNames[g_lane] + ")";
    Undo_OnStateChange_Item(nullptr, name.c_str(), GetMediaItemTake_Item(g_model.take));
    double s = selNote >= 0 ? g_model.notes[selNote].s : 0;
    int pitch = selNote >= 0 ? g_model.notes[selNote].pitch : -1;
    loadModel(g_model.take);
    selNote = -1;
    for (size_t i = 0; i < g_model.notes.size(); ++i)
      if (std::fabs(g_model.notes[i].s - s) < 0.5 && g_model.notes[i].pitch == pitch) selNote = (int)i;
  }
  changed = false;
  [self setNeedsDisplay:YES];
}

- (void)deletePoint:(int)pk {
  Note& n = g_model.notes[selNote];
  std::vector<CurvePoint>& pts = cur(n);
  if (pk <= 0 || pk >= (int)pts.size()) return;          // the start point stays
  pts.erase(pts.begin() + pk);
  if (pts.size() == 1 && std::fabs(pts[0].v - laneNeutral(g_lane)) < 0.01) pts.clear();
  writeLane(g_model.take, n, g_lane);
  changed = true;
  [self finishEdit:"Delete point"];
}

- (void)mouseMoved:(NSEvent*)e {
  NSPoint q = [self convertPoint:[e locationInWindow] fromView:nil];
  int hp = [self pointAt:q note:selNote];
  if (hp != hoverPoint || selNote != hoverNote) { hoverPoint = hp; hoverNote = selNote; [self setNeedsDisplay:YES]; }
}

- (void)mouseDown:(NSEvent*)e {
  NSPoint q = [self convertPoint:[e locationInWindow] fromView:nil];
  g_boundsH = self.bounds.size.height;
  int b = [self buttonAt:q];
  if (b >= 0) {
    if (b == 0) { g_editing = !g_editing; if (!g_editing) selNote = -1; }
    else if (b <= 3) g_lane = b - 1;
    else g_mode = b - 4;
    if (g_cmdMain) RefreshToolbar2(0, g_cmdMain);
    [self setNeedsDisplay:YES];
    return;
  }
  if (!g_editing || !g_model.take) return;
  MediaItem_Take* take = g_model.take;
  NSEventModifierFlags mods = [e modifierFlags];
  bool freeMove = (mods & NSEventModifierFlagShift) != 0;
  bool alt = (mods & NSEventModifierFlagOption) != 0;
  changed = false; dragging = false; dragPoint = -1; dragKind = kDragNone; downAt = q;
  double t = now();

  // 1. a point of the selected note
  int pk = [self pointAt:q note:selNote];
  if (pk >= 0) {
    bool dbl = (t - lastClickT < 0.35 && lastClickPoint == pk);
    lastClickT = t; lastClickPoint = pk;
    if (alt || dbl) { [self deletePoint:pk]; return; }
    dragPoint = pk; dragKind = kDragPoint; dragging = true;
    return;
  }
  // 2. a segment of the selected curve: drag to bend it (double-click adds a point there)
  int seg = (g_mode != kModeFlat) ? [self segmentAt:q note:selNote] : -1;
  if (seg >= 0) {
    Note& n = g_model.notes[selNote];
    std::vector<CurvePoint>& pts = cur(n);
    if (t - lastClickT < 0.35 && lastClickPoint == -100 - seg) {
      CurvePoint p; p.ppq = clampd(snapPPQ(take, ppqOf(q.x), freeMove), pts[seg].ppq + 1, pts[seg + 1].ppq - 1);
      p.v = eval(pts, p.ppq, laneNeutral(g_lane)); p.shape = kSmooth;
      pts.insert(pts.begin() + seg + 1, p);
      writeLane(take, n, g_lane);
      changed = true;
      dragPoint = seg + 1; dragKind = kDragPoint; dragging = true;
      lastClickT = 0;
      return;
    }
    lastClickT = t; lastClickPoint = -100 - seg;
    if (pts[seg].shape != kBezier) { pts[seg].tension = 0; }
    pts[seg].shape = kBezier;
    bendStart = pts[seg].tension;
    dragPoint = seg; dragKind = kDragBend; dragging = true;
    return;
  }
  // 3. a note (or, in the Slide/Pressure panel, the note sounding there)
  int ni;
  bool panel = [self inPanel:q];
  if (panel) ni = [self noteAtX:q.x];
  else ni = [self noteAt:q];
  if (ni < 0) { selNote = -1; [self setNeedsDisplay:YES]; return; }
  selNote = ni;
  if (g_lane != kPitch && !panel) { [self setNeedsDisplay:YES]; return; }   // select only
  Note& n = g_model.notes[ni];
  std::vector<CurvePoint>& pts = cur(n);
  if (g_mode == kModeFlat) {
    pts.clear();
    writeLane(take, n, g_lane);
    changed = true;
    [self finishEdit:"Flatten"];
    return;
  }
  double ppq = clampd(snapPPQ(take, ppqOf(q.x), freeMove), n.s, n.e - 2);
  double neutral = laneNeutral(g_lane);
  if (pts.empty() || pts.front().ppq > n.s + 0.5) {       // curves always start at the note start
    CurvePoint st; st.ppq = n.s; st.v = pts.empty() ? neutral : eval(pts, n.s, neutral); st.shape = kSmooth;
    pts.insert(pts.begin(), st);
  }
  if (g_mode == kModeSmooth) {
    // glide: a point where you press (current value) and one that follows the mouse
    std::vector<CurvePoint> keep;
    for (const CurvePoint& p : pts) if (p.ppq < ppq - 0.5) keep.push_back(p);
    CurvePoint a; a.ppq = std::max(n.s, ppq); a.v = eval(pts, ppq, neutral); a.shape = kSmooth;
    if (keep.empty() || a.ppq > keep.back().ppq + 0.5) keep.push_back(a);
    CurvePoint c; c.ppq = std::min(n.e - 2, a.ppq + std::max(1.0, gridPPQAt(take, a.ppq))); c.v = a.v; c.shape = kSmooth;
    keep.push_back(c);
    pts = keep;
    dragPoint = (int)pts.size() - 1;
  } else {
    CurvePoint p; p.ppq = std::max(n.s + 1, ppq); p.v = snapValue(valueAt(n, q.y), freeMove); p.shape = kSmooth;
    pts.push_back(p);
    std::sort(pts.begin(), pts.end(), [](const CurvePoint& x, const CurvePoint& y) { return x.ppq < y.ppq; });
    for (size_t k = 0; k < pts.size(); ++k) if (pts[k].ppq == p.ppq && pts[k].v == p.v) dragPoint = (int)k;
  }
  writeLane(take, n, g_lane);
  changed = true; dragging = true; dragKind = kDragPoint;
  lastClickT = t; lastClickPoint = dragPoint;
  [self setNeedsDisplay:YES];
}

- (void)mouseDragged:(NSEvent*)e {
  if (!dragging || selNote < 0 || dragPoint < 0 || !g_model.take) return;
  NSPoint q = [self convertPoint:[e locationInWindow] fromView:nil];
  bool freeMove = ([e modifierFlags] & NSEventModifierFlagShift) != 0;
  Note& n = g_model.notes[selNote];
  std::vector<CurvePoint>& pts = cur(n);
  if (dragPoint >= (int)pts.size()) return;

  if (dragKind == kDragBend) {
    // up = bend one way, down = the other
    double tension = clampd(bendStart - (q.y - downAt.y) / 80.0, -1, 1);
    if (pts[dragPoint + 1].v < pts[dragPoint].v) tension = clampd(bendStart + (q.y - downAt.y) / 80.0, -1, 1);
    if (std::fabs(tension - pts[dragPoint].tension) < 0.005) return;
    pts[dragPoint].tension = tension;
    writeLane(g_model.take, n, g_lane);
    changed = true;
    [self setNeedsDisplay:YES];
    return;
  }

  CurvePoint& p = pts[dragPoint];
  double lo = (dragPoint > 0) ? pts[dragPoint - 1].ppq + 1 : n.s;
  double hi = (dragPoint + 1 < (int)pts.size()) ? pts[dragPoint + 1].ppq - 1 : n.e - 2;
  double ppq;
  if (g_mode == kModeSmooth && dragPoint == (int)pts.size() - 1 && dragPoint > 0) {
    // glide target follows the mouse freely, at least one grid step long
    double a = pts[dragPoint - 1].ppq;
    double minLen = std::min(std::max(gridPPQAt(g_model.take, a), 1.0), std::max(1.0, n.e - 2 - a));
    ppq = clampd(ppqOf(q.x), a + minLen, hi);
  } else {
    ppq = clampd(snapPPQ(g_model.take, ppqOf(q.x), freeMove), lo, hi);
  }
  if (dragPoint == 0) ppq = n.s;                         // the first point stays at the note start
  double v = snapValue(valueAt(n, q.y), freeMove);
  if (std::fabs(ppq - p.ppq) < 0.01 && std::fabs(v - p.v) < 0.001) return;
  p.ppq = ppq; p.v = v;
  writeLane(g_model.take, n, g_lane);
  changed = true;
  [self setNeedsDisplay:YES];
}

- (void)mouseUp:(NSEvent*)e {
  if (dragging) [self finishEdit:(dragKind == kDragBend ? "Bend curve" : (g_mode == kModeSmooth ? "Glide" : "Point"))];
  dragging = false; dragPoint = -1; dragKind = kDragNone;
}

// right-click on a point deletes it; anywhere else REAPER's menu as usual
- (void)rightMouseDown:(NSEvent*)e {
  NSPoint q = [self convertPoint:[e locationInWindow] fromView:nil];
  g_boundsH = self.bounds.size.height;
  int pk = g_editing ? [self pointAt:q note:selNote] : -1;
  if (pk >= 0) { [self deletePoint:pk]; return; }
  [[self superview] rightMouseDown:e];
}

- (void)updateTrackingAreas {
  for (NSTrackingArea* a in [self trackingAreas]) [self removeTrackingArea:a];
  NSTrackingArea* ta = [[NSTrackingArea alloc] initWithRect:self.bounds
      options:(NSTrackingMouseMoved | NSTrackingActiveAlways | NSTrackingInVisibleRect)
      owner:self userInfo:nil];
  [self addTrackingArea:ta];
  [ta release];
  [super updateTrackingAreas];
}
@end

// ------------------------------------------------------------------
// Attaching to the MIDI editor, and the timer
// ------------------------------------------------------------------
static NSView* findPianoRoll(HWND editor) {
  if (JS_FindChildByID) return (NSView*)JS_FindChildByID(editor, 1001);
  return nil;
}

static void detach() {
  if (g_overlay) { [g_overlay removeFromSuperview]; [g_overlay release]; g_overlay = nil; }
  g_host = nil;
}

static void attach(NSView* host) {
  if (g_host == host && g_overlay) return;
  detach();
  g_host = host;
  g_overlay = [[MepOverlay alloc] initWithFrame:[host bounds]];
  g_overlay->selNote = -1; g_overlay->dragPoint = -1; g_overlay->hoverPoint = -1; g_overlay->hoverNote = -1;
  g_overlay->dragKind = kDragNone; g_overlay->lastClickPoint = -1;
  [g_overlay setAutoresizingMask:(NSViewWidthSizable | NSViewHeightSizable)];
  [host addSubview:g_overlay positioned:NSWindowAbove relativeTo:nil];
}

static void tick() {
  HWND editor = MIDIEditor_GetActive();
  MediaItem_Take* take = editor ? MIDIEditor_GetTake(editor) : nullptr;
  NSView* host = editor ? findPianoRoll(editor) : nil;
  if (!host || !take) { detach(); g_model.take = nullptr; return; }
  attach(host);
  if (!NSEqualRects([g_overlay frame], [host bounds])) [g_overlay setFrame:[host bounds]];
  if ([[host subviews] lastObject] != g_overlay) {
    [g_overlay retain];
    [g_overlay removeFromSuperview];
    [host addSubview:g_overlay positioned:NSWindowAbove relativeTo:nil];
    [g_overlay release];
  }

  bool dirty = false;
  if (take != g_model.take) { loadModel(take); g_overlay->selNote = -1; dirty = true; }
  else if (!(g_overlay->dragging)) {
    std::string h = takeHash(take);
    if (h != g_model.hash) {
      loadModel(take); dirty = true;
      // tidy up after normal editing, once the mouse is released
      if ([NSEvent pressedMouseButtons] == 0) { if (reconcile(take)) loadModel(take); }
      else g_model.hash.clear();   // check again later
    }
  }
  double t = now();
  NSPoint m = [g_overlay convertPoint:[[g_overlay window] mouseLocationOutsideOfEventStream] fromView:nil];
  bool mouseIn = NSPointInRect(m, [g_overlay bounds]);
  if (t - g_viewReadT > (mouseIn ? 0.03 : 0.25) || take != g_viewTake) {
    g_viewTake = take;
    g_viewReadT = t;
    View v = readView(take);
    char sig[256];
    snprintf(sig, sizeof(sig), "%g %g %g %g %g %g %d", v.start, v.hzoom, v.vscroll, v.rowh, v.rulerH, v.lanesH, v.ok);
    if (g_viewSig != sig) { g_viewSig = sig; g_view = v; dirty = true; }
  }
  if (dirty) [g_overlay setNeedsDisplay:YES];
}

// ------------------------------------------------------------------
// Actions, keys, entry point
// ------------------------------------------------------------------
static void setEditing(bool on) {
  g_editing = on;
  if (g_overlay) {
    if (!on) g_overlay->selNote = -1;
    [g_overlay setNeedsDisplay:YES];
  }
  if (g_cmdMain) RefreshToolbar2(0, g_cmdMain);
  if (g_cmdMidi) RefreshToolbar2(32060, g_cmdMidi);
}

static bool onAction(KbdSectionInfo* sec, int cmd, int val, int valhw, int relmode, HWND hwnd) {
  if ((g_cmdMain && cmd == g_cmdMain) || (g_cmdMidi && cmd == g_cmdMidi)) { setEditing(!g_editing); return true; }
  return false;
}

static int toggleState(int cmd) {
  if ((g_cmdMain && cmd == g_cmdMain) || (g_cmdMidi && cmd == g_cmdMidi)) return g_editing ? 1 : 0;
  return -1;
}

// P / S / 0 / Esc while editing and the mouse is over the piano roll.
// Keys with Cmd/Ctrl/Option (Cmd+Z etc.) keep going to REAPER.
static int translateAccel(MSG* msg, accelerator_register_t* ctx) {
  if (!g_editing || !g_overlay || !msg) return 0;
  if (msg->message != WM_KEYDOWN) return 0;
  NSUInteger mods = [NSEvent modifierFlags];
  if (mods & (NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagOption)) return 0;
  NSPoint m = [g_overlay convertPoint:[[g_overlay window] mouseLocationOutsideOfEventStream] fromView:nil];
  if (!NSPointInRect(m, [g_overlay bounds])) return 0;
  switch (msg->wParam) {
    case 'P': g_mode = kModePoints; break;
    case 'S': g_mode = kModeSmooth; break;
    case '0': g_mode = kModeFlat; break;
    case VK_ESCAPE: setEditing(false); return 1;
    default: return 0;
  }
  [g_overlay setNeedsDisplay:YES];
  return 1;
}

static accelerator_register_t g_accel = { translateAccel, true, nullptr };
static custom_action_register_t g_actMain = { 0, "MEP_MPE_TOGGLE", "Mep-MPE: Toggle note expression editing", nullptr };
static custom_action_register_t g_actMidi = { 32060, "MEP_MPE_TOGGLE_MIDI", "Mep-MPE: Toggle note expression editing", nullptr };

extern "C" REAPER_PLUGIN_DLL_EXPORT int REAPER_PLUGIN_ENTRYPOINT(REAPER_PLUGIN_HINSTANCE hInstance, reaper_plugin_info_t* rec) {
  if (!rec) {
    if (g_rec) {
      g_rec->Register("-timer", (void*)tick);
      g_rec->Register("-hookcommand2", (void*)onAction);
      g_rec->Register("-toggleaction", (void*)toggleState);
      g_rec->Register("-accelerator", &g_accel);
    }
    detach();
    g_rec = nullptr;
    return 0;
  }
  if (rec->caller_version != REAPER_PLUGIN_VERSION || !rec->GetFunc) return 0;
  if (REAPERAPI_LoadAPI(rec->GetFunc) > 0) return 0;
  g_rec = rec;
  JS_FindChildByID = (void* (*)(void*, int))rec->GetFunc("JS_Window_FindChildByID");
  if (!JS_FindChildByID) ShowConsoleMsg("Mep-MPE needs the js_ReaScriptAPI extension (install it with ReaPack).\n");
  g_cmdMain = rec->Register("custom_action", &g_actMain);
  g_cmdMidi = rec->Register("custom_action", &g_actMidi);
  rec->Register("hookcommand2", (void*)onAction);
  rec->Register("toggleaction", (void*)toggleState);
  rec->Register("accelerator", &g_accel);
  rec->Register("timer", (void*)tick);
  return 1;
}
