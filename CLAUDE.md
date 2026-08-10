# CLAUDE.md

## THE UNIVERSAL APP (start here)

This repo is DVD Stash proper: a cross-platform rebuild around a headless
TypeScript core. The Swift macOS app below remains the reference
implementation; the core replaces it surface by surface.

- `packages/contracts` — the route contracts + fixtures every backend must
  pass (`check()` / `checkServer()`). Payload rules that must never break:
  `cast` stays an array of strings (new facts are SIBLING keys), kinds
  travel in `/titles`, `/scene-details` never grows `hasDisc`.
- `packages/core` — the headless server: scanner (five disc layouts,
  collections), metadata.md parsers (legacy `## IAFD` read forever),
  pipelines (makemkvcon rip / HandBrakeCLI encode / IFO chapter offsets),
  the job queue, and the canonical web page (`web/index.html`, extracted
  from LibraryServer.swift — edit THIS copy now).
- `packages/ui` — the React port (per-surface plan in its README).
- `deploy/` — Dockerfile + compose for the NAS.

Run: `npm test` (contract + unit suites; a fixture library on a live
port), `STASH_LIBRARY=/path npm run core` to serve a real library.
Rules carried from the Mac app: the viewer is a dumb remote; projects
resolve by lookup, never path-building; mutating routes are POST-only;
per-film data lives WITH the film (scan records, rip-choices,
metadata.md) so a library outlives any one machine or app.

---


## Project Overview

DVDtoMP4 is a macOS SwiftUI application (and companion Python CLI) that converts DVD ISOs to H.265 MP4 files with scene detection and QTGMC deinterlacing. It also supports dropping video files (MKV, MP4, AVI, etc.) for manual scene marking with metadata-plugin integration.

## Architecture

### macOS App (DVDtoMP4/)

Swift 5.9 / SwiftUI / macOS 14+ / XcodeGen (`project.yml`)

```
DVDtoMP4/DVDtoMP4/
├── App/DVDtoMP4App.swift          # @main, dependency checking on launch
├── Models/
│   ├── ConversionJob.swift        # @Observable job with status, stage, progress
│   ├── ConversionStage.swift      # Pipeline stage enum (queued→complete)
│   ├── BotState.swift             # ASCII bot animation frames per stage
│   ├── AppSettings.swift          # UserDefaults singleton (encoding, scene detection, QTGMC)
│   ├── LogEntry.swift             # Timestamped log model
│   ├── SceneMarker.swift          # Manual scene marker (timestamp, type, performer)
│   ├── SceneMarkerSession.swift   # Session state for manual scene marking editor
│   └── IAFDMetadata.swift         # Parsed IAFD data (title, year, scenes w/ performers)
├── ViewModels/
│   └── ConversionViewModel.swift  # Main orchestrator — job queue, pipelines, dependencies
├── Views/
│   ├── ContentView.swift          # HSplitView + toolbar + drag-and-drop
│   ├── DropZoneView.swift         # Empty state drop zone
│   ├── SceneMarkerEditorView.swift # Video player + manual marker timeline + IAFD
│   ├── MarkerTimelineView.swift   # Draggable marker timeline component
│   ├── ConversionBotView.swift    # Animated ASCII bot
│   ├── JobRowView.swift           # Job list row with progress
│   ├── ActivityLogView.swift      # Live log side panel
│   ├── StatusBarView.swift        # Bottom status bar
│   └── SettingsView.swift         # Preferences (General, Encoding, Advanced)
└── Services/
    ├── FFmpegService.swift        # Process execution, probing, encoding (~870 lines)
    ├── SceneDetector.swift        # Black frame + silence overlap detection (legacy auto)
    ├── IAFDService.swift          # IAFD search + movie-page scraper (no AI)
    ├── Encoder.swift              # QTGMC/FFmpeg encoding with progress
    ├── DVDExtractor.swift         # lsdvd parsing, VOB concat list creation
    ├── ISOService.swift           # hdiutil mount/unmount
    └── FileOrganizer.swift        # Output folder structure, cleanup
```

### Python CLI (src/dvd2mp4/)

Legacy reference implementation. Same pipeline concept but uses PySceneDetect and tkinter GUI.

## Project Browser (main UI)

