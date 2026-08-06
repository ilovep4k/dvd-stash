# Build plan — steps 2-7 of the scene-first pipeline
> **Historical.** A design document from its date above, kept as a record of
> what was intended and why. Numbers and file layouts in it describe the
> project as it was then, not as it is now. `AGENTS.md` and `CLAUDE.md` are
> the current truth.


Decisions live in `CONTEXT.md` (vocabulary) and `docs/adr/0001`, `docs/adr/0002`
(the why). This is only the order of work and how each step is proved.

**Step 1 is done** (commit `b0ab446`): `ProjectLayout` + `DiscIdentity`,
metadata.md reading both locations and writing to the new one. Verified against
synthetic folders; nothing on the NAS touched.

---

## Step 2 — Roles on Titles

Replaces the invisible `minTitleDuration` filter with a visible, per-Title,
overridable Role. Nothing is ever skipped without saying so.

**Model** — `TitleRole { feature, extra, junk }` plus a `reason` string, stored
per Title in the disc's scan record. Proposal rules, in order:

1. Longest Title → `feature`.
2. Duration below the threshold (30 s default) → `junk`, reason "under 30s".
3. Chapter count wildly disproportionate to duration (e.g. 41 chapters in 243 s,
   as on *Harbour Lights 6* disc one) → `junk`, reason "phantom playlist".
4. Everything else → `extra`.

**Persistence** — `Metadata/scan-<disc>.json`, beside the Scan it annotates. A
user override is sticky and never re-proposed over.

**UI** — a Role column in the disc's Title list (`ProjectDetailView` Source
section and the picker's title dropdown), one click to change. Web `/titles`
payload gains `role` + `reason`; the page renders the same column.

**Proof** — DEBUG self-test pinning the proposal rules against the two real
discs already measured (*Garden Party 4*: 3 titles; *Harbour Lights 6* disc one:
5 titles including the 243 s/41-chapter phantom). Then eyeball one real disc.

## Step 3 — Masters, and migrate-on-organize

**Layout** — `Source/<disc name>/` holds the Original and `MKV/`. The disc name
comes from the Original's own filename (`HARBOUR_LIGHTS_06_DISC_ONE`), never a
generic `Disc 1`.

**Rip** — one `makemkvcon` pass per Disc covering every non-Junk Title. Masters
land in `Source/<disc>/MKV/`. This is the only time the Disc is read.

**Migration** — happens ONLY inside Organize, never on scan, never in the
background. Organize moves the Original into `Source/<disc>/`. Because Scans are
identity-keyed (step 1), the move does not invalidate them — that ordering is
the whole reason identity came first.

**Proof** — organize one real multi-disc project; assert the Scan still matches
after the Original moves (no rescan in the log), and that both discs get their
own folder.

## Step 4 — Scene Details

A pane, not a modal — it is deep-linkable and shares the workspace slot with the
Scene Ripper. The Ripper *defines* Scenes; this *views* one.

**Content** — small cover + DVD title (orientation when deep-linked), scene
title (`{Performer} - {Title} - Scene N`), cast, the Chapter span (many Scenes
are 6+ chapters), player, favourite toggle, queue-export, contact sheet.

**Player** — Deliverable when it exists; otherwise a bounded range of the
Master, labelled so the two are never confused. `VLCEmbeddedPlayer` already
exposes seek/length/play/pause; add: seek to in-point on open, poll position,
stop at out-point. No new engine.

**Favourite** — a field on the Scene in `Metadata/scenes.json`. Travels with the
folder; the library-wide favourites view reads the disposable index.

**Contact sheet** — `Screens/`, matching what `catalog.sh` already produces.

**Proof** — open a Scene with no Deliverable and confirm bounded playback starts
and stops at the right chapters; open one with a Deliverable and confirm it
plays the MP4 and says so.

## Step 5 — Notification bell

Two sections, because events and conditions behave differently and mixing them
is how these panels rot.

- **Recent** — events, from each project's `eventlog.txt`, ordered by last
  event, no expiry. Dismissible. Rows deep-link to the project.
- **Needs Attention** — conditions derived live, NOT dismissible: no scene
  breakdown, ripped but no MP4, disc never scanned, Scenes renameable from a new
  breakdown, organize never run. A row leaves only when the thing is fixed.

Badge = unread events + open conditions. The 7 existing OS notifications gain a
payload so clicking one from Notification Center lands in the project — today
their identifier is a bare UUID and clicking does nothing.

**Cost control** — the local index caches each project's last-event line, so
drawing the panel does not read 300 `eventlog.txt` files over SMB.

## Step 6 — Scraper session as state

**State** — `unknown / ready / challenged`, checked once before a batch rather
than rediscovered per lookup (which is what turns one expired session into
"IAFD is broken" across organize, picker and web at once).

**Degrade, do not block** — a challenged session does not pause work. Boundaries,
thumbnails and cuts all proceed; only performer names are missing, and Scenes
deliver as `{Title} ({Year}) - Scene N`, renameable later on offer.

**Readiness predicate** — `fetchHTML(until:)`. A search waits for result rows OR
a definitive empty marker; a movie page waits for its `<h1>`. Keeps the 25 s
ceiling and the challenge check. This is what makes "challenged", "still
loading" and "genuinely absent" three different answers instead of one.

**Parser** — the current selector wants `id="titleresult"`, which was absent from
the one results page captured. That page was a search that genuinely returned
nothing, so the selector is unproven either way. FIX AGAINST REAL MARKUP: needs
one cleared session and a search known to return exactly one hit.

**Keep warm** — touch the site on a schedule so the clearance cookie does not
lapse from disuse, which is most of what is actually hit.

## Step 7 — Recycle Bin

`<libraryRoot>/.recycle/` — same volume, so binning a 4 GB Master is a rename,
not a network copy. A manifest records what came from where and when.

**Rule** — refuse to bin a Master while any of its Scenes lacks a Deliverable,
or Scenes become both unwatchable and unrenderable.

Manual restore and empty; automatic purge at 30 days.

## Also

Three vendored consumers hardcode `metadata.md` at the project root and must
learn the new location while still reading the old:
`organize-dvd.zsh` (238, 269), `metadata-scraper.py` (349), `docker/README.md`.

## Needs the library mounted

Steps 3 and 7 write to project folders. Steps 2, 4, 5 can be built dry and
verified against one project. Step 6 needs one human-cleared IAFD session before
the parser can be fixed against real markup.
