// Mep-MPE — Ableton-style per-note pitch editing inside REAPER's own MIDI editor.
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

static const char* EXT = "MepMIDI";            // shared with the Mep-MIDI scripts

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
  double lanesH = 0;              // CC lanes at the bottom
};

struct Model {
  MediaItem_Take* take = nullptr;
  std::string hash;
  std::vector<Note> notes;
};

static Model g_model;
static std::set<std::string> g_owned;   // notes edited with Mep-MPE this session ("start:pitch")
static std::string noteKey(double s, int pitch) { char b[64]; snprintf(b, sizeof(b), "%.0f:%d", s, pitch); return b; }
static MediaItem_Take* g_ownedTake = nullptr;

// which notes carry a Mep-MPE curve is kept in the take, so it survives restarts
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
static View g_view;
static double g_viewReadT = 0;
static std::string g_viewSig;
static MediaItem_Take* g_viewTake = nullptr;

static double now() { return [NSDate timeIntervalSinceReferenceDate]; }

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
  // find the chunk part of the active take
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
    // 19th field is the timebase (0 = beats)
    const char* c = tc.c_str() + p + 8;
    int field = 1;
    while (*c && *c != '\n' && field < 19) { if (*c == ' ') ++field; ++c; }
    if (field == 19) v.timebase = atoi(c);
  }
  // CC lane heights: "VELLANE type height inlineHeight ..."
  size_t lp = 0;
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
  // pitch bend events per channel
  for (int i = 0; i < cccnt; ++i) {
    bool sel, mut; double ppq; int chanmsg, chan, m2, m3;
    if (!MIDI_GetCC(take, i, &sel, &mut, &ppq, &chanmsg, &chan, &m2, &m3)) continue;
    if (chanmsg != 0xE0 || chan < 1) continue;
    int shape = 0; double bz = 0;
    MIDI_GetCCShape(take, i, &shape, &bz);
    // the event belongs to the note on this channel that started last before it
    Note* owner = nullptr;
    for (Note& n : g_model.notes) {
      if (n.ch == chan && ppq >= n.s - 0.5 && ppq < n.e - 0.5) {
        if (!owner || n.s > owner->s + 0.5 ||
            (std::fabs(n.s - owner->s) < 0.5 && g_owned.count(noteKey(n.s, n.pitch)))) owner = &n;
      }
    }
    if (owner) {
      CurvePoint pt; pt.ppq = ppq; pt.v = pb_semis(m3 * 128 + m2, range); pt.shape = shape;
      owner->pts.push_back(pt);
    }
  }
  for (Note& n : g_model.notes)
    std::sort(n.pts.begin(), n.pts.end(), [](const CurvePoint& a, const CurvePoint& b) { return a.ppq < b.ppq; });
}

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

// make sure the note sits alone on a member channel (2-16); returns its channel or -1
static int ensureChannel(MediaItem_Take* take, Note& n) {
  if (n.ch >= 1 && !overlapsSameChannel(n, n.ch)) return n.ch;
  for (int c = 1; c < 16; ++c) {
    if (!overlapsSameChannel(n, c)) {
      MIDI_SetNote(take, n.idx, nullptr, nullptr, nullptr, nullptr, &c, nullptr, nullptr, nullptr);
      n.ch = c;
      return c;
    }
  }
  return -1;
}