The app is a library browser: `AppSettings.libraryRoot` (security-scoped
bookmark + path fallback) points at the DVD library (one project folder per
title, organize-dvd-collection layout). `DVDLibraryScanner` reads all five
real-world layouts — ISO at root, ISO in `Source/`, `VIDEO_TS/` subfolder,
loose `VIDEO_TS.IFO/VOB` at root, ripped-only — plus `Disc N/` containers,
never migrating anything. `ContentView` is a `NavigationSplitView`:
`ProjectBrowserView` sidebar (projects + job queue) → `ProjectDetailView`
(cover art, lazy HandBrake scan facts, inline preview via
`VLCEmbeddedPlayer` — libvlc dlopen'd from the user's VLC.app; ISOs and
VIDEO_TS open through libdvdnav so their MENUS are live, clickable in the
picture, with a "play the whole disc" button and a live Title N readout that
says which title a menu entry actually leads to) →
optional `ActivityLogView`. Source shows ONE disc row (`DiscArtView` +
name + title count) that drops open into that disc's titles — collapsed by
default, durations + chapter counts + chapter-name hints per row, scrolling
inside the dropdown past 8 titles, each row opening the Scene Ripper in the
workspace pane. The dropdown stays open while the ripper works (only one
ripper loads at a time, so the list is the way back). Multi-disc sets get a
disc row per disc. `ChapterSelectorView` — the **Scene Ripper** —
sets in/out points: nothing selected by default, each scene start drops its
chapters onto their own tinted row with the scene info (number, span,
duration, any number of performer fields with in-field dropdowns) on the
right. Chips are rectangles with the chapter's decoded first frame on top —
`ChapterThumbnailService` reads exact cell byte offsets from the IFO (VMG
TT_SRPT → VTS PTT → PGC → cell first sector; ffmpeg timestamp seeks are
unusable on VOBs) and decodes one frame per chapter (~0.1 s each, cached in
App Support incrementally, scramble-checked; library ISOs are decrypted
rips). Frames auto-generate on open; chips then scrub (±1 s arrows,
click-anywhere bottom timeline — deep seeks go byte-proportional in the
cell span — and a flip-book play button). **Resting** on that timeline for
500 ms decodes the frame under the pointer too, via the same call a click
makes; every mouse move cancels the pending decode, so sweeping across the
bar asks the disc for nothing. A white tick follows the pointer, because a
trigger that IS "wait" has to look like it is waiting. While frames decode —
and while a disc is scanned — the placeholder is `SpinningDisc` /
`LoadingDiscView` ("Loading DVD — Frame 4 of 22") rather than a hairline
`ProgressView`: reading the disc is the one genuinely slow thing here and it
used to look like a stalled view. The part that spins is a sheen swept round
the rim; a symmetric disc rotating looks perfectly still.
"Auto-Detect Scenes" applies the
fade-in model (ONLY a black first frame ≥60 s starts a scene — duration
alone never does; trailing short black chapters become the ignore point) —
core is pure `ChapterRipSession.detectScenes`, pinned by a DEBUG self-test
to measured disc data. `ChapterThumbnailService.probeFieldCadence` answers
the real 60fps question the disc header lies about: ~500 frames from the
biggest title set's byte midpoint through ffmpeg `idet` classify pixels as
interlaced (true 60fps on deinterlace), telecine (3:2 pulldown film, 24p
content), or progressive — probed once on first project view, cached in
the library cache, shown as clickable 60fps/30fps + Interlaced/Progressive
pills next to the source pill (the header claim keeps its own pill so a
lying disc shows "Progressive + 60fps"). Every pill/tag click drives
`viewModel.librarySearch`; fps/scan/source terms filter by class exactly,
other terms substring-match the search blob. Right-clicking an image in
the Files box offers Use as Front/Back Cover (copies to canonical
cover-front/back.<ext>). The IAFD scene breakdown auto-fills below the rows
(Set-start menus add a start + pin that scene's performer; positional
group→scene naming when chapter names lack Sc_NN; in-picker lookup with a
pick-the-right-movie fallback sheet; dropdowns offer the full gendered cast
from metadata.md's hidden `<!-- all-performers: … -->` line). Sc_NN chapter
names still pre-suggest boundaries. Every choice saves to rip-choices.json
as it's made; opening a preview or switching projects dismisses the ripper
and each project's right panel restores on return. The whole session queues
as ONE `ConversionJob` (`ConversionJob.ChapterRipSpec` with N groups) — a
single lossless `makemkvcon` pass, then `ffmpeg -c copy` cuts per group,
named `{title} ({year}) - {performer} - Scene N, {res}p.mkv`
(multi-performer groups join names with " & ") from a post-rip probe.
Projects can be renamed from the library context menu (Rename Folder… —
folder name drives title/metadata/organize) and the sidebar sorts by name
or folder dates. ISO/VOB playback in the embedded VLC forces yadif2x.

Every Title carries a **Kind** — `TitleKind`, ONE list shown identically on
the detail page and inside the Scene Ripper: Main Title, Bonus Scene, BTS,
Interview, Trailer, Intro, Outro, Credits, Slide Show, Menu, Ignore. It
replaced two overlapping concepts that each knew half the answer — Role
(Feature/Extra/Junk), which decided whether a title got ripped and lived on
the detail page, and Category, which decided what its outputs were CALLED and
lived only in the ripper. So the page couldn't say "slideshow" and the ripper
couldn't say "junk", and the place you notice title 6 is ten seconds long was
the place with no way to say so.

Role and `unit` are DERIVED from the Kind, which is why `TitleRole.propose`
(longest → Feature; under the settings floor → Junk; ≥10 chapters averaging
<15 s → Junk "phantom playlist"; else Extra) and its five-disc self-test are
untouched, and why every existing output filename is unchanged. Nothing on
disk migrated: the stored pair (role in the scan record, category in
`rip-choices.json`) reads and writes exactly as before and the Kind is derived
on read — a `ponytail:` comment names that two-stores-one-concept ceiling.

A human override is sticky and never re-proposed over; the proposal itself is
recomputed on every read, so improving the rules improves existing projects.
Ripping covers everything not marked Ignore, and skipped titles are logged with
their reason — this replaced a hidden `minTitleDuration` filter that made a
skipped title indistinguishable from one that didn't exist. Ignored titles are
**hidden from the title list by default** (Show/Hide Junk in the Source ⋯ menu,
count still shown), and right-clicking a title hides it. The title bar itself
expands that title's scenes; **Edit Scenes** is its own button, because tapping
the bar used to load a disc by accident. Pinned by a DEBUG self-test against
five measured discs (the phantoms sit at 5.8–5.9 s/chapter; the densest real
title in the library is 1.65 ch/min).

Note on those self-tests, which are load-bearing and have killed the app three
times: in a DEBUG build an `assert` is not a failing test, it is a SIGTRAP. So
they assert RELATIONSHIPS, never display strings. `TitleCategory.photos.label
== "Slide Show"` tested nothing except that nobody had renamed a word, and when
somebody did the app died on every chapter rip. The rule it should have stated —
only `.main` gets a special unit, every other category names its own outputs —
survives any rename. Do not add an assert on a label.

Run them without launching the app — `./tools/run-selftests.sh` compiles every
source but the `@main` entry point, generates a driver from the source, and
runs all of them at `-Onone -D DEBUG` in under a minute. Before this the only
way to reach an assert was to open the app and click the thing that hits it,
which means shipping the crash to find the crash — and it has cost a fourth
one. The driver is generated rather than listed because a hand-written list
covered 21 of the 37 that exist.

```bash
./tools/run-selftests.sh
```

Swift will not tell you a view is never rendered, or that a flag is written
and never read. Four bugs in one afternoon were exactly that shape — Undo Rip
set a flag no dialog observed, the cover refresh lived in a view removed from
the layout, the crop controls were gated behind a flag nothing set, and the
finished-jobs list lost its only reader. Each compiled and did nothing.
`tools/find-dead-code.py` counts identifier occurrences and reports
declarations that appear exactly once. It is lexical, not a compiler, so
every line is a CANDIDATE — but it is repeatable, and it is how the twelve
sites currently marked `// DEAD:` were found.

```bash
python3 tools/find-dead-code.py
```

Each disc gets its own folder: `Source/<disc name>/` holds the Original and
`MKV/` (its lossless whole-title **Masters**). The name comes from the
Original's own filename (`HARBOUR_LIGHTS_06_DISC_ONE`), never a generic
"Disc 1". `SourceMigration` moves discs into those folders and runs ONLY
inside Organize — never on scan, never on view — because moving a user's
files is something they pressed a button for. It is a rename on the same
volume, so a 7 GB ISO moves instantly. Masters are deliberately NOT in
`Source/MKV/`: this library already keeps scene masters awaiting an MP4
there, and everything in that folder is treated as owing an encode. A Master
is an intermediate for cutting, not a deliverable. `runChapterRip` keeps the
whole title as a Master and reuses it on the next run, so re-cutting a scene
boundary costs an ffmpeg copy instead of another disc pass; "Rip Masters"
(disc row menu, `POST /rip-masters`) reads a disc once into a Master per
non-Junk title. The Master's filename carries the title's duration, which
doubles as the check that it really is that title.

A folder holding several FILMS is a different problem from one holding several
discs, and `CollectionSplit` is the answer. "River Road 1-7" is seven movies in
one project folder — and everything downstream is per-project (one cover, one
`metadata.md`, one `rip-choices.json`, one breakdown), so six of the seven can
never be finished. The library already READS the fix: `scanLibrary` treats a
`!`/`~`-prefixed folder as a collection parent and makes projects of its
children, and six such folders were built by hand. This is the other half —
Organize offers a preview of every move (`CollectionSplitSheet`), and Split
renames the folder to `! River Road` and gives each film its own project
inside, carrying its `.MDS`, its `Metadata/scan-<disc>.json` and its chapter
thumbnails along. It does not then organize the seven; that is a batch, and the
point of splitting is that each film is now its own decision.

The load-bearing rule is SERIES vs SET, because both look like several discs in
one folder: `Harbour 4 d1.iso` + `d2.iso` is ONE film and must stay together,
while `RIVER_ROAD_2/_3` are two films. A filename is read as (series, volume,
disc-within-set) and discs agreeing on volume stay in one project. **The order
the markers come off in is the whole trick** — read the volume first and
"Harbour 4 d1" becomes volume 1 of a series called "Harbour 4", splitting
every two-disc feature in the library into two projects each holding half a
film. Measured across the whole library on 2026-08-04 (321 projects then)
rather than reasoned about: 3 folders are
offered a split (exactly the three that are series) and 9 multi-ISO folders are
declined, every one a real two-disc set. Their spellings are self-test data, not
prose: `[Disc1]`, `{Disc 2}`, `(disc 1)`, `_D1`, `_DISC_ONE`. Loose artwork
numbered the other way round (`JB4-aposter.jpg`) is claimed all-or-nothing — one
number naming a film that isn't there means the reading is wrong and nothing
moves.

A folder holding **both an ISO and a VIDEO_TS** gets checked on Scan Disc
(`SourceDuplicate`, including the scan answered from the stored record — a
cached scan says nothing about the folder beside it). The image is MOUNTED and
read: every filename and exact byte size must match, then the IFO/BUP files —
the disc's title/chapter structure — must hash identical. VOBs are deliberately
not hashed (8 GB read twice is minutes over SMB; removal is reversible, which
is what buys skipping it). Nothing is trusted from a name or a size: this
library contains `Coastline 10 … - 480p.iso`, whose first bytes are
`1a45dfa3 … matroska` — an MKV with the wrong extension, refused by hdiutil,
122 MB smaller than the VIDEO_TS that is that disc's only copy. Removal is a
button (per `SourceMigration`) and goes to the **recycle bin**, never `rm`.
Two things are separate questions: identical bytes, and a redundant folder.
The Lantern 17's copies are provably identical, yet HandBrake reads its ISO as
ONE title of 11163 s with a single chapter while the folder reads 16 titles
with 41 chapters — only the folder can be marked up. `scanCaveat` compares how
each side scans and WITHHOLDS the button when the folder scans better, so the
feature can't reclaim 8 GB by quietly making a disc uncuttable.

Scans live with the project: `Metadata/scan-<disc>.json`, keyed by the disc's
IDENTITY (ISO9660 volume label + exact byte size), so a scan survives the
project being moved, renamed or copied to another machine — "scan once, ever".
The record is read BEFORE this Mac's library cache, which is a disposable
accelerator (ADR 0001); a record that exists but won't parse is logged loudly,
because silence there costs a whole disc pass. Single-disc folders backfill a
record from the cache on first view; multi-disc folders don't, because cache
entries written before the multi-disc scan fix can pair one disc's path with
another disc's titles.

The sidebar toggles **DVDs / Performers** under the search: rows carry the
release year in grey (not the cast — a 30 pt row fits three names of twelve
and reads as truncated, while the year is what separates two discs sharing a
title), and Performers lists the favourites with their faces, clicking one
filtering the films. The header's ⋯ menu holds Open in Finder, Rescan
Collection and **Favourite Scenes** — a grid of scenes from everywhere, 30 to
a page. A scene is a favourite two ways: hearted (stored in that project's
`scenes.json`) or **credited to a favourite performer**, which is DERIVED and
never written — writing it would mean touching every project's scenes.json on
the first star and having no way back. The cast test reads the filename
(the naming convention puts the performer in it, and filenames come free with
the scan) and is delimited, not `contains`, or "Ali" matches Alice.

`SceneDetailsView` plays the scene edge-to-edge with the transport ON the
picture (`VLCEmbeddedPlayer.Chrome.overlay` — no disc-menu pad, no frame-grab
button, no open-in-VLC; frame grab is right-click) and offers all three copies
side by side: **disc / master / MP4**. Not a progression — putting them
together is how you tell a bad cut from a bad encode. Unripped scenes get a
`SceneStore.discKey` record so the heart has something to toggle; every scene
edit goes through `viewModel.saveScene`, which bumps `sceneRecordsVersion`
(SceneStore is a static cache and observes nothing, so the card's heart saved
perfectly and never repainted).

Right-clicking a cast member offers Add to Favorites, **View on IAFD** and
**Scrape Performer Data**. The person link was always in the movie-page HTML —
the parser matched those anchors to sniff gender out of the URL and discarded
the URL — so it costs no lookup. `IAFDPersonScraper` reads the person page
through `BrowserSession`; its self-test uses markup captured from a live page,
because three things there defeat the movie-page patterns: the biodata value
is a `<div>` for Performer AKA and a `<p>` for everything else, the label is
pretty-printed across lines ("Performer \n AKA"), and the filmography's first
cell is DataTables' `<td class="sorting_1">` — the same trap that once made
every movie search return zero rows.

Three project-level actions in the detail pane / browser: **Find Metadata**
(`MetadataBrowserView` — opens on a pick-a-service modal (ADM or IAFD, no
auto-search); persistent default WKWebsiteDataStore shared with
`IAFDBrowserSession`;
"Use This Page" hands `document.documentElement.outerHTML` to the vendored
`metadata-scraper.py`, which writes `metadata.md` + covers and never
overwrites), **Organize Folder** (context menu / folder drop —
`organizeFolder` spawns the vendored `organize-dvd.zsh` with
`APP_MODE=1 SKIP_LIVE_LOOKUP=1`), and **Rip Full Title to Scrub…** (picker
footer — single-group MKV rip whose `openInEditor` spec flag auto-opens the
result in the Scene Marker Editor; editor splits land beside the source when
it lives in `Scenes/`/`Exported/`).

The window is width-responsive: under 1180 pt the library sidebar leaves
the layout and becomes a floating overlay panel (⌘1), under 860 pt the
project + workspace panes collapse into tabs; every pane minimum fits the
720 pt window minimum. Covers open in a full-window lightbox (arrow keys
page the project's artwork). A 4-digit PIN (`AppLock`, salt+SHA-256 in
UserDefaults — deliberately NOT the Keychain, whose ACL is bound to the code
signature and so breaks on every locally-signed rebuild; see the comment in
`AppLock.swift`) gates the whole app — `ContentView` isn't constructed until
unlocked, so the library never loads behind the lock screen; ⌘⇧L locks,
Settings › Security changes the PIN. `idleBlur()` is the middle setting
between that and the artwork blur, for the case both miss — you got up, and
the screen is still showing the library to the room: 60 s of no input covers
the window, one click anywhere clears it, nothing is typed. On by default
(same reasoning as the artwork blur resetting each launch), off in Settings ›
Security, and deliberately NOT sold as security. Its load-bearing detail is
`IdleBlur.swallows`: `NSEvent`'s local monitor is APP-wide, so eating the
click that uncovers the window would also eat the click that reaches the
Settings toggle — the feature would defend itself. A click in the covered
window is eaten, a click in any other window passes, a keystroke always
passes (eating one drops a character out of the focused field). Self-tested
on that relationship. Note the knock-on: everything hung off
`ContentView.onAppear` — including the `LibraryServer` auto-start — waits for
the PIN, so the remote viewers see nothing until someone unlocks the Mac app.
**This is a decision, not an oversight** (2026-08-02): starting the server at
launch would make the LAN token the only gate on remote reads, and the PIN is
meant to gate the library both locally and remotely. The cost is accepted —
after a reboot or relaunch the web and iOS viewers stay dark until someone
unlocks. Do not "fix" this without asking.

Output conventions (shared by app, zsh scripts, and Docker engine): rips →
`<project>/Scenes/`, imagery → `<project>/Screens/`, covers + `metadata.md`
at project root, sources in `Source/`; legacy `Exported/` and
`Exported Scenes/` are still read (done-marker + scene files). These are
derived from the project folder, NOT from a setting — `AppSettings.outputDirectory`
(Settings › "Output for dropped files", default `~/Downloads`) is read by
exactly one live path: `splitWithMarkers`, and only when the source video
isn't already inside a project's `Scenes/`/`Exported/`. Don't wire library
output back through it.
`SceneRename` retro-fits those old exports: the "Scene N" in a filename
joins to the IAFD breakdown, and the Scenes section's "Rename from IAFD"
previews every old→new before moving anything. `ProjectMetadataService` reads/writes `metadata.md` in the
organize-dvd-collection scraper's format — an existing file is never
rewritten, only appended to (IAFD section) if it lacks one. IAFD lookups in
the scene editor can be saved to the project and auto-load on editor open.

## Docker Engine (docker/)

The full rip + catalogue pipeline containerized (Debian + HandBrakeCLI +
compiled libdvdcss + ffmpeg): `entrypoint queue` finds pending discs, rips
with the same preset/flags as the app, catalogues (contact sheets via ffmpeg
drawtext, chapter-fade scene splits, menu grabs via 7z ISO extraction —
no mount). See docker/README.md; designed to run on the Synology NAS.

## Five Pipelines

0. **Chapter-group MKV rip** (`runChapterRip` → `MakeMKVService`): the chapter picker's flow. One lossless `makemkvcon` pass over the title (decrypt + remux, disc-read bound) into a local temp MKV, then every scene group is cut out with `ffmpeg -c copy` (chapters rebased via FFMETADATA) into `Scenes/` as `{base} - {res}p.mkv`. One job per session — the disc is read once regardless of group count. makemkvcon title ids ≠ HandBrake indexes; matched by duration + chapter count. Boundaries pre-suggested from chapter names (`Sc_NN`, or `1-bj`-style leading numbers); names render in the picker chips. MP4 conversion happens in-app afterwards — see pipeline 4.
1. **DVD Conversion** (`runHandBrakePipeline`): "Rip All Titles" — HandBrakeCLI scans the original (CSS-encrypted) ISO directly — no mount, no decrypted intermediates — then encodes every title with the user's imported HandBrake preset (`handbrake/UserPresets.json`, preset "DVD TO MP4 final") including DVD chapter markers in the output MP4s. The old ffmpeg pipeline (`runPipeline`: mount → lsdvd → scene detect → QTGMC encode) is kept as unused legacy code until the HandBrake flow is proven. Opening a ripped MP4 in the Scene Marker Editor auto-seeds markers from its embedded chapters (delete markers to merge chapters into one export range).
2. **Manual Scene Split** (`splitWithMarkers`): User marks scenes in video player → optionally fetches IAFD metadata → splits with `ffmpeg -c copy`. This is the primary flow for video files.
3. **Auto Scene Split** (`runSceneSplit`): Legacy — Probe video → Detect scenes (blackdetect + silencedetect) → Split with `ffmpeg -c copy`. Kept as fallback but not the default anymore.
4. **MP4 encode** (`runMP4Encode` → `HandBrakeService`): the last leg, run **on this Mac**. One job per master: `Source/MKV/<scene>.mkv` → `Scenes/<scene>.mp4` with the same imported preset the disc rips use (HandBrake treats a plain file as title 1, so there is no second encoder config). Writes `.part.<name>.mp4` and moves it into place only after a size check, so an interrupted encode is never mistaken for a finished scene. The backlog is DERIVED, recomputed from disk every time — it is not a list
with removable items, so "clear it" can only mean "stop counting these".
`.no-encode` in a project folder does that: `awaitingExport` skips it, and the
marker lives with the FOLDER so it survives a rescan, a cache wipe and being
seen from another machine. Nothing is deleted; the masters stay.
`MP4EncodeService.pending` decides what still owes an MP4 — masters and finished copies live in different folders, so "is it done?" is answered by name, not by a sibling file. Off by default after a rip (`AppSettings.autoEncodeMP4`); "Encode All" in the queue panel grinds the whole library backlog one at a time.

Video files dropped onto the app open the **Scene Marker Editor** (pipeline 2). ISO files and VIDEO_TS directories route to pipeline 1.

## Metadata Plugins (the scraper engine)

The app ships EMPTY: the binary carries `ScraperEngine` and zero site
knowledge. Every site it can read — search, movie pages, person pages,
artwork, browser behavior — is a declarative definition file (JSON, or a
Stash CommunityScrapers YAML read as downloaded) that installs from a plugins
repo. No executable plugins: a definition is selectors and regexes, so a bad
one can misparse a page but can't run code, which is what makes installing
from the internet acceptable.

- `ScraperEngine` loads definitions from App Support/DVDtoMP4/scrapers (the
  install folder) then `AppSettings.toolRoots` (dev checkout). The bundle is
  deliberately NOT a search path. Files that fail to load are surfaced with
  reasons in Settings, never swallowed.
- A definition carries: `movie` (title/year/studio/cast/scenes/fields/artwork
  xpaths), `search` (results-page xpaths, readiness markers, and
  queryTransforms — the measured search quirks like commas-removed and
  ampersand-spelled-out live as DATA), `person` (facts with absent-markers,
  credits, headshot), `browser` (visible-browser search URL, age-gate URL +
  reappear click selector, product-path regex, result-link selector), plus
  display identity (`icon`, `summary`, `missingNote`), `priority` (merge
  order), and `slug` (per-source filename, so `scraper-adm.md` on disk stays
  claimed). Parsing runs on the tidied DOM (XMLDocument), immune to the
  DataTables `sorting_1` decoration that broke string parsers via a real
  browser.
- Roles are CAPABILITIES, never names: the credits site is "can search and
  yields scenes" (`creditsDefinition`); the facts sites are everything else,
  iterated in priority order. `MetadataSite` is a struct over a definition —
  the chooser, its order, and the prominent button are all derived.
- `MetadataImport` is the ONE writer (the vendored python retired): per-source
  `Metadata/scraper-<slug>.md`, metadata.md's `## Sources` block
  (replace-not-append, idempotent), the credits section via `saveCredits`
  (append-only — an existing metadata.md is never rewritten), covers staged
  as `cover-front.incoming.*` beside one the user liked. Saved pages import
  as one batch (parse everything, then write) with the definition sniffed
  from the markup and the URL recovered from the canonical link.
- `ScraperPluginManager` + `PluginManagerView` (Settings › Metadata Plugins
  and the one-time welcome sheet): `AppSettings.pluginSource` accepts
  owner/repo or a github.com folder URL, listed via the contents API — the
  listing's git blob sha is the update check, no index file, no version
  keys. Definitions are validated BEFORE landing.
- Zero plugins DEGRADES, never blocks: Find Metadata's chooser becomes the
  install panel, Organize skips its metadata step with a Needs Attention
  reason, `MetadataFetcher` throws a clean noPlugin error, and the web
  viewer's relay returns the same message.
- Read-forever compatibility, deliberately kept: the legacy `## IAFD`
  heading constant (every existing metadata.md), the `iafdLink` JSON key and
  `Performer.iafd` coding key (the iOS viewer decodes field by field). Do
  not "clean up" these literals — they are on-disk/wire formats, not site
  knowledge.
- `BrowserSession` (persistent hidden WKWebView, challenge-tolerant, 2s
  pacing, 30-day `ScrapedPageCache`) probes readiness against the credits
  definition's own landing URL and syncs cookies for installed hosts only.
- Caveat: this Mac's Tailscale DNS null-routes the credits site (adult
  filter) — lookups need that unblocked.

