# DVDtoMP4 engine in Docker

The complete rip + catalogue pipeline — HandBrakeCLI (with libdvdcss for CSS
ISOs), ffmpeg cataloguing, contact sheets, chapter-fade scene splits, menu
grabs, photo extraction — in one image that runs anywhere Docker runs,
including a Synology NAS. Same preset, same output layout, same filenames as
the macOS app, so the two are interchangeable on one library.

Output follows the organize-dvd-collection convention: rips land in the
project's `Scenes/`, imagery (contact sheets, menus, photos) in `Screens/`,
covers and `metadata.md` stay at the project root, and an ISO inside `Source/`
resolves to its parent project folder. Legacy `Exported/` folders are still
read and respected as done-markers.

## Build

```bash
docker build -f docker/Dockerfile -t dvdtomp4 .
```

## Run

Mount the library root (one subfolder per disc) at `/library`:

```bash
# Rip + catalogue everything that has no Exported/ output yet (idempotent):
docker run --rm -v /volume1/DVD/DVDISO:/library dvdtomp4

# Dry run — list pending discs only:
docker run --rm -v /volume1/DVD/DVDISO:/library dvdtomp4 queue -n

# One disc:
docker run --rm -v /volume1/DVD/DVDISO:/library dvdtomp4 rip "/library/Some Disc/disc.iso"

# Re-catalogue (fills gaps; -f regenerates):
docker run --rm -v /volume1/DVD/DVDISO:/library dvdtomp4 catalog "/library/Some Disc"

# One-off tools:
docker run --rm -v /volume1/DVD/DVDISO:/library dvdtomp4 sheet "/library/Some Disc/Exported/Title.mp4"
docker run --rm -v /volume1/DVD/DVDISO:/library dvdtomp4 scene-starts "/library/Some Disc/Exported/Title.mp4"
```

Or use the compose file at the repo root (`docker compose run --rm dvdtomp4`).

## Settings

Env vars (defaults in the Dockerfile) mirror the app's settings:

| Var | Default | Meaning |
|---|---|---|
| `PRESET_NAME` | `DVD TO MP4 final` | HandBrake preset (from `handbrake/UserPresets.json`, baked into the image) |
| `MIN_TITLE_SECONDS` | `30` | Skip titles shorter than this |
| `FAST_DEINTERLACE` | `1` | bwdif bob (≈10x faster); `0` = preset's eedi2bob |
| `CATALOGUE_CONTACT_SHEETS` / `_SCENES` / `_PHOTOS` / `_MENUS` / `_MENU_VIDEO` | `1` | Stage toggles |
| `CATALOGUE_MENU_SECONDS` | `12` | Length of menu video clips |

## Synology notes (DS920+ / any Intel model)

- Install **Container Manager** from Package Center (needs an Intel model —
  DS920+/DS218+ qualify; ARM models like the 218play have no Docker support).
- Easiest start: put the repo on the NAS and create a Container Manager
  **Project** pointing at it — the repo's `docker-compose.yml` builds the
  image and runs the queue once.
- The NAS is x86-64, so the image must be **linux/amd64**. Either build on
  the NAS itself (SSH: `git clone … && docker build -f docker/Dockerfile -t
  dvdtomp4 .`), or build on the Mac with
  `docker build --platform linux/amd64 -f docker/Dockerfile -t dvdtomp4 .`
  and ship it over: `docker save dvdtomp4 | ssh nas docker load`.
- Schedule `docker run --rm -v /volume1/DVD/DVDISO:/library dvdtomp4` as a
  Task Scheduler job (root user, "Run command") — the queue is idempotent,
  so re-runs only pick up new discs. Encodes run at `nice -n 15`, so the NAS
  stays responsive.
- Set expectations: a Celeron J3355 encodes a full DVD title in hours, not
  minutes. The nightly queue model absorbs that — each run finishes what it
  can and the next run continues.
- Changed the preset in the app? Rebuild the image (the preset is baked in at
  build time), or override at run time with
  `-v $PWD/handbrake/UserPresets.json:/app/handbrake/UserPresets.json:ro`.

## macOS-specific pieces and their replacements

| macOS | Container |
|---|---|
| AppKit `contactsheet` tool | `contactsheet` (ffmpeg `drawtext` — Linux ffmpeg has it) |
| `hdiutil attach` for menu grabs | `7z` extracts `VTS_*_0.VOB` straight from the ISO, no mount |
| `defaults` (UserDefaults) | env vars |
| `open -a` app queueing | `queue` loop runs `rip` + `catalog` directly |
