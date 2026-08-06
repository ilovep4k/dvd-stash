# Media Manager — Design
> **Historical.** A design document from its date above, kept as a record of
> what was intended and why. Numbers and file layouts in it describe the
> project as it was then, not as it is now. `AGENTS.md` and `CLAUDE.md` are
> the current truth.


2026-07-25. Synthesized from five research passes over the codebase and the real
library at `/Volumes/DVD/DVDISO` (145 project folders), reconciled with the
`organize-dvd-collection` conventions the user wants preserved.

## The vision

The app's main window becomes a **project browser**: the left sidebar lists the
library's DVD project folders, selecting one shows a detail pane (cover art,
source facts, chapters, preview), and ripping is **chapter-picker-first** — the
user groups chapters into named scenes and each group rips directly with
`HandBrakeCLI --chapters X-Y`. The job queue, activity log, drag-drop, and the
Scene Marker Editor all survive.

## Folder conventions (canonical, from organize-dvd-collection)

```
<Title Folder>/                  # "{Title} - {Performer(s)}" (optional "- tags")
  cover-front.jpg cover-back.jpg # covers at root (also legacy *-cover.jpg etc.)
  metadata.md                    # enriched record; never overwrite blindly
  "Performer, 60fps.txt"         # legacy parsed-from-name metadata (read-only)
  Metadata Sources/              # saved IAFD/ADM pages
  Source/                        # .iso + disc companions (VOB/IFO/BUP/logs)
  Scenes/                        # ALL exported video (full titles + scene rips)
  Screens/                       # thumbnails, contact sheets, Menus/, Photos/
  Disc 1/Source ...              # multi-disc containers, organized per-disc
```

Reality check (census of the 145 folders): 81 ISO-at-root, 25 `VIDEO_TS/`
subfolder, 14 loose `VIDEO_TS.IFO/VOB` at root, 9 `Source/`, 26 no source
(ripped-only), 51 with cover art, 13 with txt metadata. **The scanner reads all
of these forever; nothing is migrated automatically.** Legacy `Exported/`
output folders remain recognized as done-markers by queue/catalog scripts.

Verified facts this design rests on:
- HandBrakeCLI scans loose-VTS folders and `VIDEO_TS/` parents directly.
- `--chapters N-M` rips a chapter range in one encode (no full rip + split).
- A VOB remuxes to previewable MP4 via `ffmpeg -c copy` in ~1–2 s (measured on
  a real 122 MB VOB); AVPlayer cannot play VOB directly.

## Model

`Models/DVDProject.swift` — `@Observable final class DVDProject`:
- `folderURL`, `title`, `performers: [String]`, `year: Int?`, `tags: [String]`
  (parsed from folder name: split on " - "; trailing numeric-only suffixes are
  release numbers, not performers; tags like `60fps` recognized)
- `source: DVDSource?` — `enum DVDSourceKind { iso, videoTSFolder, looseVideoTS }`
  plus `url`; nil for ripped-only projects
- `discs: [DVDProject]` — `Disc N/` containers become child projects
- assets: `coverFront/coverBack/artwork: [URL]`, `sceneFiles: [URL]` (Scenes/ +
  legacy Exported/), `screensFolder`, `metadataMD: URL?`, `legacyTxt: [URL]`
- `scan: HandBrakeScanResult?` (lazy, cached in-memory per session)

`Services/DVDLibraryScanner.swift` — plain class (matches repo pattern, no
actors for services with no shared mutable state beyond FileManager):
- `scanLibrary(root) -> [DVDProject]` — one level of title folders, skips
  `@eaDir`/hidden; fast (no per-folder deep recursion beyond 2 levels)
- `scanProject(folder) -> DVDProject` — source detection priority:
  `Source/*.iso` → `*.iso` → `VIDEO_TS/` → loose `VIDEO_TS.IFO` at root →
  `Disc N/` containers → ripped-only

## UI

