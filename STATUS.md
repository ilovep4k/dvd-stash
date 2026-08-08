# Status — 2026-07-31 (evening)

Two surfaces, one engine contract (HandBrake preset + flags + folder
conventions). Everything below is stated by what was actually run, not by
what was written.

## What to test right now

| Surface | Latest artifact | How to get it fresh |
|---|---|---|
| macOS app | Xcode Debug build | `cd DVDtoMP4 && xcodegen generate && xcodebuild -scheme DVDtoMP4 build`, then relaunch — a running app does **not** pick up rebuilds |
| Docker engine | `dvdtomp4:latest` (arm64), `dvdtomp4:amd64` | `docker build -f docker/Dockerfile -t dvdtomp4 .` |
| DS920+ | image copied over | `docker save dvdtomp4 \| ssh nas docker load`, then Container Manager → Project → paste `docker-compose.yml` + `.env`. The old build-from-a-repo-URL route died with the remote. |

## Verified (with evidence)

- **Docker, real encrypted DVD** — *Hometown Talent Search 9* (3.72 GB CSS
  ISO): libdvdcss key negotiation → 2 titles ripped (117 min → 3.1 GB h264
  710×476 60fps CFR, 5 chapters embedded) → 4 chapter-fade scene splits →
  contact sheets → menu still + clip. ~35 min on a 4-core ARM VM (~3.5×
  realtime). Output landed in `Scenes/` + `Screens/`, ISO untouched.
- **amd64 image** — built via buildx, verified `x86_64` + HandBrake 1.9.2 +
  libdvdcss + ffmpeg drawtext. This is what the DS920+ runs.
- **Compose build** — real `docker compose build` plus a queue dry-run, both
  clean. Verified against a repo URL, which no longer exists; the image now
  ships by `docker save`/`load` and that path has not been re-verified since.
- **App builds from a fresh checkout** — `xcodegen generate` → Release build
  → succeeded, preset bundled in `Contents/Resources`.
- **Library scanner** — harness run over the real 145-folder library: all five
  layouts detected (87 ISO, 24 VIDEO_TS, 16 loose VTS, 3 disc-container, 14
  no-source), performer/tag parsing correct on spot-checked folders.
- **metadata.md service** — round-trip: create → read back → refuses a file
  that already has an IAFD section → append-only otherwise.
- **`--chapters X-Y` contract** — CLI encode of a chaptered test file produced
  exactly the requested range with markers intact.
- **MakeMKV chapter-rip pipeline (CLI contract)** — *Sample Movie 9* (3.8 GB CSS
  ISO): `makemkvcon -r mkv iso:… 2 <dir>` ripped the 2:19:10 main title
  losslessly in ~1 min (3.7 GB MKV, 8 chapters with names). Title matching
  confirmed on real data: HandBrake title 2 (8352 s / 8 ch) ↔ makemkv id 2
  (8350 s / 8 ch). `ffmpeg -c copy` scene cuts took 3.5 s / 5.6 s, streams
  bit-identical (mpeg2video 720×480), chapters rebased to each clip. Robot
  attrs verified live: TINFO 8 = chapters, 9 = duration, 27 = filename;
  progress via `PRGV:cur,total,max`.
- **Boundary auto-suggestion** — `#if DEBUG` self-test covers both library
  naming conventions (`Sc_NN` markers; `1-bj`-style leading numbers) and the
  default-names no-op; runs on first picker open.
- **AVFoundation plays the MKV rips (after remux)** — Scene 1 test MKV
  remuxed `-c copy` to MP4: `AVURLAsset.isPlayable == true`, video + AC-3
  audio tracks load. The scrub flow's player path is viable.
- **organize-dvd.zsh false-error fix** — the `(( A )) && B || (( A )) &&
  err++` precedence bug counted an error on every successful folder creation;
  fixed and re-run on a synthetic title folder: clean success message,
  correct Source/Scenes/Screens layout, covers kept at root.
- **metadata-scraper.py on stock python** — `Path | None` annotations broke
  `/usr/bin/python3` (3.9); `from __future__ import annotations` fixes it.
  Fixture test (saved ADM + IAFD pages): metadata.md with Release fields,
  cast, IAFD scene list, and cover-front.jpg — exit 0.