// Replace the pitch bend of one note with its points.
static void writePitch(MediaItem_Take* take, Note& n) {
  if (ensureChannel(take, n) < 0) return;
  g_owned.insert(noteKey(n.s, n.pitch));
  saveOwned(take);
  double range = bendRange();
  int notecnt = 0, cccnt = 0, txt = 0;
  MIDI_CountEvts(take, &notecnt, &cccnt, &txt);
  for (int i = cccnt - 1; i >= 0; --i) {
    bool sel, mut; double ppq; int chanmsg, chan, m2, m3;
    if (!MIDI_GetCC(take, i, &sel, &mut, &ppq, &chanmsg, &chan, &m2, &m3)) continue;
    if (chanmsg == 0xE0 && chan == n.ch && ppq >= n.s - 0.5 && ppq < n.e - 0.5) MIDI_DeleteCC(take, i);
  }
  for (const CurvePoint& p : n.pts) {
    int raw = pb_raw(p.v, range);
    MIDI_InsertCC(take, false, n.muted, std::floor(p.ppq + 0.5), 0xE0, n.ch, raw & 127, raw >> 7);
  }
  MIDI_Sort(take);
  // shapes: REAPER plays the curve between the points
  if (!n.pts.empty()) {
    MIDI_CountEvts(take, &notecnt, &cccnt, &txt);
    for (int i = 0; i < cccnt; ++i) {
      bool sel, mut; double ppq; int chanmsg, chan, m2, m3;
      if (!MIDI_GetCC(take, i, &sel, &mut, &ppq, &chanmsg, &chan, &m2, &m3)) continue;
      if (chanmsg != 0xE0 || chan != n.ch || ppq < n.s - 0.5 || ppq >= n.e - 0.5) continue;
      int shape = kSquare;
      for (size_t k = 0; k < n.pts.size(); ++k)
        if (std::fabs(std::floor(n.pts[k].ppq + 0.5) - ppq) < 0.5)
          shape = (k + 1 < n.pts.size()) ? n.pts[k].shape : kSquare;
      bool ns = true;
      MIDI_SetCCShape(take, i, shape, 0, &ns);
    }
    MIDI_Sort(take);
  }
  // every other note on this channel starts neutral, so it does not inherit the bend
  for (Note& o : g_model.notes) {
    if (o.idx == n.idx || o.ch != n.ch) continue;
    bool hasStart = false;
    for (const CurvePoint& p : o.pts) if (std::fabs(p.ppq - o.s) < 0.5) hasStart = true;
    if (!hasStart) {
      int raw = pb_raw(0, range);
      MIDI_InsertCC(take, false, o.muted, o.s, 0xE0, o.ch, raw & 127, raw >> 7);
      CurvePoint z; z.ppq = o.s; z.v = 0; z.shape = kSquare;
      o.pts.insert(o.pts.begin(), z);
    }
  }
  MIDI_Sort(take);
}

// ------------------------------------------------------------------
// Keeping notes clean after normal editing (new notes, moved notes)
//  * a plain note that overlaps a bent note on the same channel moves to a free channel
//  * a note that would start with a bend left over from an earlier note gets a
//    neutral pitch bend at its start
// Runs after the MIDI changed, when no mouse button is down. No undo point of its own.
// ------------------------------------------------------------------
static bool reconcile(MediaItem_Take* take) {
  bool changed = false;
  double range = bendRange();
  std::vector<Note>& notes = g_model.notes;
  // 1. two notes overlapping on one member channel: one of them moves to a free channel.
  //    Keep the note that owns the curve (edited with Mep-MPE, or has its own start bend).
  int notecnt0 = 0, cccnt0 = 0, txt0 = 0;
  MIDI_CountEvts(take, &notecnt0, &cccnt0, &txt0);
  std::set<std::string> hasStartBend;
  for (int i = 0; i < cccnt0; ++i) {
    bool sel, mut; double ppq; int chanmsg, chan, m2, m3;
    if (!MIDI_GetCC(take, i, &sel, &mut, &ppq, &chanmsg, &chan, &m2, &m3)) continue;
    if (chanmsg != 0xE0 || chan < 1) continue;
    char k[64]; snprintf(k, sizeof(k), "%d:%.0f", chan, ppq);
    hasStartBend.insert(k);
  }
  auto owns = [&](const Note& n) {
    if (g_owned.count(noteKey(n.s, n.pitch))) return 2;
    char k[64]; snprintf(k, sizeof(k), "%d:%.0f", n.ch, n.s);
    return hasStartBend.count(k) ? 1 : 0;
  };
  for (size_t i = 0; i < notes.size(); ++i) {
    for (size_t j = i + 1; j < notes.size(); ++j) {
      Note& a = notes[i]; Note& b = notes[j];
      if (a.ch < 1 || a.ch != b.ch || !(a.s < b.e && a.e > b.s)) continue;
      if (a.pts.empty() && b.pts.empty() && owns(a) == 0 && owns(b) == 0) continue;   // plain notes: leave alone
      Note& mover = (owns(a) >= owns(b)) ? b : a;
      for (int c = 1; c < 16; ++c) {
        if (!overlapsSameChannel(mover, c)) {
          MIDI_SetNote(take, mover.idx, nullptr, nullptr, nullptr, nullptr, &c, nullptr, nullptr, nullptr);
          mover.ch = c; mover.pts.clear(); changed = true; break;
        }
      }
    }
  }
  // 2. leftover bend at the start of a note
  int notecnt = 0, cccnt = 0, txt = 0;
  MIDI_CountEvts(take, &notecnt, &cccnt, &txt);
  struct Ev { double ppq; int raw; };
  std::vector<std::vector<Ev>> perCh(16);
  for (int i = 0; i < cccnt; ++i) {
    bool sel, mut; double ppq; int chanmsg, chan, m2, m3;
    if (!MIDI_GetCC(take, i, &sel, &mut, &ppq, &chanmsg, &chan, &m2, &m3)) continue;
    if (chanmsg == 0xE0 && chan >= 1 && chan < 16) perCh[chan].push_back({ppq, m3 * 128 + m2});
  }
  for (auto& v : perCh) std::sort(v.begin(), v.end(), [](const Ev& a, const Ev& b) { return a.ppq < b.ppq; });
  int neutral = pb_raw(0, range);
  for (const Note& n : notes) {
    if (n.ch < 1 || n.ch >= 16) continue;
    const std::vector<Ev>& ev = perCh[n.ch];
    bool atStart = false; int before = neutral;
    for (const Ev& e : ev) {
      if (std::fabs(e.ppq - n.s) < 0.5) atStart = true;
      if (e.ppq < n.s - 0.5) before = e.raw;
    }
    if (!atStart && before != neutral) {
      MIDI_InsertCC(take, false, n.muted, n.s, 0xE0, n.ch, neutral & 127, neutral >> 7);
      changed = true;
    }
  }
  if (changed) MIDI_Sort(take);
  return changed;
}