## Automation & Library Cache

`AutomationServer` (localhost HTTP, off unless `DVDTOMP4_AUTOMATION_PORT` is
set) drives the ViewModel headlessly: /state /log /reload /scan /chapters
/chapter-rip /full-rip /organize /import-metadata /encode-mp4 — used to test the app
without the mouse. `DVDLibraryScanner` persists each library root's scan as
JSON in Application Support (`library-<sha16>.json`); launches load the
cache and a single top-level listing per root detects changes (full rescan
via the sidebar button). `AppSettings.libraryRoots` holds several
library folders (legacy single-root keys migrate on read).
## Where data lives (`LibraryStore`, `Vault`)

**Corrected 2026-08-05, and the correction matters more than the original.**
Moving the app's derived data to the NAS was right about durability and wrong
about physics — measured cold: a stat is ~4-5 ms over SMB and ~0.05 ms locally,
a listing ~13 ms, a whole project walked at once 15-316 ms. This app asks
thousands of tiny questions to draw one page (a face per cast member per
render, a chapter frame per chip while scrubbing), so a 100x per-operation gap
made it unusable. **Before adding any getter that touches the library, ask how
often a view body calls it.**

So the hot, derived data is LOCAL again — and since **2026-08-05 it is local
and ONLY in the vault**. `LibraryStore.fast(_:legacy:)` returns
`Vault.folder(name)` or nil, never the NAS and **never Application Support**.
The old fallback quietly made the whole feature optional: close the vault and
the app rebuilds in the clear everything you just encrypted.

