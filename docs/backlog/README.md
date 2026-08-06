# Backlog

The open questions and defects. Numbers are stable identifiers, not an
order — they came from the issue tracker this project used before it went
local-only, and gaps are items that were closed.

Done items are struck through with the commit that closed them rather than
deleted, because "we already tried that" is worth knowing.


## 3. ~~Organize on an already-organized project should ask what to re-do~~ — DONE

Built: `OrganizeRerunSheet` + `OrganizePlan`, in the 1.0 root commit.
Original report follows.

Re-running Organize on a project that is already organized runs the whole pipeline, including a disc scan that is usually not wanted.

When `project.isOrganized` is true, Organize should present a picker of the individual steps instead of running everything:
- Re-sync metadata (re-scrape and refresh metadata.md / artwork)
- Re-generate scenes — explicitly destructive, loses the existing scene plan, so it needs a confirm
- Scan disc (off by default on a re-run; usually not needed)
- Tidy folder / move files into layout

Pipeline is `organizePipeline` in DVDtoMP4/DVDtoMP4/ViewModels/ConversionViewModel.swift:2214 — the steps are already separate phases (.tidy, .scan, .metadata) with their own guards (`needsScan`, `needsMetadata`), so this is mostly about letting the user override those guards rather than restructuring.

The one-shot Organize behaviour must stay for a NOT-yet-organized project — that button is the hands-free path and should not start asking questions.


## 4. Right-click an image → Set as scene thumbnail

The Files browser context menu offers Use as Front Cover / Use as Back Cover (DVDtoMP4/DVDtoMP4/Views/ProjectFilesBrowser.swift:120), but there is no way to set a scene's thumbnail the same way.

Add a 'Set as Scene Thumbnail' action. Existing pieces: `SceneCoverStore` already stores per-scene cover choices, and `viewModel.useAsCover` (ConversionViewModel.swift:371) is the model to follow — copy to a canonical name, strip AppleDouble, run ImageOptimizer, invalidate the thumb cache, refresh.

Needs a way to say WHICH scene when the right-clicked image is not already inside a scene's folder.


## 5. Scene player modal: in/out points are not constrained to chapter boundaries

Question raised: on the scene player modal, in/out points do not appear to be limited to chapter boundaries. Establish whether that is a deliberate limitation or a gap.

Investigate first — a grep for inPoint/outPoint/markerIn/markerOut and for snap/clamp logic in SceneMarkerEditorView and MarkerTimelineView all returned nothing, so the naming is different from what was assumed and the actual mechanism has not been found yet. Find the real in/out implementation before proposing a fix.

Worth distinguishing: the chapter-group rip (pipeline 0) cuts on chapter boundaries by construction, whereas the marker editor (pipeline 2) is free-position by design. If the modal in question is the marker editor, free positioning may be correct and the answer is 'not a limitation'. Confirm which surface is meant.


## 6. Favourite a DVD, and filter by it

Scenes can be favourited and performers can be starred, but a whole DVD/project cannot.

Add a favourite toggle on a project, and include it in the library filter alongside the existing All / Organized / Unorganized (`LibraryFilter` in ConversionViewModel.libraryProjects, ConversionViewModel.swift:192).

Storage: follow the rule in CLAUDE.md — if losing it costs real work it belongs beside the library, so a favourites list under `_DVD Stash/` (like favorite-performers.md) rather than UserDefaults. Should be searchable through `DVDProject.matches(term:)` so a pill/term drives it like the other filters, and must be ported to the web viewer's sidebar filter too.


## 7. Web viewer parity sweep — add every feature it is missing

