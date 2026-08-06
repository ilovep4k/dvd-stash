# Scrapers

Site knowledge lives here, not in the app. Each `.json` file teaches DVDtoMP4
how to read one site's pages; the app ships the engine that runs them. Adding
a site means adding a file — no Swift, no rebuild.

Modelled on Stash's scraper configs. Definitions are **data, not code**: a bad
one can misparse a page, but it can't execute anything.

## Where they load from

First match wins, so a local edit beats the shipped copy:

1. `~/Library/Application Support/DVDtoMP4/scrapers/` — yours, survives updates
2. the app bundle (a `scrapers/` folder inside it, or loose beside the other
   resources)
3. this folder, for a dev checkout — **the canonical copy today**

The bundle currently ships without them, so the app reads this folder
directly. Packaging them as a build resource is a loose end for whenever the
app is distributed standalone.

## Format

```jsonc
{
  "name": "IAFD",
  "hosts": ["iafd.com"],                 // matched as host suffixes
  "landingURL": "https://www.iafd.com/", // loaded first, so the search
                                         // request carries a session
  "searchURL": "https://www.iafd.com/results.asp?searchstring={query}",
  "movie": {
    "title":  { "xpath": "//h1",
                "postProcess": [{ "regex": "\\s*\\(\\d{4}\\)\\s*$", "with": "" }] },
    "year":   { "xpath": "//h1",
                "postProcess": [{ "regex": "^.*\\((\\d{4})\\).*$", "with": "$1" }] },
    "studio": [ { "xpath": "..." }, { "xpath": "..." } ],  // first non-empty wins
    "cast": {
      "rows": "//div[@class='castbox']",     // one node per performer
      "name": ".//a",                        // relative to the row
      "headshot": ".//img[@class='headshot']/@src",
      "maleMarkers": ["gender=m", "_m_"]     // row markup containing one of
                                             // these is male; rest are female
    },
    "scenes": {
      "rows": "//div[@id='sceneinfo']//tr[td]",
      "number": "./td[1]",                   // digits are extracted
      "performers": "./td[2]"                // comma separated; the first
                                             // name the cast confirms female
                                             // becomes the scene's performer
    }
  }
}
```

XPath is evaluated by Foundation's `XMLDocument` with `.documentTidyHTML`, so
real-world markup works and standard XPath 1.0 applies. `postProcess` steps run
in order; each is a regex replacement (`$1` back-references allowed).

JSON rather than Stash's YAML because the app takes no third-party
dependencies and the system JSON decoder is free — translating a Stash `.yml`
is otherwise mechanical.

## Adding a site

1. Save one of its pages (the metadata browser's "Use This Page" already has
   the HTML).
2. Write the selectors. `xmllint --html --xpath "//h1" page.html` is a quick way
   to test one before putting it in the file.
3. Drop the file into the App Support folder above and reopen the lookup.

If a definition returns nothing, the app falls back to its built-in parser, so
a half-finished file is safe to leave in place.

## Status

- `iafd.json` — verified against real cached pages: identical title, year,
  studio, cast count, gender split and scene breakdown to the built-in parser.
- `adultdvdmarketplace.json` — fields defined; the Marketplace import still
  runs through `metadata-scraper.py` for now (it also writes metadata.md and
  downloads cover art). Moving its parsing here is the next step.

## How the app stays source-agnostic

Nothing outside this folder names a site. That is a deliberate constraint, and
it is what lets one install point at a film library with an IMDb definition
while another points at something else entirely — same binary, different
`scrapers/` folder.

The chain is:

```
scrapers/*.json          site knowledge — the ONLY place a site is named
  ↓ ScraperEngine        runs the definition against fetched HTML
  ↓ MovieMetadata        title, year, studio, cast, scenes — site-neutral
  ↓ ProjectMetadataService
metadata.md              "## Credits" + "- Source Site: <name>"
```

Three rules keep it honest. Break any of them and the app stops being portable:

1. **Types carry no site name.** `MovieMetadata`, `SceneCredit`, `Performer`.
   If you find yourself writing `IMDbSomething`, the concept belongs in the
   JSON, not in Swift.
2. **The metadata.md heading is `## Credits`, never the site.** The site is a
   `- Source Site:` value inside it. Naming the section after the scraper would
   mean every new site invents a heading that both the Swift parser and
   `metadata-scraper.py` have to learn, and two sources would collide.
3. **The UI enumerates, it never asks by name.** `fields` keys are prefixed
   `source:` (a link) and `title:` (a rename suggestion); the site name is the
   rest of the key, resolved from the page URL via the `hosts` a definition
   claims. The DVD page renders one link pill and one rename option per key it
   finds. Add `imdb.json` and an IMDb pill appears with no Swift change.

Old files keep working forever. `## IAFD` is still read as a credits section,
and `- Marketplace Title:` as a source title — an existing `metadata.md` is
never rewritten, so a library written by an earlier build must keep parsing.
`ProjectMetadataService.legacyFormatSelfTest` pins exactly that and runs in
DEBUG on the first metadata read.

## Worked example: a non-adult library

The engine has no notion of genre. A film library needs only the fields it
actually has — omit `scenes` entirely and the app treats the title as a single
work:

```jsonc
{
  "name": "IMDb",                        // shown on the pill and in the menu
  "hosts": ["imdb.com"],
  "landingURL": "https://www.imdb.com/",
  "searchURL": "https://www.imdb.com/find/?q={query}",
  "movie": {
    "title":  { "xpath": "//h1" },
    "year":   { "xpath": "//h1/following::a[contains(@href,'releaseinfo')][1]" },
    "studio": { "xpath": "//li[.//span[text()='Production companies']]//a[1]" },
    "cast": {
      "rows": "//div[@data-testid='title-cast-item']",
      "name": ".//a[@data-testid='title-cast-item__actor']"
    }
    // no "scenes" — the Scene Ripper then falls back to chapter-name
    // boundaries and manual marking, which is the correct behaviour for a film
  }
}
```

`cast` without gender markers marks everyone the same way; the naming
convention that puts a lead performer in the filename is genre-specific and
simply produces nothing useful here. That is a product question, not a scraper
one — see the note below.

## Notes for whoever works on this next

- **Definitions are data, not code.** A bad one misparses; it cannot execute.
  Keep it that way — no eval, no shelling out from a definition.
- **Test against saved HTML, not the live site.** "Use This Page" in the
  metadata browser hands you the exact DOM the app saw. Sites behind Cloudflare
  cannot be fetched repeatedly without tripping it.
- **`BrowserSession` exists for Cloudflare, not for any one site.** It is a
  hidden WKWebView with a persistent cookie store, serialised loads and a gap
  between them. Any host can opt into it.
- **The female-lead assumption is the one thing still genre-shaped.** Output
  filenames are `{title} ({year}) - {performer} - Scene N`, and the Scene
  Ripper's per-scene performer field assumes one lead worth naming. A film
  library wants neither. Generalising it means deciding what a "scene" is when
  the source has no scene breakdown — worth doing deliberately rather than by
  accident.