`Vault` is an encrypted sparsebundle (`hdiutil`, AES-256, APFS, `-stdinpass`
so the passphrase is never in an argv `ps` can read): mounted it is an ordinary
fast local volume so every path in the app works untouched, unmounted it is one
opaque file. The load-bearing rule, pinned by self-test: **a closed vault
returns nil, never a path** — silently writing plaintext into
`/Volumes/DVD Vault` would encrypt nothing and look identical to success.

It holds everything the app derives plus its credentials: faces, chapter
frames, scene stills, scene frames, scraped pages, logs, **the library scan
cache** (542 KB naming 328 titles with their cast — one file, whole answer) and
`VaultSecrets` (the Stash API key and the remote-access token, which were
sitting in `~/Library/Preferences` in plaintext; neither is needed before
unlock, since Stash sync and `LibraryServer` both start from
`ContentView.onAppear`).

**The vault is the door, not a preference.** `VaultGateView` owns the window
before the PIN screen: passphrase once per launch, created on first run. The
PIN stays for ⌘⇧L inside the session while the vault is still mounted — the
strong thing once a day, the quick thing as often as you like. The knock-on is
the good kind: **the PIN no longer protects anything, so its weakness stopped
mattering.** There is deliberately no "Lock Vault" button; closing it under a
running app leaves every derived path nil, which reads as the app breaking
rather than locking. It closes on quit.

