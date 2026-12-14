# Mep-MPE

Ableton-style per-note expression editing (MPE: Pitch, Slide, Pressure) inside REAPER's own MIDI editor. macOS (Apple Silicon and Intel).
Free, by Moksie Meppie. Part of the Mep-MIDI tools.

## Install
1. Download `Mep-MPE-macOS.zip` from Releases and unzip.
2. REAPER: Options > Show REAPER resource path > open **UserPlugins**, copy `reaper_mep_mpe.dylib` in.
3. In Terminal: `xattr -d com.apple.quarantine ~/Library/Application\ Support/REAPER/UserPlugins/reaper_mep_mpe.dylib`
4. Needs **js_ReaScriptAPI** (ReaPack). Restart REAPER.

## Use
- Set your synth to MPE (Serum 2: menu > MPE on, MPE Bend Range 48). The bend range is shared with Mep-MIDI (default 48).
- Click **MPE** top-left in the piano roll, or run *Mep-MPE: Toggle note expression editing* (give it a shortcut).
- **Points [P]**: click a note to add a point, drag points, double-click or Alt-click a point to delete it.
- **Smooth [S]**: press on a note and drag to the target row for a smooth glide.
- **Flat [0]**: click a note to remove its curve. **Esc** leaves editing.
- **Pitch / Slide / Pressure**: choose the lane in the toolbar. Pitch is drawn on the notes;
  Slide (CC74) and Pressure (channel pressure) get a panel at the bottom of the piano roll.
- Drag the line between two points to bend it; double-click the line to add a point there.
- Right-click (or Alt-click, or double-click) a point to delete it.
- Hold **Shift** while dragging for free movement (no grid/semitone snap).
- One piano-roll row = one semitone. Curves are normal pitch-bend MIDI on the note's own channel (2-16).

## Build
`./scripts/build.sh` (Xcode Command Line Tools) or push to GitHub: the Actions workflow builds it,
and a `v*` tag publishes a release.