// ------------------------------------------------------------------
// Screen mapping (overlay coordinates = piano roll client coordinates)
// ------------------------------------------------------------------
static double xOf(double ppq) { return (ppq - g_view.start) * g_view.hzoom; }
static double ppqOf(double x) { return x / g_view.hzoom + g_view.start; }
static double rowTop(int pitch) { return g_view.rulerH + (127 - g_view.vscroll - pitch) * g_view.rowh; }
static double yOf(const Note& n, double semis) { return rowTop(n.pitch) + g_view.rowh / 2 - semis * g_view.rowh; }
static double semisAt(const Note& n, double y) { return ((rowTop(n.pitch) + g_view.rowh / 2) - y) / g_view.rowh; }

static double snapPPQ(MediaItem_Take* take, double ppq, bool free) {
  if (free || GetToggleCommandStateEx(32060, 1014) != 1) return ppq;
  double swing = 0, noteLen = 0;
  double g = MIDI_GetGrid(take, &swing, &noteLen);
  if (g <= 0) return ppq;
  double qn = MIDI_GetProjQNFromPPQPos(take, ppq);
  return MIDI_GetPPQPosFromProjQN(take, std::floor(qn / g + 0.5) * g);
}

// ------------------------------------------------------------------
// Overlay view
// ------------------------------------------------------------------
@interface MepOverlay : NSView {
@public
  int selNote;          // index in g_model.notes, -1 = none
  int dragPoint;        // point index while dragging, -1 = none
  int hoverPoint, hoverNote;
  bool dragging, changed;
  NSPoint downAt;
  double lastClickT; int lastClickPoint;
}
@end

static MepOverlay* g_overlay = nil;
static NSView* g_host = nil;

static NSRect toolbarRect() { return NSMakeRect(6, 4, 330, 22); }
static const char* kButtons[] = { "MPE", "Points [P]", "Smooth [S]", "Flat [0]" };
static const double kButtonW[] = { 50, 90, 95, 80 };

static NSColor* rgb(int r, int g, int b, double a = 1) {
  return [NSColor colorWithCalibratedRed:r / 255.0 green:g / 255.0 blue:b / 255.0 alpha:a];
}

@implementation MepOverlay

- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent*)e { return YES; }