`VaultMigration` moves what is already in the clear: Settings › Security lists
it with counts and bytes, then copy → verify by count AND bytes → delete.
Never `moveItem` (copy+delete internally — a failure halfway leaves you having
deleted the only copy), and never a delete before the verify holds. The sweep
is **exhaustive by construction** — every entry under the app's Application
Support folder moves, unrecognised ones into `Adopted/` — so a store added next
year is covered without anyone updating a list. Chapter frames keep their old
hashed layout inside the vault, because `sha16(path#title)` cannot be remapped
onto the disc-name scheme without every source path.

`Vault.isMounted` caches its answer for **one second**. Every derived path
resolves through `folder(_:)` and `PerformerStore.headshotURL` asks once per
cast member per render. A permanent memo was rejected: it would go on handing
out `/Volumes/DVD Vault/…` after an external eject, and the writes would land
in an ordinary folder of that name, in the clear, looking exactly like success.

The threat model is written down in `docs/adr/0002-encrypted-vault.md` and is
worth reading before changing any of this: a thief logged in as you, stopped by
the PIN, who goes looking in Application Support instead and must find nothing.
It covers this Mac only — it cannot make the library private while the films
sit on the NAS under descriptive names, and **a saved SMB credential for the
library share is a bigger hole than anything the vault closes.**

