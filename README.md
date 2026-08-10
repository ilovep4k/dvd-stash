# DVD Stash

**This repo is DVD Stash proper — the universal app.** Forked from
`dvd-to-mp4` with full history; the plan for the cross-platform (macOS /
Windows / Linux, React-first) rebuild is in
[docs/UNIVERSAL-APP.md](docs/UNIVERSAL-APP.md). The Swift macOS app below
remains the working reference implementation until the universal app
reaches parity.

---

macOS media manager for a DVD library: browse project folders, rip DVDs with
HandBrake (chapter markers included), group chapters into scenes and rip each
group directly, split videos in a marker editor, and catalogue everything with
contact sheets — plus a Docker image that runs the whole rip/catalogue
pipeline on a NAS.

## The app

- **Project browser** — add one or more library roots (one folder
  per title, [organize-dvd-collection](organize-dvd-collection/SKILL.md)
  layout). The scanner reads every real-world layout: ISO at the root or in
  `Source/`, a `VIDEO_TS/` subfolder, loose `VIDEO_TS.IFO/VOB` files,
  `Disc 1/` containers, ripped-only folders, and `!`/`~` collection parents
  (children become projects with a gold collection badge). Nothing is ever
  migrated or renamed. Scans are **cached** per library — launch is instant,
  one cheap listing detects new/removed folders, Rescan walks fully.
- **Search + filters** — the sidebar search matches title, performers, tags,
  collection, and the full `metadata.md` text; filter by organized layout;
  browse as thumbnail list or cover grid.
- **Rip** — HandBrakeCLI reads the CSS-encrypted ISO directly (libdvdcss, no
  mount) and encodes with the bundled preset ("DVD TO MP4 final", CFR, single
  pass, fast bwdif bob deinterlace). Chapter markers land in the MP4s.
- **Chapter rips (lossless MKV)** — scan a disc, click the chapters that
  start scenes (boundaries pre-suggested from DVD chapter names like `Sc_01`),
  and the title rips ONCE with makemkvcon (lossless, disc-read bound — minutes,
  not hours), then each group is cut out with `ffmpeg -c copy` in seconds.
  Output: `{title} ({year}) - {performer} - Scene N, {fps}fps, {res}p.mkv` in
  `Scenes/`. MP4 conversion runs in-app (`runMP4Encode`, same HandBrake preset).
- **Scrub flow** — "Rip Full Title to Scrub…" rips the whole title as one
  lossless MKV and auto-opens it in the marker editor: review every scene
  boundary frame-by-frame on real footage, then split. (The encrypted ISO
  itself can't be scrubbed — the 1-minute rip is what makes preview possible.)
- **Scene marker editor** — drop any video (MKV/MP4/AVI/MPG/VOB), mark
  boundaries (chapters auto-seed markers), split losslessly with
  `ffmpeg -c copy`. Videos already in a project's `Scenes/` split in place.
- **Organize on drop** — drop a title folder (or right-click a project →
  Organize Folder) and the vendored organize-dvd script lays it out: sources
  → `Source/`, videos → `Scenes/`, images → `Screens/`, covers stay at the
  root, macOS sidecars cleaned. Never overwrites, unknown files stay put.
- **Metadata browser** — "Find Metadata" opens an isolated in-app web view
  seeded with a search for the title on Adult DVD Marketplace or IAFD. Browse
  to the DVD's page (complete any age gate yourself) and click **Use This
  Page**: catalog fields, cast, IAFD scene data, and front/back cover art
  land in the project as `metadata.md` + `cover-front/back.*`. Existing
  `metadata.md` files are never overwritten.
- **IAFD metadata** — built-in search + scraper (no API keys). Lookups can be
  saved as `metadata.md` in the project folder and auto-load next time.

Output conventions (shared with the scripts and Docker engine): rips →
`<project>/Scenes/`, imagery → `<project>/Screens/`, covers + `metadata.md`
at the project root, disc images in `Source/`. Legacy `Exported/` folders are
still recognized.

## Install

Dependencies (Homebrew):

```bash
brew install handbrake libdvdcss ffmpeg xcodegen
```

Chapter rips also need [MakeMKV.app](https://makemkv.com) (free for DVDs) —
the app runs its bundled `makemkvcon` for the lossless MKV pass.

(`lsdvd`, `vapoursynth` + QTGMC are only needed for the legacy ffmpeg
pipeline — the HandBrake flow doesn't use them.)

Build with Xcode:

```bash
cd DVDtoMP4
xcodegen generate
xcodebuild -scheme DVDtoMP4 -configuration Release build
```

No Xcode? Command Line Tools are enough:

```bash
cd DVDtoMP4
./build-clt.sh        # → build/'DVD Stash.app' (+ the contactsheet tool)
```

The HandBrake preset is bundled into the app by both builds. On first launch,
pick your library root from the sidebar.

## Batch scripts

- `queue-pending.sh [-n] [root]` — queue every disc that has no rip yet into
  the app (idempotent).
- `catalog.sh [-f] <disc|library|mp4>` — post-rip cataloguing: contact
  sheets, chapter-fade scene splits, menu stills/video, photo extraction.
- `scene-starts.sh <mp4>` — which chapters open on black (scene boundaries).

## Platforms & hardware encoding

HandBrake is the cross-platform layer: the engine contract (preset + flags +
folder conventions) is identical everywhere; only the encoder backend varies.
The preset defaults to **x264 software** on purpose — best quality-per-bit
for DVD-res archival. Hardware encoders are an opt-in speed trade:

| Platform | Runs via | Hardware encode |
|---|---|---|
| Synology DS920+/DS218+ (Intel NAS) | Container Manager, `linux/amd64` image | CPU (x264) — fine, just slow; nightly queue absorbs it |
| macOS (Apple Silicon/Intel) | the native app | `defaults write com.jabflix.dvdtomp4 videoEncoderOverride vt_h264` → VideoToolbox |
| Windows | WSL2 + Docker today (CPU); native port planned in [docs/WINDOWS-PORT.md](docs/WINDOWS-PORT.md) | NVENC via native HandBrakeCLI.exe (`VIDEO_ENCODER=nvenc_h264` once ported) |
| Linux + NVIDIA | Docker | `VIDEO_ENCODER=nvenc_h264` — needs a HandBrake build with NVENC (Debian's has none) + nvidia-container-toolkit |

Container: `VIDEO_ENCODER` / `HB_EXTRA_ARGS` env vars. App: the
`videoEncoderOverride` default (no UI yet). Note the container's Debian
HandBrake is CPU-only — hardware encoding always comes from a native
HandBrake on the host platform.

## Docker engine (NAS)

The full rip + catalogue pipeline in one Linux image — see
[docker/README.md](docker/README.md):

```bash
docker build -f docker/Dockerfile -t dvdtomp4 .
docker run --rm -v /volume1/DVD/DVDISO:/library dvdtomp4   # rip + catalogue everything pending
```

## Repo layout

- `DVDtoMP4/` — the macOS SwiftUI app (XcodeGen project)
- `docker/` — containerized engine (Debian + HandBrakeCLI + libdvdcss + ffmpeg)
- `handbrake/UserPresets.json` — the encode preset (bundled into the app)
- `tools/ContactSheet.swift` — 4×4 contact-sheet generator (AppKit, macOS)
- `organize-dvd-collection/` — library organizer skill + scraper the
  folder/metadata conventions come from
- `docs/plans/` — design docs
- `src/dvd2mp4/` — legacy Python CLI (reference only, unmaintained)

See [STATUS.md](STATUS.md) for what is verified vs untested, and
[CLAUDE.md](CLAUDE.md) for architecture details.