`ContentView` becomes a `NavigationSplitView`:

```
┌────────────┬──────────────────────────────┬─────────────┐
│ LIBRARY    │  ProjectDetailView           │ ActivityLog │
│ ▸ projects │  ┌────────┐ Title (Year)     │ (toggle,    │
│  (145)     │  │ cover  │ Performers       │  Cmd+L)     │
│            │  └────────┘ src badge, facts │             │
│ JOBS       │  Titles ▸ chapters w/ groups │             │
│ ▸ queue    │  [chapter picker | rip all]  │             │
│            │  Scenes/ files (play/editor) │             │
│ + Drop ISO │  metadata.md summary         │             │
└────────────┴──────────────────────────────┴─────────────┘
```

- Sidebar: `ProjectBrowserView` — Library section (project rows: name, source
  badge ISO/VTS/loose/ripped, scene count) + Jobs section (existing rows).
- Library root: security-scoped bookmark in `AppSettings` (same pattern as
  `outputDirectory`); picker on first launch.
- Detail: `ProjectDetailView` — header (cover via `AsyncImage(file:)`, parsed
  title/performers), facts grid from lazy HandBrake scan (spinner, 10–30 s),
  chapter picker (default per user), "Rip all titles" one click away, Scenes/
  list with play-in-place (existing `VideoFilePlayerView`) and "Open in Scene
  Marker Editor", metadata summary.
- Preview of un-ripped source: remux first VOB (`-c copy`, temp file, existing
  player path). MVP previews the first VOB only; multi-VOB concat later.
- Drop handling, StatusBarView, ConversionBotView, SettingsView: unchanged.
- Scene Marker Editor: unchanged, reachable from Scenes/ files and after rips.

## Chapter-group rips

`Models/ChapterGroup.swift`: `ChapterGroup { range: ClosedRange<Int>, name,
performer }`; `ChapterRipSession` holds title + groups; validation against the
title's chapter count.

`HandBrakeService.encode(...)` gains `chapters: ClosedRange<Int>?` → emits
`--chapters N-M`. Chapter markers (`-m`) stay on so outputs reopen in the
editor.

Flow: scan → picker shows chapters (durations, thumbnails later) → user forms
groups (defaults: one group per chapter run; buttons merge/split) → names
auto-fill from folder parse + saved metadata → one `ConversionJob` per group
through the existing queue (stall detection, progress, logs for free) → output
`<project>/Scenes/{title} ({year}) - {performer} - Scene N, {fps}, {res}.mp4`
(existing `SceneMarkerSession.filename` conventions reused).

Full-title rips (`runHandBrakePipeline`) also move `Exported/` → `Scenes/`,
with the `Source/` hop for project-root resolution (scripts already updated).

## Metadata

`Services/ProjectMetadataService.swift`:
- Reads `metadata.md` (scraper's format: `# Title` / `## Release` / `## Cast` /
  `## IAFD` incl. scene rows / `## Provenance`) into a lightweight struct.
- Reads legacy `*.txt` names ("Performer, 60fps.txt") as display-only facts.
- Saving IAFD lookups: writes/updates `metadata.md` in the same format,
  appending an IAFD section + provenance line. Never overwrites an existing
  file without a diff-style confirm (matches organize-dvd-collection rule).
- Feeds the filename builder (title/year/performer per scene) so lookups
  persist across sessions.

## Phases

1. Model + scanner (verifiable against the census numbers)
2. Browser restructure (sidebar + detail skeleton, library bookmark)
3. Detail pane facts + preview + Scenes list
4. Chapter picker + `--chapters` encode + queue integration
5. metadata.md read/save + IAFD persistence
6. Build + verify against the real library (145 projects, Prairie Girls 8 loose
   layout, one real ISO scan)

Companion work already landed: Docker engine + Mac scripts write to `Scenes/`
+ `Screens/`, honor `Source/`, and treat `Exported/` as legacy (tested).