`ProjectSnapshot` is the other half: one batched walk per project on open, and
every `exists`/`size` afterwards is a dictionary lookup. No snapshot means
"don't know", never "no" — callers fall back to the filesystem, so a stale
cache can only fail to be fast, never hide a file. Job completion drops it.

Per-film data still lives WITH the film and is not affected: `metadata.md`,
covers, `rip-choices.json`, `Metadata/scan-*.json`. Those are read once per
project, not once per frame — and keeping them there is **what makes losing the
vault survivable.** Stash puts everything in one database, so losing it loses
everything; here the same loss costs a folder re-read of ~10 s, not 328 disc
reads and not one hand-marked scene boundary. That asymmetry is the reason the
answer to "should the metadata move into the vault too?" is no.

### The original split (still true for per-film data)

The rule: if losing it would cost real work, it belongs beside the library it
describes. Application Support is only for what this machine can rebuild by
itself. Split by what the data is ABOUT — one film → `<project>/Metadata/…`
(`ProjectLayout`), the library → `<root>/_DVD Stash/…` (`LibraryStore`), this
Mac → Application Support (window state, scan cache, UserDefaults).

So `_DVD Stash/` holds `Performers/` (downloaded faces),
`Scraped Pages/` (IAFD movie pages, 30-day), `Logs/`, and
`favorite-performers.md` — real people's names, user data, deliberately not
in the repo, and Markdown because a person may want to edit it. The app
reads/writes it directly (right-click any cast member → Add to Favorites) and
passes its path to the Python writer as `PREFERRED_PERFORMERS_FILE`.
Chapter frames moved to `<project>/Metadata/Assets/chapters/`, adopted from
the old local cache one disc at a time, on the first look at that disc.

**Logs are the exception, and deliberately.** A log line comes from the middle
of a rip, from a view body, from an error path — it must never wait on a NAS.
They are written locally at full speed; `LogArchive` moves them after a minute
of silence. The LIVE file is copied, not moved: its FileHandle is open, a
cross-volume move is copy+delete, and the handle would go on writing into an
unlinked inode.

**Moving this data put the NAS in the render loop and froze the app.** Three
getters that were free against Application Support became blocking SMB calls
inside view bodies: `LibraryStore.folder()` ran `createDirectory` on every
read; `PerformerStore.headshotURL` stat'd per name; and
`ChapterThumbnailService.cached` is ~35 filesystem calls that `sceneThumb`
asks for once per scene card. All three now answer from memory and are
invalidated by the code that writes the files. Before adding a getter that
touches the library, ask how often a view body calls it.

## Key Patterns

- **@Observable** (not ObservableObject) — Swift 5.9 Observation framework
- **Services are plain classes**, not actors. FFmpegService uses `Process` with pipes.
- **Drop handling** is duplicated in ContentView and DropZoneView (both have `handleDrop`). Keep them in sync.
- **XcodeGen**: Run `xcodegen generate` from `DVDtoMP4/` after changing `project.yml`
- **Entitlements**: Sandboxed with `user-selected.read-write`, `bookmarks.app-scope`, and `network.client`
- **Concurrency**: Uses `async/await` and `Task { @MainActor in ... }` for UI updates
- **Stall detection**: 30-minute inactivity timeout cancels stuck jobs

## External Dependencies