- (NSView*)hitTest:(NSPoint)p {
  NSPoint q = [self convertPoint:p fromView:[self superview]];
  if (NSPointInRect(q, toolbarRect())) return self;
  if (g_editing && g_view.ok && q.y >= g_view.rulerH && q.y < self.bounds.size.height - g_view.lanesH) {
    // only notes, points and the selected curve are ours; empty space stays REAPER's,
    // so you can still draw new notes or make a selection with MPE on
    if ([self pointAt:q note:selNote] >= 0 || [self nearCurve:q note:selNote] || [self noteAt:q] >= 0) return self;
  }
  return nil;  // everything else goes to REAPER
}

- (void)resetCursorRects {
  // REAPER keeps its own cursors; ours shows only while dragging a curve
}

// --- toolbar ---
- (int)buttonAt:(NSPoint)q {
  NSRect r = toolbarRect();
  if (!NSPointInRect(q, r)) return -1;
  double x = r.origin.x;
  int count = g_editing ? 4 : 1;
  for (int i = 0; i < count; ++i) {
    if (q.x >= x && q.x < x + kButtonW[i]) return i;
    x += kButtonW[i];
  }
  return -1;
}

- (void)drawToolbar {
  NSRect r = toolbarRect();
  int count = g_editing ? 4 : 1;
  double w = 0; for (int i = 0; i < count; ++i) w += kButtonW[i];
  NSRect bg = NSMakeRect(r.origin.x, r.origin.y, w, r.size.height);
  [rgb(42, 42, 42, 0.95) setFill];
  [[NSBezierPath bezierPathWithRoundedRect:bg xRadius:4 yRadius:4] fill];
  [rgb(31, 31, 31) setStroke];
  [[NSBezierPath bezierPathWithRoundedRect:bg xRadius:4 yRadius:4] stroke];
  double x = r.origin.x;
  NSDictionary* attrs;
  for (int i = 0; i < count; ++i) {
    bool on = (i == 0) ? g_editing : (g_mode == i - 1);
    NSColor* col = on ? rgb(103, 183, 248) : rgb(192, 192, 192);
    attrs = @{ NSFontAttributeName: [NSFont systemFontOfSize:12], NSForegroundColorAttributeName: col };
    NSString* label = [NSString stringWithUTF8String:kButtons[i]];
    if (i == 0) label = g_editing ? @"☑ MPE" : @"☐ MPE";
    NSSize sz = [label sizeWithAttributes:attrs];
    [label drawAtPoint:NSMakePoint(x + (kButtonW[i] - sz.width) / 2, r.origin.y + (r.size.height - sz.height) / 2)
        withAttributes:attrs];
    if (i > 0) {
      [rgb(63, 63, 63) setFill];
      NSRectFill(NSMakeRect(x, r.origin.y + 4, 1, r.size.height - 8));
    }
    x += kButtonW[i];
  }
}

// --- drawing ---
- (void)drawRect:(NSRect)dirty {
  [self drawToolbar];
  if (!g_view.ok || !g_model.take) return;
  NSRect b = self.bounds;
  double bottom = b.size.height - g_view.lanesH;
  [NSGraphicsContext saveGraphicsState];
  NSRectClip(NSMakeRect(0, g_view.rulerH, b.size.width, std::max(0.0, bottom - g_view.rulerH)));

  for (size_t ni = 0; ni < g_model.notes.size(); ++ni) {
    const Note& n = g_model.notes[ni];
    double x0 = xOf(n.s), x1 = xOf(n.e);
    if (x1 < 0 || x0 > b.size.width) continue;
    bool selected = ((int)ni == selNote) && g_editing;
    bool has = !n.pts.empty();
    if (!has && !g_editing) continue;            // preview: only notes that bend
    NSBezierPath* path = [NSBezierPath bezierPath];
    int steps = std::max(2, (int)((x1 - x0) / 2));
    for (int k = 0; k <= steps; ++k) {
      double ppq = n.s + (n.e - n.s) * k / steps;
      double y = yOf(n, eval(n.pts, ppq, 0));
      NSPoint pt = NSMakePoint(xOf(ppq), y);
      if (k == 0) [path moveToPoint:pt]; else [path lineToPoint:pt];
    }
    double alpha = g_editing ? (selected ? 1.0 : 0.75) : 0.45;
    if (g_editing) {
      [path setLineWidth:selected ? 4.5 : 3.5];
      [rgb(20, 8, 14, alpha) setStroke];
      [path stroke];
    }
    [path setLineWidth:g_editing ? (selected ? 2.5 : 2.0) : 1.5];
    [(has ? rgb(255, 61, 165, alpha) : rgb(255, 255, 255, 0.35)) setStroke];
    [path stroke];
    // handles on the selected note (not for dense curves such as an LFO: too many points)
    if (selected && n.pts.size() <= 24) {
      for (size_t k = 0; k < n.pts.size(); ++k) {
        double px = xOf(n.pts[k].ppq), py = yOf(n, n.pts[k].v);
        double r = ((int)k == hoverPoint && (int)ni == hoverNote) ? 6 : 4.5;
        NSRect cr = NSMakeRect(px - r, py - r, 2 * r, 2 * r);
        [[NSColor whiteColor] setFill];
        NSBezierPath* c = [NSBezierPath bezierPathWithOvalInRect:cr];
        [c fill];
        [rgb(20, 8, 14) setStroke];
        [c setLineWidth:1.5];
        [c stroke];
      }
    }
  }
  [NSGraphicsContext restoreGraphicsState];
}

