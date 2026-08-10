# DVD Stash — Universal App Plan

**Goal:** one DVD Stash that installs on macOS, Windows, and Linux. One
React UI, one headless core, thin per-OS shells. This repo (forked from
`dvd-to-mp4` with full history) is where that happens; the Swift app stays
in-tree as the working reference implementation until the universal app
reaches parity.

## The architecture in one paragraph

Three layers. A **TypeScript core** — a local HTTP server that owns the
library scan, the metadata engine, the pipelines, and the plugin manager —
speaking the SAME JSON contracts the Mac app's `LibraryServer` serves today.
A **React UI** that renders those contracts, grown out of the existing
embedded web viewer (which is already a complete, tested spec of the
product's surfaces). A **shell** per OS (Electron first) that packages the
two and provides file dialogs, the Dock/tray, file associations, and a real
Chromium session for challenge-gated scraping. Every heavy operation is
already an external cross-platform CLI — HandBrakeCLI, ffmpeg/ffprobe,
makemkvcon, lsdvd — so the core orchestrates processes; it does not
reimplement video.

## Why these choices

- **TypeScript core.** The contracts are JSON, the scraper definitions are
  JSON, the plugin manager speaks the GitHub contents API, and the UI is
  React — one language end to end. The compute-heavy work lives in external
  CLIs on every platform, so the core's job is orchestration, parsing, and
  file bookkeeping, which Node does fine. (Measured in the Swift app: the
  hot paths that mattered were disk stats over SMB, not CPU.)
- **The core is an HTTP server, not a library.** That is what makes the
  remote viewers — the phone, the browser — keep working identically, and
  what lets the shell be swapped (Electron → Tauri, or no shell at all on a
  NAS) without touching the product. The Mac app already proved this shape.
- **Electron first, Tauri later if size matters.** Electron embeds the Node
  core in-process, gives a real Chromium `BrowserWindow` for the hidden
  scraping session (better at challenge walls than WKWebView ever was), and
  has mature packaging on all three OSes. The core stays shell-agnostic, so
  a Tauri sidecar build remains open.
- **The existing web viewer is the migration secret.** It is a React-less
  rendering of every surface: sidebar, detail pane, pill row, Scene Ripper,
  Files, Images flow, scene cards, favourites. `tools/check-web-page.js`
  holds fixtures and rendered-output assertions for all of it. Porting that
  page to React against the SAME routes means the React UI can be built and
  verified against the **running Mac app as the reference backend**, then
  the TS core replaces the Mac route by route behind an unchanged UI.

## What ports for free

| Asset | Why it's free |
|---|---|
| `scrapers/*.json`, the plugins repo, plugin-manager semantics | Pure data + a contents-API client; the engine is ~300 lines to port |
| `handbrake/UserPresets.json` + all CLI flags | HandBrakeCLI is identical on every OS |
| `metadata.md` / `scraper-*.md` / `rip-choices.json` formats | Files with documented shapes; the parsers port, the data never changes |
| The `/library` `/titles` `/plan` `/images` `/chapters` … contracts | Already JSON, already versioned by the sibling-keys rule |
| `tools/check-web-page.js` fixtures | Become the cross-implementation contract suite |
| `docker/` engine | Already the whole rip+catalogue pipeline on Linux |
| Naming conventions, scene rules, the fade-in model, TitleKind | Domain knowledge in docs and small pure functions |

## The hard parts, named honestly

1. **Chapter thumbnails from IFO byte offsets.** `ChapterThumbnailService`
   reads exact cell sectors from the IFO because ffmpeg timestamp seeks are
   unusable on VOBs. The math is documented and pure; porting it is careful
   work, not research. Same for the idet cadence probe.
2. **Disc access without mounting.** Already solved in principle: HandBrake
   and makemkvcon read ISOs directly, menu grabs use 7z extraction (the
   docker engine does this today). No `hdiutil` equivalents needed.
3. **Embedded playback.** Phase it: MP4s stream over the core's existing
   Range-request route into `<video>` on day one. MKV masters and ISO menu
   navigation (libdvdnav) need libmpv embedding — schedule it late, ship
   "Open in mpv/VLC" handoff first. The disc-menu experience is the single
   hardest feature; it is optional for a long time.
4. **The vault.** `hdiutil` sparsebundles are macOS-only. v1: the core
   stores derived data in a plain per-machine "Stash Data" folder, and the
   **portable export/import** just built into the Mac app defines the UX
   (one verified artefact, carried between machines). At-rest encryption
   becomes per-OS guidance first (FileVault/BitLocker/LUKS), app-level
   encryption a follow-up. Do not block the port on reinventing hdiutil.
5. **Windows filenames.** The naming convention includes characters Windows
   refuses (`: ? "`). The namer sanitises per-OS, and the library scanner
   must treat the sanitised and unsanitised names as the same scene.

## Phases

Each phase leaves something shippable, and the Swift app keeps working
throughout — it is the reference until the day it isn't needed.

- **0. Fork + skeleton** *(this commit)* — repo `dvd-stash`, monorepo
  layout (`packages/core`, `packages/ui`, `packages/contracts`,
  `packages/shell`), the Swift app remaining at its current paths.
- **1. Contract suite** — extract the route contracts + fixtures from
  `LibraryServer` and `check-web-page.js` into `packages/contracts`; a test
  runner any backend implementation must pass. *Small.*
- **2. React UI at parity** — port the embedded page to React against the
  Mac app's live server; parity with today's web viewer, then desktop-grade
  interactions (keyboard, drag-drop, lightbox, the Ripper). *Large.*
- **3. Core: read paths** — library scan (all five disc layouts +
  collections), metadata.md parsing, scan records, the read-only routes.
  Swap the Mac backend out route by route; the contract suite arbitrates.
  *Large.*
- **4. Core: pipelines** — chapter-group rip (makemkvcon), MP4 encode
  (HandBrakeCLI), chapter thumbnails (IFO offsets), scene split, organize.
  The docker engine is the crib sheet. Heaviest platform QA. *Largest.*
- **5. Metadata engine + plugins** — port ScraperEngine (XPath over parsed
  HTML), MetadataImport, the plugin manager; hidden Chromium session for
  challenge walls. Definitions install unchanged from the plugins repo.
  *Medium.*
- **6. Shells + packaging** — Electron builds, installers, file
  associations, single-instance, tray/Dock, auto-update story. *Medium.*
- **7. Migration + retirement** — importer for the Mac app's data (vault
  contents → Stash Data, settings, favourites); the Swift app becomes the
  macOS legacy build until the Electron build outgrows it. *Small.*

## Open questions (decide when the phase arrives, not now)

- Tauri vs staying Electron once size/startup numbers are real.
- Whether the NAS/docker deployment becomes a first-class headless target
  of the same core (it should — the core being a server makes it nearly
  free, and it fulfils the original "docker installable anywhere" instinct).
- libmpv embedding approach per shell.
- App-level vault encryption (age/libsodium archive) vs per-OS volumes.