| Binary/Plugin | Purpose | Install |
|---|---|---|
| makemkvcon | Lossless MKV chapter rips — decrypts + remuxes a whole title in minutes (found inside MakeMKV.app) | [MakeMKV.app](https://makemkv.com), free for DVDs |
| HandBrakeCLI | DVD rip engine — decrypts CSS ISOs on the fly (libdvdread + libdvdcss), encodes with imported preset, writes chapter markers | `brew install handbrake libdvdcss` |
| ffmpeg / ffprobe | Encoding, probing, chapter reading, `-c copy` exports | `brew install ffmpeg` |
| lsdvd | DVD title/chapter parsing | `brew install lsdvd` |
| vspipe | VapourSynth script runner | `brew install vapoursynth` |
| havsfunc (QTGMC) | Motion-compensated deinterlacing | `pip3 install havsfunc` |
| ffms2, mvtools, nnedi3 | VapourSynth plugins | `vsrepo install ffms2 mvtools nnedi3` |

FFmpeg is searched in: Bundle resources → `/opt/homebrew/bin` → `/usr/local/bin` → `/usr/bin`

## Build

```bash
cd DVDtoMP4
xcodegen generate   # generates DVDtoMP4.xcodeproj from project.yml
open DVDtoMP4.xcodeproj
# Build with Xcode (Cmd+B) or: xcodebuild -scheme DVDtoMP4
```

No full Xcode? `./build-clt.sh` builds `build/DVD Stash.app` with Command Line
Tools only (swiftc + ad-hoc codesign, unsandboxed, no asset catalog). This is
the build used on machines without Xcode installed.

## Scene Detection Algorithm

1. Run FFmpeg `blackdetect` filter (black frames >= 0.8s, pixel threshold 0.95)
2. Run FFmpeg `silencedetect` filter (-40dB threshold, >= 0.8s)
3. Find overlapping black + silence ranges → confirmed scene breaks
4. Fall back to black-only if no silence data
5. Discard scenes shorter than 60 seconds

## Coding Conventions

- No third-party Swift packages — everything uses system frameworks + command-line tools
- Settings are stored in `AppSettings.shared` (UserDefaults wrapper)
- Logging goes through `ConversionViewModel.log()` which writes to both in-memory and file
- Video file extensions accepted for scene split: mkv, mp4, avi, mpg, vob
- All file I/O uses URLs, not string paths
- Progress is reported as 0.0–1.0 Double values
- JPEGs this app writes go through `ImageOptimizer` at `quality` (0.6, medium).
  Its load-bearing rule is **never grow a file**: measured on this library, the
  canonical `cover-*.jpg` files are already ~200 KB and re-encoding them comes
  out 7–11% BIGGER, so the optimizer leaves every one alone. A `minSaving`
  floor stops the same file being re-encoded on every organize, which is
  generational loss with no bottom. Only `cover-*` files and the copy
  `useAsCover` makes are touched — the loose 6400px artwork scans at project
  roots are somebody's originals, and JPEG is a one-way door.
- Output filename format: `{title} ({year}) - {performer} - Scene N, {resolution}.{ext}` — deliberately NO fps: ffprobe reports an interlaced DVD as 29.97 (its frame rate) when the content is 60 fields/sec and bobs to 59.94, so real 60fps material got stamped "30fps". Cadence is measured by the idet probe and lives in metadata.md + the library pill, where it can be corrected; a filename can't be.

## Remote Viewers (web + iOS)

`LibraryServer` serves two clients from the same three routes, so there is one
contract to keep honest rather than two that drift.

### Web viewer (no install)

The viewer is a **dumb remote**: it decides nothing about the work. It names
one of the Mac's own steps and the Mac runs it exactly as its own button does,
then reports progress back through `/queue`. No layout rules, no naming, no
chapter logic live in the page, so the two surfaces cannot drift into doing
the same job differently.

Mutating routes (`/step`, `/metadata-search`, `/metadata-import`,
`/queue-clear`, `/job-cancel`, `/title-kind`) are **POST only** — a GET route fires from any
page's `<img src>`, so a drive-by page could start an organize — and gated on
`AppSettings.remoteControlEnabled` (default on; off makes the server read-only
again). Projects resolve by LOOKUP against the loaded library using the
`key` in the payload, never by building a path from the request, so there is
no traversal surface. Metadata is a relay: the **Mac** searches with the
browser session that gets past the challenge and returns candidates; the phone
only picks. Mirroring the real site into the phone isn't possible — those
pages refuse to be framed and the challenge would have to be solved there too.

`GET /` returns a single self-contained page — no build step, no assets, no
framework — that deliberately mirrors the macOS UI rather than inventing its
own: sidebar (search, sort by name/date added/date modified, collection
headings, blur-covers toggle, **DVDs / Performers** segment and a ⋯ for
Favourite Scenes) plus a detail pane with the cover column and dots,
performers, the **same pill row** as `ProjectDetailView` (source badge,
fps class, scan class, Film 24p, Exported / Needs MP4, Organized), Metadata,
Scene Breakdown and Scenes. Pills filter the library on click exactly as they
drive `viewModel.librarySearch`. `DVDProject.matches(term:)` is ported rule for
rule — class terms compare EXACTLY, never as blob substrings. Under 820 pt it
collapses to one pane at a time. Settings hands out one clickable/copyable link
with the token in it.

It is **light**, because the Mac is. DVD Stash uses SwiftUI's semantic colours
and this page's palette is one `:root` block naming the same things —
`--bg --panel --card --sunk --hover --line --fg --dim --sel --chip --img
--good --warn --bad`. Nothing else carries a raw hex except `#lightbox`,
which stays dark on purpose: a light frame around a picture is glare. A dark
variant would be a second block under `prefers-color-scheme`; deliberately not
added.

The **header is a grid**, not a flex row, because the three blocks want
different orders at the two widths and only one of them may exist in the DOM:
wide is poster-left / title-right / cast under the poster, narrow is poster,
**title**, then cast. That narrow order is `narrowHeader`'s, and so is the
shrunken poster — at 92% of a phone it was 480 pt of artwork before the name
of the film. The Mac's nine admin buttons fold behind **Manage (N)**, left
open when a banner is telling you to press one: its identity column shows them
as a 2x2 of tiles beside a poster, and a phone stacks them into a screenful.

The page has real routes: a title is `#<key>`, the list is no fragment, and
`popstate` applies whatever the URL says. Without them the browser's Back
button left the library entirely — the only "back" a phone user reaches for.
Titles are therefore linkable (the token stays in the query string). The
in-page back arrow calls `history.back()` only when the page itself pushed the
list behind it; open a title link cold and it pushes the list instead, or Back
would jump to whatever the phone was showing before.

The detail pane carries the Mac's sections **in the Mac's order** — banners,
Scenes (cards with a poster frame + favourite star), Scene Plan (what the
ripper decided), Scene Breakdown, Source, Metadata, Files — with **Starring**
in the header grid rather than the box run, because a cast describes the box
and not the work. The men are there, folded behind "Also Starring"; they used
to be filtered off this page entirely, which makes "is this the right disc"
unanswerable when the man is the name you remember.

A scene card's **star means both things it means on the Mac**: hearted, or
credited to a favourite performer. The derived half is answered by the SERVER
as a `favouriteVia` sibling key, not worked out in the page — the match is
delimited rather than `contains` ("Rin" must not match Marina), and
`FavoriteScenes.credits` is already that rule with a self-test on it. Two
copies of a matcher disagree the first time one of them is fixed. Both stars
draw identically, which is deliberate: a disc where every scene stars somebody
you starred should look like it, and only the tooltip says which way it got
there — because only the explicit one can be un-hearted.

Each title in **Source** carries its `TitleKind`, and — as in the Mac's ripper
— the pill IS the control that changes it (`POST /title-kind`, which goes
through `ChapterRipSession.titleKind`, the one setter that keeps the role and
category halves in step). The eleven kinds travel in the payload as `kinds`,
so adding one to the enum adds it to the phone; a payload without them draws
the label rather than an empty menu that would silently set nothing.
Note the Mac's own detail page is currently the odd one out here — see
backlog #17.

**Images** (`/images`, per project like `/titles` and `/plan` — a directory
listing per project is four seconds welded onto a 328-project library load) is
a **flow, never a grid**, and that is the Mac's decision rather than a
shortcut: `ImageGridView` was four columns of equal cells, and this library's
contact sheets are 1024 × 6214, so a cell gave one a quarter of the pane and
then cropped it to a letterbox — hogging the width AND throwing the picture
away. Every thumbnail is the same HEIGHT and as wide as its own shape makes it,
clamped at 16:9 (one panorama must not take the row) and at 24 px (a
true-to-shape sliver of that sheet is 15 px, too thin to aim at). Tiles carry
INDICES, not paths: `esc` does not escape an apostrophe, and a JSON array of
paths in an attribute breaks out of it on the first filename with one.

Which folders hold pictures is `ProjectLayout.isImagesFolder` — asked, never
reimplemented in the page. Two copies of that rule have already cost a bug (the
detail page derived its Images sections with one spelling and excluded them
from the file list with another, so a `Pics/` folder appeared nowhere at all);
the page would have been the third. It matches on `contains("screen")` rather
than `== "screens"` because `_screens` is a real folder in this library that
the exact test missed.

Tapping a scene opens the phone's **`SceneDetailsView`**: the picture, the
copies side by side (master / MP4 — switching between them is how you tell a
bad cut from a bad encode), the breakdown, and the heart. There is exactly ONE
playback path; the Files browser's videos come through the same sheet. Note
that `/scene-details` is addressed BY A FILE, so it deliberately has no
`hasDisc` — a scene it can be asked about has been cut by definition, and
unripped scenes are addressed by project + title + chapters instead.

The **Files** box browses the project one folder at
a time (lazy, like the Mac's — a whole-tree walk is an SMB stall); MP4s play
and images open in the lightbox. The **bell** shows `NoticeBuilder`'s Needs
Attention, but not the Mac's Recent half — Recent is one session's events on
one Mac, which on a phone that wasn't there reads as somebody else's history.
The **Scene Ripper** works remotely: chapter chips with their cached frames,
tap to toggle a scene start, Auto-Detect, Rip. Its session is built PER REQUEST
because `rip-choices.json` IS the state — the knock-on is that a ripper already
open on the Mac won't see a phone's change until it reopens, which beats two
writers racing one file. `/chapters` never GENERATES frames (a minute of disc
work is the wrong thing for a page-load to start); `hasThumb`/`thumbsReady` say
what exists.

Routes that serve files outside a library root — `/headshot`, `/thumb` — take
what the thing IS (a name; a project + title + chapter) and look it up, because
`/cover`'s resolver only hands back paths under a root. `/files` is the one
route where a client string becomes a filesystem location, and its guard is
pinned by the self-test (`..`, and the sibling-prefix trap where "Night Shift
3" must not admit "Night Shift 34"). `cast` stays an array of strings and new
facts arrive as SIBLING keys — the iOS viewer decodes this JSON field for
field and can't be updated in the same breath as the server.

Gotchas that cost real time here: build the `/library` payload in named pieces
or swiftc gives up with "unable to type-check this expression in reasonable
time"; hoist anything lock-guarded or main-queue-bound out of the 301-project
loop; and never rely on id-as-global in the page — `blur` resolves to
`window.blur()`, which threw and silently killed the rest of the script.

That last one is why `tools/check-web-page.js` exists. The page is 44 KB of JS
inside a Swift string with no build step, no bundler and no type checker, so
nothing about a broken page is visible from Swift — the app builds, the server
serves, the page is blank. The script extracts the script, parses it, checks
every `el()` id is produced somewhere and every `var(--x)` is defined, then
RENDERS every project through a DOM stub and asserts the sections are actually
there and in order. It also counts opening and closing tags: a dropped
`</div>` is one character, swallows the rest of the layout into the header,
and is invisible from Swift, from the console, and from the stub. Run it after
touching the page:

```bash
node tools/check-web-page.js            # built-in fixtures
node tools/check-web-page.js lib.json   # a real /library payload
```

**Assert on RENDERED OUTPUT, never on the source text.** A check of the form
`js.includes('renderSceneDetails')` proves that somebody typed the name; it
passes just as happily when the body throws. The driver calls the render
functions directly with fixture data — the shapes that branch, not the happy
one — and asserts on what came out. Both surfaces added on 2026-08-05 arrived
with ten such greps between them and no coverage at all.

Seeing the page is a separate problem, because the real server only runs when
the Mac app is unlocked — too much friction to iterate on a layout, and the
alternative is editing colours blind. `tools/preview-web-page.js` serves it
against fixtures, re-reading the Swift file per request:

```bash
node tools/preview-web-page.js          # http://127.0.0.1:8788/?token=preview
```

### iOS Viewer (DVDtoMP4Viewer/)

A second XcodeGen target: read-only SwiftUI client for iPhone/iPad that talks
to the Mac app's `LibraryServer` over the LAN. Four files, no shared code with
the macOS target on purpose — the Mac has already parsed `metadata.md`,
resolved the five disc layouts and picked the covers, so the phone renders
finished answers rather than growing a second parser that can drift.

- `LibraryClient.swift` — `RemoteProject`/`RemoteScene` mirror the `/library`
  JSON exactly; URL building percent-encodes everything after `?` (the server
  splits its query on `?`/`&`/`=`, so a scene named `Q&A = Fun.mp4` would
  otherwise be shredded into the wrong route). DEBUG self-test pins that.
- `LibraryViews.swift` — pairing form, cover grid, title page, `VideoPlayer`
  streaming `/video` (AVPlayer issues Range requests; the server answers 4 MB
  at a time, so nothing downloads up front).
- `Info.plist` — two keys or it fails silently: `NSAllowsLocalNetworking`
  (LibraryServer is plain HTTP; without the exception ATS blocks every request
  and it looks like the Mac is offline) and `NSLocalNetworkUsageDescription`
  (iOS 14+ gates LAN connections; omit the string and there is no prompt and
  no connection).

Only MP4s are advertised — AVPlayer can't play the MKV masters, so a project
with masters and no encode shows as "No MP4s yet" rather than a dead tap.

Pairing: Mac's Settings › Remote Library shows the IP + token; type both into
the phone once. The Mac must be awake, running, and **unlocked** (see the PIN
note above).
