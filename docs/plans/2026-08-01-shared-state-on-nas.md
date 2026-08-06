# Shared state on the NAS (prerequisite for an iOS viewer)
> **Historical.** A design document from its date above, kept as a record of
> what was intended and why. Numbers and file layouts in it describe the
> project as it was then, not as it is now. `AGENTS.md` and `CLAUDE.md` are
> the current truth.


**Status: planned, not started.** Written 2026-08-01.

## Why

An iOS viewer only works if both devices read the same truth. There is no
server and no database — the NAS library folder already *is* the database for
almost everything. The gap is a handful of files that live in the Mac's
Application Support and would silently diverge.

## Already shared — no work needed

Per project folder, on the NAS:

- `metadata.md` — title, year, studio, gendered cast, scene breakdown, source
  URL, the hidden `<!-- all-performers: … -->` line
- `cover-front.*` / `cover-back.*` and the rest of the artwork
- `disc-info.md` — title/chapter counts, fps, interlace facts
- `eventlog.txt` — that project's own history
- `Source/`, `Scenes/`, `Screens/`

That is most of what a viewer needs.

## What moves

| What | Now | Move to | Why |
|---|---|---|---|
| `rip-choices.json` | App Support, one file for the whole library | `<project>/rip-choices.json` | Real work product. Per-project means **no key at all**, which sidesteps the path problem below |
| performers DB + headshots | App Support `performers/` | `<libraryRoot>/.dvdtomp4/performers/` | Library-wide, partly user-authored (preferred flags) |
| chapter thumbnails | App Support `chapter-thumbs/` | `<project>/.thumbs/` (optional) | iOS **cannot** decode VOB frames itself; the Mac's cached frames are the only way a Scene Ripper view works there |

## What stays local — on purpose

- `library-<sha>.json` — derived cache; each device rebuilds it by scanning
- `iafd-cache/` — regenerable HTML cache
- UserDefaults: settings, library roots, the PIN hash (per-device by design)

## The landmine

`rip-choices.json` keys entries by absolute path:

```
"/Volumes/DVD/DVDISO/Night Shift 20 - Kiwi#t1": { "boundaries": [...] }
```

On iOS that path does not exist — you get a security-scoped Files URL. So even
if the file were shared, none of the keys would match. Storing the choices
inside the project folder removes the key entirely and makes them portable by
construction. Any other shared file must key on paths **relative to the
library root**, never absolute.

## Steps

1. `RipChoicesStore` reads/writes `<project>/rip-choices.json`; drop the
   `"<path>#t<title>"` key in favour of `{ "titles": { "1": {...} } }`.
2. One-time import on first launch: split the existing App Support file out to
   the projects it names, then leave the original in place (renamed `.migrated`)
   so nothing is destroyed.
3. `PerformerStore` moves to the library root, same JSON + slug.jpg layout.
   Falls back to the App Support copy when the library is offline.
4. Optional: `ChapterThumbnailService` writes per project instead of App
   Support. Costs NAS space, buys the iOS Scene Ripper.
5. Verify: rip choices survive a wipe of Application Support; a second machine
   pointed at the same library sees the same boundaries.

Roughly a day, most of it in step 2.

## iOS notes

- Pick the library folder once via the Files picker, keep a security-scoped
  bookmark — the same mechanism macOS uses for `libraryRoots` today. The
  scanner is pure file reading and ports as-is.
- Reaching the share: no native SMB API on iOS. Either Files.app /
  FileProvider (works, slower), or an HTTP endpoint on the Synology over
  Tailscale, which is already running.
- **Playback**: ripped MP4/MKV in `Scenes/` plays fine. An encrypted ISO does
  not — MobileVLCKit ships without libdvdcss, so VOBs will not decode on
  device. Browsing, metadata, cast and scene marking all port; ISO playback
  needs the Mac or the NAS to serve a stream or a ripped file.
- Ripping stays off iOS entirely: no subprocesses, so no HandBrakeCLI,
  makemkvcon or ffmpeg binaries.

## Known limitation, accepted

Two devices editing the same project is last-writer-wins. Per-project files
keep the blast radius to one title. That is fine for one person on two
devices; it is not conflict resolution, and nothing here pretends otherwise.
