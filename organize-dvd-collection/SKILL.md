---
name: organize-dvd-collection
description: Portable DVD collection organizer for Codex, Claude, or another agent. Safely organize DVD/adult-DVD folders on local or SMB/NAS volumes, detect nested disc containers, clean macOS sidecars, create performer/FPS metadata files, and enrich records from IAFD and Adult DVD Marketplace with confidence checks.
---

# Organize DVD Collection

Use this skill for a DVD title folder or a collection of DVD folders. It combines conservative file organization with metadata enrichment and preserves original media while making the layout predictable.

## Workflow

1. Inspect the selected folder before changing anything. Treat `@eaDir` as Synology-owned metadata and never move, rename, or delete it.
2. On SMB/NAS volumes, verify the mount before each write, pause briefly after directory changes, retry transient failures with backoff, and verify every move. Stop safely if the volume disappears.
3. Remove macOS-generated `._*` AppleDouble files and `.DS_Store` files recursively inside the selected title folder. Prune every `@eaDir` directory from cleanup. Do not delete unknown files automatically.
4. Keep covers at the title root. Put DVD/ISO source and source companions (`.iso`, `.img`, `.bin`, `.cue`, `.mds`, `.mdf`, `.vob`, `.ifo`, `.bup`, `.mp2`, `.nfo`, and DVD-decryption logs) under `Source/`. Put exported video in `Scenes/` and thumbnails/screens in `Screens/`.
5. Before treating a title folder as flat, inspect its immediate child folders. A child named `Disc 1`, `DVD 2`, `Volume 3`, `Part 1`, or a numbered folder that contains ISO/VIDEO_TS/source files is a disc container. Preserve that folder and organize inside it as `Disc 1/Source`, `Disc 1/Scenes`, and `Disc 1/Screens`. Keep title-level covers and title metadata at the root. Never descend into `@eaDir`.
6. For multi-release series, use the release name supplied by the user or folder convention. Do not invent `Disc` labels for releases that are actually numbered years or volumes. A preferred pattern is `Title - 01`, `Title - 02`, etc.; use `Title (YYYY)` when a verified year is available.
7. Parse metadata after the title separator ` - `. Multiple fields are allowed: `Title - Performer - 60fps` becomes `Performer, 60fps.txt`. Do not create metadata files for numeric-only suffixes such as `Title - 01`.
8. Write a root-level `metadata.md` when online or local metadata is available. Use both IAFD and Adult DVD Marketplace for the same title when possible. Preserve source names, retrieval date, match confidence, and fields that are not confirmed. External links are optional and should be omitted unless requested. Never overwrite an existing `metadata.md` without comparing and asking first.
9. For repeatable non-AI extraction, place saved source pages in `Metadata Sources/` inside the title folder. Keep the browser-created companion folders beside their saved pages. The Finder Quick Action parses IAFD and Adult DVD Marketplace HTML with fixed selectors, imports source fields and scene data, copies available artwork as `cover-front.*` and `cover-back.*`, and leaves an existing `metadata.md` unchanged. The macOS app performs live Adult DVD Marketplace searches in an ephemeral, off-screen WebKit view. It shows only the age/disclaimer page when manual confirmation is required, suppresses images on that page, then hides the view while lookup continues.

## Online metadata

Use the source-specific rules in [references/metadata.md](references/metadata.md). Browse read-only, use page structure and text rather than screenshots, and do not submit credentials or upload private collection data. Search by normalized title, year, studio, and known performers; require agreement from at least two strong signals before applying a match automatically.

For a strong match such as `Barnaby And The Beauties 9`, combine IAFD’s year, performers, and scene information with Adult DVD Marketplace’s product metadata, cast, and front/back cover art.

When sources disagree, keep both values with provenance rather than silently choosing one. Ask for confirmation when there are multiple plausible releases, a title is generic, or performer/year/studio evidence conflicts.

Use [scripts/metadata-scraper.py](scripts/metadata-scraper.py) for saved-page extraction. The macOS app uses [scripts/fetch-marketplace-page.applescript](scripts/fetch-marketplace-page.applescript) only for its deterministic Adult DVD Marketplace live lookup. Neither tool calls an LLM, logs in, submits confirmation forms, or bypasses age/disclaimer gates.

## Safety rules

- Never overwrite, delete, or merge original media automatically.
- Existing destination files are collisions: leave them untouched and report them.
- Unknown extensions remain in place until classified.
- Recursively inspect only one level of child disc containers unless the user asks for deeper traversal; do not flatten or merge disc containers.
- A cleanup pass may remove only `._*` and `.DS_Store` files outside `@eaDir`.