Audit the web viewer (LibraryServer.swift's embedded page) against the macOS UI and close the gaps.

Known outstanding from the task list: task #61 'port the new detail pane to the web viewer'. Everything added since then also needs checking, including the derived favourite heart on scene cards (just added to the Mac in commit e06db4e), the Kind/TitleKind list, and whatever lands from the other open issues.

**Phase 4 closed two of those (2026-08-06):**

- **Derived favourite star on scene cards.** The page showed a star only for an
  explicitly hearted scene; the Mac shows one for a scene credited to a
  favourite performer too. Answered server-side as a `favouriteVia` sibling
  key, because the match is delimited (`Rin` must not match Marina) and
  `FavoriteScenes.credits` is already that rule with its own self-test — a
  second copy in JavaScript is a second thing to keep right.
- **TitleKind on the Source list.** `/titles` sent the raw role
  (feature/extra/junk); it now sends `kind` + `kindLabel` as siblings, the
  payload carries the Mac's own `kinds` list, and the pill is the control that
  changes it via `POST /title-kind`.

- **Images.** `GET /images` (per project, like `/titles` and `/plan`) plus an
  Images box that flows same-height thumbnails and drills into subfolders.
  Deliberately NOT a grid library, and not CSS Grid either — the Mac rejected
  equal cells because a 1024 × 6214 contact sheet gets cropped to a letterbox
  in one. `ProjectLayout.isImagesFolder` was extracted so the page asks the
  rule rather than carrying a third copy of it, and widening it from
  `== "screens"` to `contains("screen")` fixed a real `_screens` folder whose
  pictures were drawn nowhere.

**Still open here:** check anything added after 2026-08-06.


## 17. The Mac's detail page lost its Title Kind control

Found while auditing for #7. `ProjectDetailView.kindMenu`
(DVDtoMP4/DVDtoMP4/Views/ProjectDetailView.swift:2590) — the tinted Kind pill
that is also the menu that changes it — is **never called**. `kindTint` beside
it exists only to serve it.

So CLAUDE.md's claim that the Kind is "ONE list shown identically on the detail
page and inside the Scene Ripper" is half true: the ripper has it
(`ChapterSelectorView.titleCategoryPicker`), the detail page does not. The web
viewer now has it on its Source list, which makes the Mac the odd one out.

`tools/find-dead-code.py` did not flag it because `SceneDetailsView` has an
unrelated member with the same name, so the identifier occurs three times. That
is the documented limit of a lexical counter, not a bug in it — worth knowing
that a duplicated name hides a corpse.

Either wire it into the Source section's title rows or delete it and let the
ripper own the Kind. Deciding which is the actual work; both are small.

Rules that must hold, from CLAUDE.md:
- The viewer is a dumb remote: it names one of the Mac's own steps and the Mac runs it. No layout rules, naming, or chapter logic in the page.
- `DVDProject.matches(term:)` is ported rule for rule — class terms compare EXACTLY, never as blob substrings.
- Run `node tools/check-web-page.js` after touching the page, and assert on RENDERED OUTPUT, never on source text.
- `cast` stays an array of strings; new facts arrive as SIBLING keys, because the iOS viewer decodes this JSON field for field and cannot be updated in the same breath as the server.


## 8. Remember the title I corrected, and the page I said was right

Blue Ridge Talent Search 6 is listed on IAFD as **Greater Valley Blue Ridge Talent Search 6**. The automatic lookup searched the folder name, found nothing exact, and I had to search manually and click Use This Page. Nothing remembers that — the next lookup for that project will search the wrong title again.

Two things worth persisting per project:

1. **The corrected search term.** The chooser now has an editable search field seeded from the project title (commit 1ffc25d). What is typed there is thrown away when the window closes. If it were saved to the project, every later lookup — including the automatic pass during Organize — would start from the title that actually works.
2. **The page the user confirmed.** `Use This Page` establishes ground truth: this URL IS this project. metadata.md already records a Source URL per site (`ProjectMetadataService.sourceLinkPrefix`, `sourceURL` for the credits site), so the URL is stored — but the automatic pass does not consult it and re-searches from scratch.

Suggested shape: when a project already has a confirmed source URL for a site, the automatic pass should fetch THAT page rather than searching. A search is only needed when there is no confirmed page yet. That also sidesteps IAFD's search being the part that gets Cloudflare-challenged.

Store it with the film, not in UserDefaults — per CLAUDE.md, if losing it would cost real work it belongs beside the library. metadata.md or Metadata/ is the right home, so a correction survives the project being copied to another machine.

Related: issue #7 (web parity) — the web viewer's metadata relay should honour a remembered page too.


## 10. Organize races itself: headshots and cadence run before metadata.md exists

Measured on three live organize runs (Freaks Whoes & Flows 16, Sundial 9, Blue Ridge Talent Search 61). ALL THREE logged a failure that was not real, because a later step had not run yet.

Blue Ridge Talent Search 61:
```
21:08:15 Performer pics: ... has no metadata.md yet — Find Metadata first
21:08:18 Cadence not written to metadata.md yet — no file to write into
21:08:19 Metadata import: Metadata created: metadata.md      <- 4s later
```

Freaks Whoes & Flows 16:
```
20:59:05 Performer pics: ... has no IAFD page — faces come from IAFD's cast box
20:59:11 Performer pics: 6 downloaded                        <- 6s later, it worked
```

The work eventually succeeds, so this is not data loss — it is the log crying wolf on every single run, which is worse than silence because it trains you to ignore it. The cadence one is real though: the probe result is DISCARDED ("the next scan carries it in") and has to be recomputed later.

Fix ordering rather than muting the messages: the headshot backfill and the cadence write should happen after the metadata step in `organizePipeline` (ConversionViewModel.swift ~2214), or be deferred until the file they need exists.


## 11. Organize repeats expensive work: cadence probed twice, IAFD parsed twice

Same three measured runs. Duplicated work per organize:

Freaks Whoes & Flows 16 — the idet cadence probe ran TWICE, 10 seconds apart, with byte-identical results:
```
20:59:05 Field cadence: → 60fps — true interlaced (idet: TFF 502, BFF 0, progressive 0)
20:59:15 Field cadence: → 60fps — true interlaced (idet: TFF 502, BFF 0, progressive 0)
```
That probe decodes ~500 frames off the disc. Doing it twice is a real disc pass wasted.

Sundial 9 and Freaks both parsed the IAFD page twice:
```
21:04:07 Parsed Sundial 9 via the IAFD scraper definition — 9 cast, 5 scene(s)
21:04:33 Parsed Sundial 9 via the IAFD scraper definition — 9 cast, 5 scene(s)
21:04:33 IAFD: metadata.md already has an IAFD section
```
The second parse happens only to discover the work was already done.

Also inconsistent within one run: Sundial 9 logged 'Performer pics: 4 downloaded' then, 18s later, 'all 9 name(s) already have one'.


## 12. Organize leaves artwork unresolved — or takes none at all

Two distinct artwork failures across three measured runs.

**Sundial 9 — a pending decision the automatic pipeline creates and never resolves.** Organize renamed the disc's own art (front.jpg → cover-front.jpg), then the metadata import staged the scraped art beside it:
```
21:03:24 organize: Renamed cover: front.jpg → cover-front.jpg
21:04:01 Metadata import: Artwork staged: cover-front.incoming.jpg (was cover-front.jpg)
```
The folder now holds cover-front.jpg AND cover-front.incoming.jpg (both faces, 2 files) waiting for a human. Staging is right when a person ran the lookup deliberately; during a hands-free organize it means every disc accumulates a decision nobody asked for. Either resolve it in-pipeline or surface it as a notice.

**Freaks Whoes & Flows 16 — no cover art at all.**
```
21:00:30 Metadata import: Artwork: nothing downloaded (fetch failed or the image was a placeholder)
```
The folder ends with no cover-front/back — but it contains a `JACKET_P` directory, which is the DVD's OWN jacket art sitting right there unused. Worth reading JACKET_P as a fallback before giving up.

**Blue Ridge Talent Search 61** ends with both `Blue Ridge Talent Search 61 - front.jpg` and `cover-front.jpg` — the original was copied, not renamed, so every such disc keeps two copies of both faces.


## 13. Organize opens a metadata browser after it has already succeeded

Freaks Whoes & Flows 16, measured:
```
20:59:01 Marketplace matched → adultdvdmarketplace.com/dvd_view_40029.html
20:59:11 IAFD: imported Fables Whistles And Flows 16 — 7 scene(s)
21:00:25 Metadata: opening Adult DVD Marketplace — the automatic pass came up short
```
Marketplace matched, IAFD imported seven scenes, and then the pipeline decided the automatic pass had come up short and opened a browser window anyway. The 'came up short' check is reading state from before the imports landed.

On an unattended or batch organize this is the worst kind of failure: it stops for a human on a project that was already finished. See `metadataIssues` / the opening path around ConversionViewModel.swift:4870.


## 14. Blue Ridge Talent Search is 'Inner City …' on IAFD — needs a collection title rule

IAFD lists this collection as **Greater Valley Blue Ridge Talent Search N**. Measured across the collection's metadata: of the projects that have an IAFD title, **3 of 3 carry the 'Inner City' prefix and none are plain** — so the prefix is not the variable.

What varies is whether the automatic match finds it:
- Blue Ridge Talent Search 61: matched by itself, imported 5 scenes.
- Blue Ridge Talent Search 6: 'IAFD: 12 result(s), none an exact match'.
- Blue Ridge Talent Search 10: 'IAFD: 2 result(s), none an exact match'.

`titlesMatch` normalises to letters+digits, so 'Greater Valley Blue Ridge Talent Search 6' never equals 'Blue Ridge Talent Search 6' — the successes are the cases where the search happened to return something the matcher accepted, not the rule working.

Wanted: a per-collection title rule, so a folder inside `! Blue Ridge Talent Search Collection` searches IAFD as 'Inner City <title>'. The collection parent is already a first-class concept (`DVDProject.collection`, `scanLibrary`'s `!`/`~` handling), so it is the natural place to hang it.

Should compose with #8 (remember the page the user confirmed): a rule gets the first match right, a remembered URL makes it permanent.


## 15. Sidebar should flag an organized project, and the ISO should show a checkmark

Two small library-list changes:

- A project that is fully organized wants a flag on the LEFT of its row, so
  "done" is readable while scanning the list rather than only on the detail
  page.
- The source row currently marks an ISO with a circle/dot. It should be a
  checkmark — a dot reads as "status unknown", a checkmark reads as "this is
  the disc".

Touches `ProjectBrowserView` (the row) and the Source section of
`ProjectDetailView`. `DVDProject.isOrganized` already exists and is what the
detail page's Organized pill reads, so the flag needs no new state.

## 16. Performer headshots when the metadata came from AdultEmpire

Faces only ever come from IAFD's castbox. A project whose metadata.md was
written from another source therefore has no faces at all, and the backfill
correctly reports why:

    Performer pics: <project> has no IAFD page — faces come from IAFD's cast
    box, and this metadata.md was written from another source.

But the faces ARE on the AdultEmpire page we already fetch. Measured on a real
product page: all ten credited performers carry an image, at
`https://imgs1cdn.adultempire.com/actors/<id>h.jpg`, on the same anchors the
cast list is read from (`/<id>/<slug>-pornstars.html`).

So this is a gap, not a limitation. `backfillPerformerPics` in
`ConversionViewModel` bails when `meta.sourceURL` (the credits/IAFD page) is
nil; it should fall back to whatever source link the file does record and read
headshots from there. `PerformerStore.fetchHeadshots` already takes
`[Performer]` with a `.headshot` URL, so only the AdultEmpire side needs
writing.

Note the ordering bug in #10 interacts with this: the backfill currently runs
before the metadata step finishes, so it can report "no IAFD page" on a project
that is about to have one.