// --- hit tests ---
- (int)noteAt:(NSPoint)q {
  int best = -1;
  for (size_t i = 0; i < g_model.notes.size(); ++i) {
    const Note& n = g_model.notes[i];
    double top = rowTop(n.pitch);
    if (q.x >= xOf(n.s) && q.x < xOf(n.e) && q.y >= top && q.y < top + g_view.rowh) best = (int)i;
  }
  return best;
}

- (int)pointAt:(NSPoint)q note:(int)ni {
  if (ni < 0) return -1;
  const Note& n = g_model.notes[ni];
  if (n.pts.size() > 24) return -1;
  int best = -1; double bd = 10 * 10;
  for (size_t k = 0; k < n.pts.size(); ++k) {
    double dx = xOf(n.pts[k].ppq) - q.x, dy = yOf(n, n.pts[k].v) - q.y;
    double d = dx * dx + dy * dy;
    if (d < bd) { bd = d; best = (int)k; }
  }
  return best;
}

// curve of the selected note near the mouse (for clicking on a bent line)
- (bool)nearCurve:(NSPoint)q note:(int)ni {
  if (ni < 0) return false;
  const Note& n = g_model.notes[ni];
  if (q.x < xOf(n.s) || q.x > xOf(n.e)) return false;
  double y = yOf(n, eval(n.pts, ppqOf(q.x), 0));
  return std::fabs(y - q.y) < 8;
}

// --- mouse ---
- (void)mouseMoved:(NSEvent*)e {
  NSPoint q = [self convertPoint:[e locationInWindow] fromView:nil];
  int hp = [self pointAt:q note:selNote];
  if (hp != hoverPoint || selNote != hoverNote) { hoverPoint = hp; hoverNote = selNote; [self setNeedsDisplay:YES]; }
}

