# Project data lives with the project, not with the app

Everything the app learns about a title — disc scans, scene choices, scraper
returns, generated thumbnails — is written into a visible `Metadata/` folder
inside that title's project folder on the NAS, rather than into a database or
cache belonging to the installation. The local index in Application Support is
kept, but demoted: it is a disposable accelerator rebuilt by reading the
projects, never a source of truth.

We chose this because the collection outlives any one machine. A disc's titles
and chapters never change, so scanning one should be a permanent fact about
that disc — but today it is a fact about *this Mac*, and a reinstall, a cache
wipe, or a second machine costs hundreds of disc reads to relearn. Moving a
project into a collection folder must not lose its history either: the data
belongs to the folder, not to a path stored somewhere else.

## Considered options

- **Local database, as now.** Fastest, and wrong: the scan is the only copy, so
  the knowledge dies with the install and cannot be shared or inherited.
- **NAS only, no local index.** Fully portable but pays SMB latency on every
  read, including startup across the whole library (~300 projects in 2026-07).
- **NAS truth + disposable local index (chosen).** Portable and fast. Losing the
  index costs file reads, not disc reads — which was the actual pain.

## Consequences

- Opening a project reads ~36 small files over SMB. Measured budget: well under
  the ~1s the user accepted; a cold full-library read is ~10s, once.
- Machine-written structured data is JSON, human-readable material is Markdown,
  decided by one test: *would you fix this in a text editor, or by clicking
  something in the app?* Scans and scene choices are JSON; film facts and
  scraper returns are Markdown.
- New per-project files may be added to `Metadata/` freely as processes need
  them. Readers must therefore ignore files they do not recognise, and the
  organize script must not sweep them.
- `metadata.md` moves into `Metadata/` as well, so the folder name is honest and
  the app has exactly one place to look. Three vendored consumers hardcode the
  old root path and must be updated: `organize-dvd.zsh` (lines 238, 269),
  `metadata-scraper.py` (line 349) and the Docker engine's documented layout.
  Readers accept both locations, as they already do for five different disc
  layouts, so existing projects keep working un-migrated.
- Cover art stays at the project root — it is looked at, not processed.
- A Scan is keyed by the Disc's IDENTITY, not its path: the ISO9660 volume
  label (a 2 KB read at a fixed offset) plus exact byte size. Not the current
  `mtime-size` stamp, because mtime changes when a file is copied, so restoring
  a backup or moving to a new NAS silently invalidates every Scan. Not a full
  MD5 either — hashing 4-8 GB over SMB would make *verifying* a Scan as
  expensive as taking one. Identity-keying is what makes "scan once, ever"
  survive reorganising, renaming and migration.

## Amendment — 2026-08-05

The "disposable local index" this ADR demotes now lives inside the encrypted
vault rather than in Application Support (ADR 0002), and there is no plaintext
fallback: no vault, no index.

Nothing about the decision above changes, and the reason is worth stating,
because it is what makes ADR 0002 affordable. The index is still disposable and
the truth is still with the film — so a lost vault costs a folder re-read of
about ten seconds, not the hundreds of disc reads this ADR was written to
prevent, and not one hand-marked scene boundary. Had per-film data been moved
into the vault as well, losing it would have meant losing exactly what this ADR
exists to protect.