- **Chapter-group rip END-TO-END through the app** (2026-07-31 PM, via the
  automation endpoint): *Sample Movie 9* scan → 2-group rip → 2m02s lossless
  MakeMKV pass → both scene MKVs in `Scenes/` with correctly rebased chapter
  tracks (the run caught and fixed an output-side `-ss` bug that dropped
  chapters from deep cuts, and FFmpegService's missing PATH fallback).
- **Organize + metadata import through the app** — organize moved a synthetic
  title folder into Source/Scenes/Screens with a clean report; Marketplace
  fixture import created metadata.md + cover in a real project; IAFD fixture
  import appended the IAFD section (never-overwrite held on the repeat run).
- **Preferred-performer ordering** — fixture cast leads with Jane Doe
  (in preferred-performers.txt), marked-male castboxes dropped.
- **Library scan cache** (measured 2026-08-01, 301 projects at the time) — cold launch scanned 301 projects (176 standalone
  + 125 in 5 "!"-collections, 42 organized) in ~57 s and wrote the cache;
  warm relaunch loaded "from cache" with a single NAS directory listing.
- **Automation endpoint** — `DVDTOMP4_AUTOMATION_PORT=8973 …/DVDtoMP4 &`
  then curl /state /scan /chapters /chapter-rip /full-rip /organize
  /import-metadata /reload /log. Localhost-only, off by default.
- **Scripts** — bash (container) and zsh (Mac) twins agree on queue
  detection, `Source/` hop, `Exported/` legacy done-marker, idempotent re-runs.

## Untested — the honest gap list

1. **The app's UI end-to-end.** Nobody has driven the project browser, detail
   pane, Scan Disc, chapter picker, preview player, or Save-to-Project by
   hand. It compiles and launches against the real library; that is all.
2. **Chapter-group rip on a real ISO through the app** — the makemkv + split
   contract is proven at CLI level on a real ISO (see Verified); the Swift
   pipeline (`runChapterRip` → MakeMKVService) compiles but has not been
   driven through the UI. VIDEO_TS (`file:` source spec) untested even at CLI.
3. **VOB preview inside the app** — the remux path is proven separately, not
   through `ProjectDetailView`.
4. **IAFD lookup** — blocked on this Mac by Tailscale DNS null-routing
   iafd.com.
5. **The amd64 image on the actual DS920+** — built and sanity-checked under
   emulation here, never run on the NAS.
6. **UI surfaces not yet hand-driven** — the user has clicked the chapter
   picker (screenshots confirmed it works); still unclicked: scrub flow's
   editor hand-off, the metadata browser sheet (its scraper leg is verified;
   the WKWebView + age-gate + Use This Page path is not), cover grid, search
   field, and the multi-library Add/Remove menu. IAFD browsing in-app also
   needs the Tailscale DNS block on iafd.com lifted.
7. **VIDEO_TS (`file:`) makemkvcon sources** — still untested even at CLI;
   all live runs used ISO sources.
8. **Chapter-frame UI legs** — the IFO cell-offset parser and per-chapter
   frame extraction are verified at CLI on a real disc (byte-identical
   offsets Python vs Swift, 15/15 frames, black-frame pattern confirmed,
   scramble check clean), and black-frame auto-detect is pinned by a DEBUG
   self-test to that disc's measured data. Unclicked in the app: Generate
   Chapter Frames, Auto-Detect Scenes, the scene-per-row picker layout, the
   in-field IAFD dropdown, Set-start from the breakdown, in-picker Find
   Scenes on IAFD, and Rename Folder.

## Not built (deliberate)

- GHCR prebuilt image (needs an explicit publish decision).
- Windows native port — plan only, see `docs/WINDOWS-PORT.md`.
- Shared state on the NAS (rip choices, performers DB, thumbnails move out of
  Application Support) — prerequisite for an iOS viewer. Plan only, see
  `docs/plans/2026-08-01-shared-state-on-nas.md`.
- Settings UI for `videoEncoderOverride` (today: `defaults write`).
- Multi-VOB preview (MVP previews the first content VOB).
- `Screens/` imagery and parsed `metadata.md` fields are not surfaced in the
  detail pane (files are listed/linked, not rendered).
- Library list doesn't auto-refresh after a full-title rip (chapter rips do).
- Legacy code still in tree by design: `runPipeline`, `runSceneSplit`,
  `SceneDetector`, and the Python CLI in `src/dvd2mp4/`.