- (void)mouseDown:(NSEvent*)e {
  NSPoint q = [self convertPoint:[e locationInWindow] fromView:nil];
  int b = [self buttonAt:q];
  if (b >= 0) {
    if (b == 0) { g_editing = !g_editing; if (!g_editing) selNote = -1; }
    else g_mode = b - 1;
    if (g_cmdMain) RefreshToolbar2(0, g_cmdMain);
    [[self window] invalidateCursorRectsForView:self];
    [self setNeedsDisplay:YES];
    return;
  }
  if (!g_editing || !g_model.take) return;
  MediaItem_Take* take = g_model.take;
  bool freeMove = ([e modifierFlags] & NSEventModifierFlagShift) != 0;
  bool alt = ([e modifierFlags] & NSEventModifierFlagOption) != 0;
  changed = false; dragging = false; dragPoint = -1; downAt = q;

  // 1. a point of the selected note
  int pk = [self pointAt:q note:selNote];
  if (pk >= 0) {
    Note& n = g_model.notes[selNote];
    bool dbl = (now() - lastClickT < 0.35 && lastClickPoint == pk);
    lastClickT = now(); lastClickPoint = pk;
    if (alt || dbl) {                      // delete (the first point stays)
      if (pk > 0) { n.pts.erase(n.pts.begin() + pk); writePitch(take, n); changed = true; }
      [self finishEdit:"Delete pitch point"];
      return;
    }
    dragPoint = pk; dragging = true;
    return;
  }
  // 2. a note (or the bent line of the selected note)
  int ni = [self nearCurve:q note:selNote] ? selNote : [self noteAt:q];
  if (ni < 0) { selNote = -1; [self setNeedsDisplay:YES]; return; }
  selNote = ni;
  Note& n = g_model.notes[ni];
  if (g_mode == kModeFlat) {
    n.pts.clear();
    writePitch(take, n);
    changed = true;
    [self finishEdit:"Flatten pitch"];
    return;
  }
  double ppq = clampd(snapPPQ(take, ppqOf(q.x), freeMove), n.s, n.e - 2);
  double v = std::round(semisAt(n, q.y));
  if (n.pts.empty() || n.pts.front().ppq > n.s + 0.5) {   // curves always start at the note start
    CurvePoint st; st.ppq = n.s; st.v = n.pts.empty() ? 0 : eval(n.pts, n.s, 0); st.shape = kSmooth;
    n.pts.insert(n.pts.begin(), st);
  }
  if (g_mode == kModeSmooth) {
    // glide: a point where you press (current value) and one that follows the mouse
    std::vector<CurvePoint> keep;
    for (const CurvePoint& p : n.pts) if (p.ppq < ppq - 0.5) keep.push_back(p);
    CurvePoint a; a.ppq = std::max(n.s, ppq); a.v = eval(n.pts, ppq, 0); a.shape = kSmooth;
    if (keep.empty() || a.ppq > keep.back().ppq + 0.5) keep.push_back(a);
    double gridQN = MIDI_GetGrid(take, nullptr, nullptr);
    double gridPPQ = MIDI_GetPPQPosFromProjQN(take, MIDI_GetProjQNFromPPQPos(take, a.ppq) + gridQN) - a.ppq;
    CurvePoint c; c.ppq = std::min(n.e - 2, a.ppq + std::max(1.0, gridPPQ)); c.v = a.v; c.shape = kSmooth;
    keep.push_back(c);
    n.pts = keep;
    dragPoint = (int)n.pts.size() - 1;
  } else {
    CurvePoint p; p.ppq = std::max(n.s + 1, ppq); p.v = v; p.shape = kSmooth;
    n.pts.push_back(p);
    std::sort(n.pts.begin(), n.pts.end(), [](const CurvePoint& x, const CurvePoint& y) { return x.ppq < y.ppq; });
    for (size_t k = 0; k < n.pts.size(); ++k) if (n.pts[k].ppq == p.ppq && n.pts[k].v == p.v) dragPoint = (int)k;
  }
  writePitch(take, n);
  changed = true; dragging = true;
  lastClickT = now(); lastClickPoint = dragPoint;
  [self setNeedsDisplay:YES];
}

- (void)mouseDragged:(NSEvent*)e {
  if (!dragging || selNote < 0 || dragPoint < 0 || !g_model.take) return;
  NSPoint q = [self convertPoint:[e locationInWindow] fromView:nil];
  bool freeMove = ([e modifierFlags] & NSEventModifierFlagShift) != 0;
  Note& n = g_model.notes[selNote];
  CurvePoint& p = n.pts[dragPoint];
  double lo = (dragPoint > 0) ? n.pts[dragPoint - 1].ppq + 1 : n.s;
  double hi = (dragPoint + 1 < (int)n.pts.size()) ? n.pts[dragPoint + 1].ppq - 1 : n.e - 2;
  double ppq;
  if (g_mode == kModeSmooth && dragPoint == (int)n.pts.size() - 1 && dragPoint > 0) {
    // glide target: follows the mouse freely in time (grid snap would make it a jump),
    // and is at least one grid step (or the rest of the note) long
    double a = n.pts[dragPoint - 1].ppq;
    double gridQN = MIDI_GetGrid(g_model.take, nullptr, nullptr);
    double gridPPQ = MIDI_GetPPQPosFromProjQN(g_model.take, MIDI_GetProjQNFromPPQPos(g_model.take, a) + gridQN) - a;
    double minLen = std::min(std::max(gridPPQ, 1.0), std::max(1.0, n.e - 2 - a));
    ppq = clampd(ppqOf(q.x), a + minLen, hi);
  } else {
    ppq = clampd(snapPPQ(g_model.take, ppqOf(q.x), freeMove), lo, hi);
  }
  if (dragPoint == 0) ppq = n.s;                         // the first point stays at the note start
  double v = semisAt(n, q.y);
  if (!freeMove) v = std::round(v);
  double r = bendRange();
  v = clampd(v, -r, r);
  if (std::fabs(ppq - p.ppq) < 0.01 && std::fabs(v - p.v) < 0.001) return;
  p.ppq = ppq; p.v = v;
  writePitch(g_model.take, n);
  changed = true;
  [self setNeedsDisplay:YES];
}

