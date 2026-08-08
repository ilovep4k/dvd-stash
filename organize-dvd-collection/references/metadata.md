# DVD metadata reference

Write one root-level `metadata.md` per title/release. This file is the durable local record; it should remain useful even if either website changes. Do not add external links unless the user asks for them.

## Canonical record

Use this structure and preserve source attribution inline:

```markdown
# Johnny And The Janes 9

## Release
- Title: Johnny And The Janes 9
- Series:
- Volume/release number: 9
- Year:
- Format: DVD
- Studio: Example Studio
- Released: 08/2004
- SKU: 12345
- UPC: 000000000000
- Director: John Smith

## Classification
- Category: Sample Genre; Sample Category; Sample Tag
- Alerts: Title in 79 Wishlists

## Cast
- Jane Doe
- Mary Smith
- Sally Jones
- Anna Brown
- Nancy Green
- John Smith

## IAFD
- Year:
- Performers:
- Scenes:
  - Scene/title:
  - Performers:
  - Description/tags:

## Artwork
- Front cover: cover-front.jpg
- Back cover: cover-back.jpg
- Artwork source: Adult DVD Marketplace

## Provenance
- Adult DVD Marketplace: fields, cast, and artwork
- IAFD: year, performers, and scene data
- Retrieved:
- Match confidence: high / medium / low
- Conflicts or unverified fields:
```

Use the actual title and values found; the example is a field layout, not a claim that every value is available for every title.

## Adult DVD Marketplace fields

For the matching physical product, capture these fields when present:

- Format
- Studio
- Released
- SKU
- UPC
- Director
- Category, preserving multiple categories as a list
- Alerts, when useful catalog context such as wishlist count is shown
- Cast
- Product description or feature text when it adds useful title/scene context
- Front cover and back cover artwork, saved at the title root as `cover-front.jpg` and `cover-back.jpg` when available

Public catalog search and product pages are sufficient for this read-only workflow. Do not require an API key, login, or seller credentials. Do not use seller export/import or account REST endpoints for collection metadata.

## IAFD fields

Use IAFD for the same title to capture:

- canonical title and alternate title;
- release year/date;
- performers and aliases where useful;
- studio/distributor/director when present;
- scene list or scene associations;
- scene title/number, performers in each scene, and available scene descriptions/tags.

IAFD is the preferred source for scene-level information. It may not provide cover art; do not treat missing artwork as a mismatch.

## Matching and merge policy

Normalize local titles before searching: remove collection prefixes such as `~`, preserve series and volume numbers, and ignore technical suffixes such as FPS markers. Match using, in order:

1. exact or near-exact title and volume;
2. year/release date;
3. studio/distributor;
4. known performer overlap;
5. SKU, UPC, runtime, edition, or disc count.

Use both sources when a high-confidence match exists. Merge non-conflicting fields into one record, label each source group, and keep source-specific values when they disagree. Do not silently replace a locally supplied performer name with a web result.

- High confidence: exact title/volume plus at least two supporting signals. Write canonical metadata and artwork.
- Medium confidence: write a `Candidate match` section and ask before making it canonical.
- Low confidence: do not write web-derived metadata; report candidates only.

## Browser and access constraints

- Browse read-only using page structure and text; screenshots are unnecessary for metadata extraction.
- Do not log in, bypass CAPTCHAs, upload private filenames/files, or submit account forms.
- Respect age/disclaimer gates; if a gate requires a user action, ask the user to complete it.
- Record source names and retrieval date. External URLs are optional and omitted by default.

## Deterministic saved-page extraction

The Finder Quick Action supports offline extraction with no AI or site automation. Save the matching public pages into a title folder’s `Metadata Sources/` directory. Keep each browser-created `*_files` companion directory beside its HTML page so local cover artwork can be copied.

- IAFD page: extract the `<h1>`, `bioheading`/`biodata` release fields, `castbox` performers, and `#sceneinfo` scene rows.
- Adult DVD Marketplace page: extract the product `h1`, `product-details` list fields, `Cast` links, and the primary/front or back image saved with the page.
- The action never overwrites `metadata.md`, `cover-front.*`, or `cover-back.*`.

## Live Adult DVD Marketplace lookup

When a title has no `metadata.md` and no saved source page, the macOS app may perform one deterministic live lookup in an ephemeral, off-screen WebKit view. It searches the exact normalized folder title, selects only an exact matching product link, then extracts the same fixed product fields and downloads publicly available front/back cover URLs as `cover-front.*` and `cover-back.*`.

- Each lookup uses an isolated, nonpersistent WebKit data store. This avoids normal browser history, but it does not make network activity or site-side records disappear.
- If Adult DVD Marketplace shows an age/disclaimer screen, the app displays that page with images suppressed and highlights ENTER. The user must click it manually; the app never clicks or submits that confirmation. The view hides as soon as navigation starts and lookup continues in the background.
- The app uses its own WebKit view and needs no Safari, Firefox, browser-automation, or persistent-cookie permissions for live capture.
- If there is no exact product match, write nothing and report the reason.
- The lookup does not use IAFD. IAFD scene data remains available only from user-saved pages in `Metadata Sources/`.