- (void)mouseUp:(NSEvent*)e {
  if (dragging) [self finishEdit:(g_mode == kModeSmooth ? "Pitch glide" : "Pitch point")];
  dragging = false; dragPoint = -1;
}

- (void)finishEdit:(const char*)what {
  if (changed && g_model.take) {
    std::string name = std::string("Mep-MPE: ") + what;
    Undo_OnStateChange_Item(nullptr, name.c_str(), GetMediaItemTake_Item(g_model.take));
    int keep = selNote;
    double s = keep >= 0 ? g_model.notes[keep].s : 0; int pitch = keep >= 0 ? g_model.notes[keep].pitch : 0;
    loadModel(g_model.take);
    selNote = -1;
    for (size_t i = 0; i < g_model.notes.size(); ++i)
      if (std::fabs(g_model.notes[i].s - s) < 0.5 && g_model.notes[i].pitch == pitch) selNote = (int)i;
  }
  changed = false;
  [self setNeedsDisplay:YES];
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
  [g_overlay setAutoresizingMask:(NSViewWidthSizable | NSViewHeightSizable)];
  [host addSubview:g_overlay positioned:NSWindowAbove relativeTo:nil];
}

static void tick() {
  HWND editor = MIDIEditor_GetActive();
  MediaItem_Take* take = editor ? MIDIEditor_GetTake(editor) : nullptr;
  NSView* host = editor ? findPianoRoll(editor) : nil;
  if (!host || !take) { detach(); g_model.take = nullptr; return; }
  attach(host);
  // keep the overlay on top and sized to the piano roll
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
      if ([NSEvent pressedMouseButtons] == 0 && reconcile(take)) loadModel(take);
      else if ([NSEvent pressedMouseButtons] != 0) g_model.hash.clear();   // check again later
    }
  }
  // the view: fast while the mouse is over the editor (scroll/zoom), slow otherwise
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
    [[g_overlay window] invalidateCursorRectsForView:g_overlay];
    [g_overlay setNeedsDisplay:YES];
  }
  if (g_cmdMain) RefreshToolbar2(0, g_cmdMain);
  if (g_cmdMidi) RefreshToolbar2(32060, g_cmdMidi);
}

static bool onAction(KbdSectionInfo* sec, int cmd, int val, int valhw, int relmode, HWND hwnd) {
  if ((g_cmdMain && cmd == g_cmdMain) || (g_cmdMidi && cmd == g_cmdMidi)) {
    setEditing(!g_editing);
    return true;
  }
  return false;
}

static int toggleState(int cmd) {
  if ((g_cmdMain && cmd == g_cmdMain) || (g_cmdMidi && cmd == g_cmdMidi)) return g_editing ? 1 : 0;
  return -1;
}

// P / S / 0 / Esc while editing and the mouse is over the piano roll.
// Keys with Cmd/Ctrl/Option keep going to REAPER.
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
  return 1;   // eaten: REAPER does not see it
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
  if (!JS_FindChildByID) {
    ShowConsoleMsg("Mep-MPE needs the js_ReaScriptAPI extension (install it with ReaPack).\n");
  }
  g_cmdMain = rec->Register("custom_action", &g_actMain);
  g_cmdMidi = rec->Register("custom_action", &g_actMidi);
  rec->Register("hookcommand2", (void*)onAction);
  rec->Register("toggleaction", (void*)toggleState);
  rec->Register("accelerator", &g_accel);
  rec->Register("timer", (void*)tick);
  return 1;
}
