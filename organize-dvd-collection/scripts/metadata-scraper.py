#!/usr/bin/env python3

# Stock macOS /usr/bin/python3 (3.9) can't parse `Path | None` annotations;
# this defers them so the script runs on any python3 the app finds.
from __future__ import annotations

import argparse
import html
import os
import re
import shutil
from datetime import date
from pathlib import Path
from urllib.parse import unquote
from urllib.request import Request, urlopen


def load_preferred_performers() -> set[str]:
    """Lowercased preferred-performer names. The file lives at the repo root
    (CR- or LF-separated, one name per line); PREFERRED_PERFORMERS_FILE
    overrides. Missing file -> empty set -> ordering is a no-op."""
    script = Path(__file__).resolve()
    candidates = [
        os.environ.get("PREFERRED_PERFORMERS_FILE"),
        script.parents[2] / "preferred-performers.txt",   # <repo>/organize-dvd-collection/scripts/
        script.parent / "preferred-performers.txt",       # bundled next to the script
    ]
    for candidate in candidates:
        if candidate and Path(candidate).is_file():
            text = Path(candidate).read_text(encoding="utf-8", errors="replace")
            # The list is Markdown now — it lives beside the library where a
            # person can open and edit it. Same rule as the Swift reader: if
            # ANY line is a bullet, only bullets are names, so the file's own
            # "Edit freely — one name per line" header is not read back as a
            # performer. A file with no bullets is the legacy plain list.
            lines = [ln.strip() for ln in re.split(r"[\r\n]+", text)]
            lines = [ln for ln in lines
                     if ln and not ln.startswith("#") and not ln.startswith("<!--")]
            # Everything from the first bullet onward is the list; prose can
            # only be the header. Same rule as the Swift reader, so a name
            # typed by hand without a bullet still counts.
            first = next((i for i, ln in enumerate(lines)
                          if ln.startswith(("- ", "* "))), 0)
            names = [ln[2:].strip() if ln.startswith(("- ", "* ")) else ln
                     for ln in lines[first:]]
            return {name.lower() for name in names if name}
    return set()


def prefer_order(names: list[str], preferred: set[str]) -> list[str]:
    """Preferred names first (alphabetical among themselves), the rest in
    source order."""
    favorites = sorted((n for n in names if n.lower() in preferred), key=str.lower)
    return favorites + [n for n in names if n.lower() not in preferred]


def clean(value: str) -> str:
    value = re.sub(r"<[^>]+>", " ", value, flags=re.DOTALL)
    value = html.unescape(value).replace("\xa0", " ")
    return re.sub(r"\s+", " ", value).strip(" ,")


def first_match(pattern: str, source: str) -> str:
    match = re.search(pattern, source, flags=re.IGNORECASE | re.DOTALL)
    return clean(match.group(1)) if match else ""


def title_from_folder(folder: Path) -> str:
    title = folder.name.lstrip("~").strip()
    return re.sub(r"\s+-\s+(?:\d+|\d+fps)(?:\s+-.*)?$", "", title, flags=re.IGNORECASE)


def parse_iafd(path: Path) -> dict:
    source = path.read_text(encoding="utf-8", errors="replace")
    title_line = first_match(r"<h1[^>]*>(.*?)</h1>", source)
    year_match = re.search(r"\((\d{4})\)", title_line)
    values = {"title": re.sub(r"\s*\(\d{4}\)\s*$", "", title_line), "year": year_match.group(1) if year_match else ""}

    for heading, value in re.findall(
        r'<p\s+class=["\']bioheading["\']\s*>(.*?)</p>\s*<p\s+class=["\']biodata["\']\s*>(.*?)</p>',
        source,
        flags=re.IGNORECASE | re.DOTALL,
    ):
        values[clean(heading).lower()] = clean(value)

    cast = []
    all_cast = []  # every credited performer as (name, "f"/"m") — kept hidden
    performers_section = re.search(r"<h3>Performers</h3>(.*?)(?:id=[\"']sceneinfo|<div class=[\"']panel panel-default[\"'])", source, re.IGNORECASE | re.DOTALL)
    if performers_section:
        for castbox in re.findall(r'<div\s+class=["\']castbox["\'].*?</div>', performers_section.group(1), re.IGNORECASE | re.DOTALL):
            # Male marker: gender=m in old-style performer URLs, or _m_ in the
            # headshot filename (ahardwood_m_…). Unmarked entries count as
            # female; some IAFD pages carry no gender signal at all.
            male = bool(
                re.search(r"gender=m", castbox, re.IGNORECASE)
                or re.search(r'src=["\'][^"\']*_m_', castbox, re.IGNORECASE)
            )
            performer = first_match(r"<a[^>]*>.*?<br\s*/?>(.*?)</a>", castbox)
            if not performer:
                continue
            if all(performer != name for name, _ in all_cast):
                all_cast.append((performer, "m" if male else "f"))
            # The visible Performers line stays female-only.
            if not male and performer not in cast:
                cast.append(performer)
    values["performers"] = cast
    values["all_performers"] = all_cast

    scenes = []
    scene_table = re.search(r'id=["\']sceneinfo["\'][\s\S]*?<tbody>(.*?)</tbody>', source, re.IGNORECASE | re.DOTALL)
    if scene_table:
        for row in re.findall(r"<tr[^>]*>(.*?)</tr>", scene_table.group(1), re.IGNORECASE | re.DOTALL):
            cells = [clean(cell) for cell in re.findall(r"<td[^>]*>(.*?)</td>", row, re.IGNORECASE | re.DOTALL)]
            if len(cells) >= 2 and cells[0]:
                # Numbered here, not by the renderer. A scene's number is its
                # position in the table, and every reader downstream — the
                # ripper's boundaries, the rename, the app's merge — joins on
                # it. Leaving it out crashed the whole import on a KeyError,
                # which cost the release facts and the covers as well.
                scenes.append({"number": len(scenes) + 1,
                               "title": cells[0], "performers": cells[1]})
    values["scenes"] = scenes
    return values


def price_after(label: str, source: str) -> str:
    """The dollar amount that follows a "LOWEST … PRICE" label.

    The number is sometimes bare text and sometimes wrapped
    (`$<span itemprop="lowPrice">29.99</span>`), so the tags come out first and
    the amount is read from what is left. Returns "" when the label is absent —
    a disc with no used copies listed has no used price, which is data, not a
    failure.
    """
    window = re.search(re.escape(label) + r"(.{0,240}?)</a>", source, re.IGNORECASE | re.DOTALL)
    if not window:
        return ""
    text = re.sub(r"<[^>]+>", "", window.group(1))
    amount = re.search(r"([\d,]+\.\d{2})", text)
    return amount.group(1).replace(",", "") if amount else ""


def listing_line(marketplace: dict, when: str | None = None) -> str:
    """One dated observation, or "" when the page carried no prices."""
    new_price = marketplace.get("lowest_new", "")
    used_price = marketplace.get("lowest_used", "")
    if not new_price and not used_price:
        return ""
    parts = []
    if new_price:
        parts.append(f"New ${new_price}")
    if used_price:
        parts.append(f"Used ${used_price}")
    return f"- {when or date.today().isoformat()}: " + " · ".join(parts)


def last_listing_prices(text: str) -> str:
    """The prices from the most recent "## Listings" line, without its date.

    Compared instead of the whole line so re-importing the same page on a
    different day doesn't record a second identical observation — the point is
    the series of CHANGES, not a row per visit.
    """
    section = re.search(r"\n## Listings\n(.*?)(?=\n## |\Z)", text, re.DOTALL)
    if not section:
        return ""
    entries = [line for line in section.group(1).splitlines() if line.startswith("- ")]
    if not entries:
        return ""
    return entries[-1].split(":", 1)[-1].strip()


def append_listing(text: str, marketplace: dict, when: str | None = None) -> str:
    """Add today's prices to "## Listings" unless they match the last ones.

    Returns the text unchanged when there is nothing new to say, so the caller
    can tell whether the file is worth rewriting.
    """
    line = listing_line(marketplace, when)
    if not line:
        return text
    if last_listing_prices(text) == line.split(":", 1)[-1].strip():
        return text
    body = text if text.endswith("\n") else text + "\n"
    if "\n## Listings\n" in body:
        head, _, tail = body.partition("\n## Listings\n")
        rest = re.search(r"\n## ", tail)
        if rest:
            entries, remainder = tail[:rest.start()], tail[rest.start():]
        else:
            entries, remainder = tail, ""
        entries = entries.rstrip("\n") + "\n" + line + "\n"
        return head + "\n## Listings\n" + entries + remainder
    return body + "\n## Listings\n" + line + "\n"


# The hierarchy, as name fragments matched against "### <site>" headings.
SOURCE_PRIORITY = ("adultempire", "marketplace", "iafd")

# Release rows that may be backfilled, and the source labels that carry them.
# Several spellings per row because each site names the same fact its own way.
BACKFILLABLE = (
    ("Studio", ("Studio",)),
    ("Distributor", ("Distributor",)),
    ("Released", ("Released", "Release Date")),
    ("Runtime", ("Runtime", "Length", "Minutes")),
    ("Director", ("Director",)),
    ("SKU", ("SKU", "Empire SKU")),
    ("UPC", ("UPC", "UPC Code")),
    ("Discs", ("Discs", "Number of Discs")),
)


def parse_source_sections(text: str) -> list[tuple[str, dict]]:
    """Each "### <site>" block under "## Sources", in the order written.

    Keys are normalized to lowercase so they match the format produced by
    parse_iafd, parse_adultempire, and parse_marketplace. This allows
    render_source_section to work with both freshly-parsed data and data
    re-read from markdown files.
    """
    start = text.find("\n## Sources\n")
    if start < 0:
        return []
    body = text[start + len("\n## Sources\n"):]
    end = body.find("\n## ")
    if end >= 0:
        body = body[:end]
    out: list[tuple[str, dict]] = []
    in_scenes = False
    for line in body.splitlines():
        if line.startswith("### "):
            out.append((line[4:].strip(), {}))
            in_scenes = False
        elif in_scenes and line.startswith("  - ") and out:
            scene = parse_scene_line(line[4:])
            if scene:
                out[-1][1].setdefault("scenes", []).append(scene)
        elif line.startswith("- ") and out and ":" in line:
            key, _, value = line[2:].partition(":")
            # Normalize key to lowercase for compatibility with parsers.
            normalized_key = key.strip().lower()
            # "- Scenes:" opens an INDENTED block. Reading only the flat rows
            # left scenes as the empty string after the colon, which is falsy,
            # so render_source_section wrote no scene list at all — every merge
            # silently stripped AdultEmpire's scene names and its [starts<=Ns]
            # bounds out of metadata.md, which is where the Scene Ripper gets
            # its boundary hints.
            in_scenes = normalized_key == "scenes"
            if in_scenes:
                continue
            out[-1][1][normalized_key] = value.strip()
    return out


def parse_scene_line(entry: str) -> dict | None:
    """Read back one rendered scene row — the inverse of render_source_section.

    "Scene 1: Fashion with Passion — Leah, Tristan (17 min) [starts<=180s]",
    with the title, the performers, the length and the bound each optional.
    """
    match = re.match(r"Scene\s+(\d+)", entry.strip())
    if not match:
        return None
    scene = {"number": int(match.group(1)), "title": "", "performers": "",
             "minutes": 0, "first_still": None}
    rest = entry.strip()[match.end():]
    for pattern, key, cast in ((r"\s*\[starts<=(\d+)s\]", "first_still", int),
                               (r"\s*\((\d+) min\)", "minutes", int)):
        found = re.search(pattern, rest)
        if found:
            scene[key] = cast(found.group(1))
            rest = rest[:found.start()] + rest[found.end():]
    rest = rest.strip()
    if rest.startswith(":"):
        rest = rest[1:].strip()
    # A scene with no title renders as "Scene 1 — performers", so the dash is
    # a separator in one shape and a leader in the other.
    if rest.startswith("—"):
        scene["performers"] = rest[1:].strip()
    else:
        title, separator, performers = rest.partition(" — ")
        scene["title"] = title.strip()
        scene["performers"] = performers.strip() if separator else ""
    return scene


def backfill_release(text: str) -> str:
    """Fill EMPTY Release rows from the per-source blocks already in the file.

    An existing metadata.md is never rewritten, and this does not break that
    rule: a row that is already there is left exactly alone. What it fixes is
    the row that is MISSING — the file records "Studio: Reality Kings" under
    "### IAFD" and shows no studio at the top, because the merge only ever
    read one source and only when the file was first created.

    No network: everything used here was already scraped and written down.
    """
    if "\n## Release\n" not in text:
        return text
    sections = parse_source_sections(text)
    if not sections:
        return text
    ordered = [s for want in SOURCE_PRIORITY
               for s in sections if want in s[0].lower().replace(" ", "")]
    ordered += [s for s in sections if s not in ordered]

    head, _, rest = text.partition("\n## Release\n")
    stop = rest.find("\n## ")
    block, remainder = (rest[:stop], rest[stop:]) if stop >= 0 else (rest, "")
    present = {line[2:].split(":", 1)[0].strip().lower()
               for line in block.splitlines() if line.startswith("- ")}

    added: list[str] = []
    credits: list[str] = []
    for label, keys in BACKFILLABLE:
        if label.lower() in present:
            continue
        for site, values in ordered:
            hit = next((values[k] for k in keys if values.get(k)), "")
            if hit and hit.lower() != "no data":
                added.append(f"- {label}: {hit}")
                credits.append(f"{label} ({site})")
                break
    if not added:
        return text
    block = block.rstrip("\n") + "\n" + "\n".join(added) + "\n"
    text = head + "\n## Release\n" + block + remainder
    note = "- Backfilled from recorded sources: " + ", ".join(credits)
    if "\n## Provenance\n" in text:
        head2, _, tail2 = text.partition("\n## Provenance\n")
        text = head2 + "\n## Provenance\n" + note + "\n" + tail2
    return text


def render_source_section(name: str, values: dict) -> list[str]:
    """One source's own answers, kept whole.

    The sections above this merge sources into a single best answer, which is
    what the app reads and what filenames come from. But sources DISAGREE in
    ways worth seeing — measured on Night Shift 34: released 04/2003 (ADM) vs
    Apr 08 2003 (AdultEmpire); runtime 1:30:00 (AFD) vs 1 hr 26 min
    (AdultEmpire, and the disc agrees); Sally vs Sally Smith vs Lil Miss Sally
    for one performer. A merged file can only ever record one of those, and
    the disagreement is the evidence that the others are aliases.

    So each source also writes what IT said, under its own heading, and
    nothing here is ever reconciled. This is used for per-source files and
    for the inline Sources section in metadata.md.
    """
    lines = [f"### {name}"]
    # Several keys per row: each site names the same fact differently, and
    # IAFD in particular keys off its own page headings — "release date" and
    # "minutes", where the others say "released" and "length". Reading one
    # spelling meant an IAFD section silently lost its date and its runtime,
    # which are exactly the facts the merge above wants to fall back to.
    for label, keys in (("Title", ("title",)),
                        ("Released", ("released", "release date")),
                        ("Production Year", ("production_year",)),
                        ("Runtime", ("length", "runtime", "minutes")),
                        ("Studio", ("studio",)),
                        # Who released it, as opposed to who shot it. IAFD
                        # lists both and they differ often enough to matter.
                        ("Distributor", ("distributor",)),
                        ("Director", ("director",)),
                        ("SKU", ("sku",)), ("UPC", ("upc",)),
                        ("Discs", ("discs",)), ("Rating", ("rating",))):
        value = next((str(values.get(k) or "") for k in keys if values.get(k)), "")
        add_field(lines, label, value)
    for label, key in (("Categories", "categories"), ("Features", "features"),
                       ("Cast", "cast")):
        items = values.get(key) or []
        if items:
            # Handle both list (from fresh parsers) and string (from markdown re-parse)
            if isinstance(items, str):
                text = items
            else:
                text = "; ".join(items)
            lines.append(f"- {label}: " + text)
    scenes = values.get("scenes") or []
    if scenes:
        lines.append("- Scenes:")
        for index, scene in enumerate(scenes, start=1):
            # .get, not [], and the position as the fallback: a producer that
            # forgets the number must not be able to take the entire import
            # down with it. It has happened once already.
            bits = [f"  - Scene {scene.get('number', index)}"]
            if scene.get("title"):
                bits.append(f": {scene['title']}")
            if scene.get("performers"):
                bits.append(f" — {scene['performers']}")
            if scene.get("minutes"):
                bits.append(f" ({scene['minutes']} min)")
            # The upper bound on where this scene starts, in seconds. Written
            # as a number because the Scene Ripper does arithmetic on it.
            if scene.get("first_still") is not None:
                bits.append(f" [starts<={scene['first_still']}s]")
            lines.append("".join(bits))
    # The page this source was read from. Last, because it is provenance
    # rather than a fact about the release — and per-source, because one
    # recorded URL means the app can only ever link back to one of the three.
    source = str(values.get("source") or "")
    if source:
        lines.append(f"- Source: {source}")
    return lines if len(lines) > 1 else []


def save_source_file(metadata_dir: Path, source_name: str, values: dict) -> None:
    """Write one source's data to scraper-<source>.md, overwriting if exists.

    This is the per-source record: what THIS SITE said. Re-scraping overwrites it.
    """
    if not values:
        return
    block = render_source_section(source_name, values)
    if not block:
        return
    # Map source name to filename: "IAFD" → "scraper-iafd.md", etc.
    filename_map = {
        "IAFD": "scraper-iafd.md",
        "Adult DVD Marketplace": "scraper-adm.md",
        "AdultEmpire": "scraper-adultempire.md",
    }
    filename = filename_map.get(source_name)
    if not filename:
        return
    path = metadata_dir / filename
    content = "\n".join(block) + "\n"
    path.write_text(content, encoding="utf-8")


def read_source_file(metadata_dir: Path, filename: str) -> tuple[str, dict] | None:
    """Read one scraper-<source>.md file and parse it.

    Returns (source_name, dict) or None if the file doesn't exist.
    """
    path = metadata_dir / filename
    if not path.is_file():
        return None
    text = path.read_text(encoding="utf-8", errors="replace")
    sections = parse_source_sections(f"\n## Sources\n{text}")
    if sections:
        return sections[0]
    return None


def upsert_source_section(text: str, name: str, values: dict) -> str:
    """Add or replace one source's section under "## Sources".

    Replace, not append: re-importing a page should update what that source
    says, not stack a second copy of it. Other sources' sections are left
    exactly as they are — that is the whole point of keeping them apart.
    """
    block = render_source_section(name, values)
    if not block:
        return text
    body = text if text.endswith("\n") else text + "\n"
    rendered = "\n".join(block) + "\n"

    if "\n## Sources\n" not in body:
        return body + "\n## Sources\n" + rendered

    head, _, tail = body.partition("\n## Sources\n")
    following = re.search(r"\n## ", tail)
    section, remainder = (tail[:following.start()], tail[following.start():]) if following \
        else (tail, "")
    # Drop this source's old block, keep every other one in place.
    parts = re.split(r"(?m)^(?=### )", section)
    kept = [p for p in parts if p.strip() and not p.startswith(f"### {name}")]
    section = "".join(kept).rstrip("\n") + ("\n" if kept else "")
    return head + "\n## Sources\n" + section + rendered + remainder


def parse_adultempire(path: Path) -> dict:
    """AdultEmpire, which knows things about the DISC the other two don't.

    Measured on Night Shift 34: its runtime ("1 hrs. 26 mins.") matches the
    disc's real main title of 1:26:49 where AdultFilmDatabase says 1:30:00; it
    is the only source separating production year (2002) from release date
    (Apr 08 2003); and its Features list names the extra titles the disc
    carries before anything has been scanned.

    It also lists FIVE scenes with titles, lengths and per-scene cast, where
    IAFD lists four — and its preview stills are named with their absolute
    timecode in the film, which is where scene boundaries come from.
    """
    source = path.read_text(encoding="utf-8", errors="replace")
    values: dict = {}

    title = first_match(r"<title[^>]*>(.*?)(?:\||</title>)", source)
    values["title"] = re.sub(r"\s*\(\d{4}\)\s*$", "", clean(title)) if title else ""

    # The detail list: "<small>Released: </small> Apr 08 2003"
    for label, key in (("Released", "released"), ("Production Year", "production_year"),
                       ("Length", "length"), ("Studio", "studio"),
                       ("Number of Discs", "discs"), ("UPC Code", "upc"),
                       ("Empire SKU", "sku"), ("Rating", "rating")):
        found = re.search(r"<small[^>]*>\s*" + re.escape(label) + r":?\s*</small>(.*?)</li>",
                          source, re.IGNORECASE | re.DOTALL)
        if found:
            values[key] = clean(found.group(1))

    values["director"] = clean(first_match(r'label="Director"[^>]*>(.*?)</a>', source) or "")
    if not values.get("studio"):
        values["studio"] = clean(first_match(r'label="Studio"[^>]*>(.*?)</a>', source) or "")

    features = re.search(r"<h2[^>]*>\s*Features\s*</h2>\s*<div[^>]*>(.*?)</div>",
                         source, re.IGNORECASE | re.DOTALL)
    values["features"] = [clean(x) for x in re.split(r"<br\s*/?>", features.group(1))
                          if clean(x)] if features else []

    categories = re.search(r"<h2[^>]*>\s*Categories\s*</h2>(.*?)(?:<h2|</div>\s*</div>\s*</div>)",
                           source, re.IGNORECASE | re.DOTALL)
    values["categories"] = [clean(a) for a in re.findall(r"<a[^>]*>(.*?)</a>",
                                                         categories.group(1), re.DOTALL)
                            if clean(a)] if categories else []

    values["cast"] = adultempire_cast(source)

    # Box art. The hierarchy note in render_metadata already says AdultEmpire
    # leads partly for its "clean box art" — nothing was reading it, so every
    # cover in the library came from Marketplace or from nowhere. The product
    # id gives both faces: <id>h.jpg is the front, <id>bh.jpg the back.
    boxcover = source.find('id="Boxcover"')
    if boxcover != -1:
        images = re.findall(r'(?:src|href|data-src)="(https://imgs[^"]+\.jpg)"',
                            source[boxcover:boxcover + 2000])
        fronts = [u for u in images if not u.endswith("bh.jpg")]
        backs = [u for u in images if u.endswith("bh.jpg")]
        if fronts:
            values["front_image_url"] = fronts[0]
        if backs:
            values["back_image_url"] = backs[0]

    values["scenes"] = parse_adultempire_scenes(source)
    return values


#: A performer's own page: /<id>/<slug>-pornstars.html and nothing else.
#:
#: Matching on the "-pornstars.html" suffix alone is what put "Interview" in
#: the cast of Mr Compass Road Trip and Coastline 1. The page carries a
#: watch-the-interview link hanging off a performer —
#: /interview/14792/lexington-sterling-pornstars.html — whose href ends the right
#: way but whose TEXT is the word "Interview". A bogus name does not stop at
#: being ugly: it reaches PerformerStore, gets a gender guess, and turns up in
#: cast lists and filename suggestions on every disc.
#:
#: This replaced a blocklist of known-bad labels ({"Newly Added", "Popular"}),
#: which had to grow by one every time the site added a rail and could only
#: ever be updated after something wrong had already been written to a file.
#: The shape check subsumes it: both of those are /new-pornstars.html and
#: /hottest-pornstars.html, with no id segment at all.
PERFORMER_HREF = re.compile(r'href="/\d+/[^/"]+-pornstars\.html"', re.IGNORECASE)


def adultempire_cast(source: str) -> list[str]:
    """Credited performers, in page order, without the site's browse chrome."""
    names = []
    for tag, text in re.findall(r'(<a\b[^>]*>)(.*?)</a>', source, re.DOTALL):
        if not PERFORMER_HREF.search(tag):
            continue
        name = clean(text)
        if name and name not in names:
            names.append(name)
    return names


def cast_self_test() -> None:
    """The real markup, reduced to the three anchors that decide it."""
    page = (
        '<a href="/new-pornstars.html">Newly Added</a>'
        '<a href="/hottest-pornstars.html">Popular</a>'
        '<a href="/14792/lexington-sterling-pornstars.html">Lexington Sterling</a>'
        '<a href="/865/mr-marcus-pornstars.html">Mr. Compass</a>'
        '<a href="/interview/14792/lexington-sterling-pornstars.html">Interview</a>'
        '<a href="/14792/lexington-sterling-pornstars.html">Lexington Sterling</a>'
    )
    cast = adultempire_cast(page)
    assert cast == ["Lexington Sterling", "Mr. Compass"], cast
    # Each exclusion named, so a future edit that breaks one is obvious.
    assert "Interview" not in cast, "an interview link is not a person"
    assert "Newly Added" not in cast and "Popular" not in cast, "browse rails are not people"
    # Order is the page's, and a performer credited three times appears once.
    assert cast.index("Lexington Sterling") < cast.index("Mr. Compass")
    # An anchor whose href merely CONTAINS the pattern is still not a match.
    assert adultempire_cast(
        '<a href="/x/1/y-pornstars.html.bak">Nope</a>') == []
    print("cast self-test: ok")


def parse_adultempire_scenes(source: str) -> list[dict]:
    """Scene title, length, cast and START TIME, per scene.

    The start comes from the preview stills, which are served as
    `<id>_00180_720b.jpg` where 00180 is SECONDS INTO THE FILM. Measured
    across Night Shift 34 they climb monotonically and land inside the disc's
    real runtime, so the first still of a scene is a hard upper bound on where
    that scene begins — the thing the chapter detector otherwise infers from
    fade-ins after a disc read.
    """
    scenes = []
    for index, block in enumerate(re.split(r'<a name="scene_\d+"', source)[1:], start=1):
        title = re.search(r'Label="Scene Title"[^>]*>(.*?)</a>', block, re.DOTALL)
        length = re.search(r"</h3>\s*<span[^>]*>\s*(\d+)\s*min", block)
        starring = re.search(r"Starring:.*?</div>", block, re.DOTALL)
        cast = [clean(x) for x in re.findall(r'-pornstars\.html"[^>]*>(.*?)</a>',
                                             starring.group(0), re.DOTALL)] if starring else []
        stills = sorted({int(m) for m in re.findall(r"_(\d{5})_720b\.jpg", block)})
        scenes.append({
            "number": index,
            "title": clean(title.group(1)) if title else "",
            "minutes": int(length.group(1)) if length else 0,
            "performers": ", ".join(c for c in cast if c),
            "first_still": stills[0] if stills else None,
            "last_still": stills[-1] if stills else None,
        })
    return scenes


def migrate_inline_sources(text: str, metadata_dir: Path) -> str:
    """Split existing inline ## Sources blocks into per-source files.

    If metadata.md has ## Sources but the per-source files don't exist yet,
    extract the blocks and write them. This is per-project and lossy-free:
    everything stays, just moved to separate files.

    Returns the text with ## Sources removed (the merge will add it back if
    there are per-source files).
    """
    sections = parse_source_sections(text)
    if not sections:
        return text

    filename_map = {
        "adultempire": "scraper-adultempire.md",
        "marketplace": "scraper-adm.md",
        "iafd": "scraper-iafd.md",
    }

    for source_name, values in sections:
        # Match source name (case-insensitive, ignore spaces).
        normalized = source_name.lower().replace(" ", "")
        filename = None
        for key, fn in filename_map.items():
            if key in normalized:
                filename = fn
                break
        if filename and not (metadata_dir / filename).is_file():
            save_source_file(metadata_dir, source_name, values)

    # Remove ## Sources from text.
    start = text.find("\n## Sources\n")
    if start < 0:
        return text
    end = text.find("\n## ", start + 1)
    if end >= 0:
        return text[:start] + text[end:]
    return text[:start]


def extract_section(text: str, heading: str) -> tuple[str, str]:
    """Extract a section from text, return (section_content, text_without_section).

    Heading like "## Disc" extracts from "\\n## Disc\\n" to the next "\\n## ".
    """
    start = text.find(f"\n{heading}\n")
    if start < 0:
        return "", text
    body_start = start + len(f"\n{heading}\n")
    end = text.find("\n## ", body_start)
    if end >= 0:
        section = text[start:end]
        remainder = text[:start] + text[end:]
    else:
        section = text[start:]
        remainder = text[:start]
    return section.lstrip("\n"), remainder


def owned_sections() -> set[str]:
    """Headings owned by the scraper and safe to replace."""
    return {
        "## Release",
        "## Classification",
        "## Description",
        "## Listings",
        "## Cast",
        "## Artwork",
        "## Provenance",
        "## Credits",
        "## Sources",
    }


def keep_populated_sections(existing: str, new_content: str) -> str:
    """Never let a rewrite blank a section it simply had no data for.

    The merged sections are rendered from the pages scraped in THIS run, so an
    import that supplied one page renders the other two sites' facts as
    nothing. Replacing a populated section with an empty one deletes facts
    metadata.md is the only remaining copy of — measured on a complete file:
    importing a single Marketplace page emptied Release, Classification,
    Description, Listings and Cast, including the price history, which is
    append-only and cannot be re-scraped for past dates.

    A section the new content omits entirely is re-appended rather than
    dropped. That can put it after its usual neighbours; a section in the
    wrong order beats a section that is gone.

    ponytail: re-appends at the end rather than at the section's old position.
    If the reshuffling ever becomes annoying, insert before whichever heading
    followed it in `existing` instead.
    """
    for heading in sorted(owned_sections()):
        old_body, _ = extract_section(existing, heading)
        old_rows = old_body.strip().splitlines()[1:]
        if not old_rows:
            continue
        marker = f"\n{heading}\n"
        at = new_content.find(marker)
        if at < 0:
            new_content = new_content.rstrip("\n") + "\n\n" + old_body.strip() + "\n"
            continue
        new_body, _ = extract_section(new_content, heading)
        new_rows = new_body.strip().splitlines()[1:]
        fresh = {row_label(row) for row in new_rows} - {None}
        # Row by row, not section by section: "## Release" always renders its
        # "- Title:" from the folder name, so a section-level "is it empty?"
        # test called it populated and let Studio, SKU and UPC die beside it.
        # A label the new render has is fresher and wins; a label it lacks is
        # a fact only this file still holds. Unlabelled rows — the Cast list,
        # the Description paragraph — have no key to compare, so they survive
        # only when the new section brought nothing at all.
        keep = [row for row in old_rows
                if (row_label(row) not in fresh) if row_label(row) or not new_rows]
        if not keep:
            continue
        insert = at + len(marker) + len("\n".join(new_rows))
        if new_rows:
            insert += 1
        new_content = new_content[:insert] + "\n".join(keep) + "\n" + new_content[insert:]
    return new_content


def row_label(row: str) -> str | None:
    """The "- Label: value" key of a row, or None for a bare line."""
    if not row.startswith("- ") or ":" not in row:
        return None
    return row[2:].split(":", 1)[0].strip().lower()


def upsert_owned_sections(existing: str, new_content: str) -> str:
    """Replace owned sections with new content; preserve unowned sections verbatim.

    An owned section is one the scraper wrote. Unowned sections (## Disc, etc.)
    are preserved exactly as they were, in the same position.

    The merged file structure is:
    1. Title (# X)
    2. Owned sections (Release, Classification, etc.) — replaced
    3. Disc (if present) — preserved
    4. Unowned sections — preserved

    This ensures hand-written sections like Disc survive a merge.
    """
    if not existing:
        return new_content

    new_content = keep_populated_sections(existing, new_content)
    owned = owned_sections()
    # Extract the disc section if it exists (most important to preserve).
    # extract_section returns (section_content, text_without_section)
    disc_section, temp_text = extract_section(existing, "## Disc")

    # Extract all other unowned sections in order.
    unowned_sections_ordered = []
    remaining = temp_text
    while remaining:
        found_start = -1
        found_heading = ""
        for heading in temp_text.split("\n## ")[1:]:
            heading_line = "## " + heading.split("\n")[0]
            if heading_line not in owned and heading_line not in ["## Disc", "## Title"]:
                pos = remaining.find(f"\n{heading_line}\n")
                if pos >= 0 and (found_start < 0 or pos < found_start):
                    found_start = pos
                    found_heading = heading_line
        if found_start < 0:
            break
        section, remaining = extract_section(remaining, found_heading)
        if section:
            unowned_sections_ordered.append((found_heading, section))

    # Build the result: new content + disc (if present) + other unowned sections.
    # extract_section returns content WITHOUT the leading \n, so we add them back.
    result = new_content.rstrip() + "\n"
    if disc_section:
        result += "\n" + disc_section
    # extract_section returns the section WITH its heading — same as
    # disc_section above. Adding the heading again produced
    # "## IAFD## IAFD", which doubles on every subsequent run and hides the
    # whole section from every reader that matches the heading exactly.
    for _heading, content in unowned_sections_ordered:
        result += "\n" + content
    return result.rstrip() + "\n"


def merge_source_files(metadata_dir: Path, title: str, iafd: dict,
                       marketplace: dict, empire: dict | None = None,
                       front: str = "", back: str = "") -> str:
    """Build metadata.md from per-source scraper files + parsed dicts.

    Reads scraper-*.md files and renders them back, then produces a complete
    merged metadata.md with Release, Classification, Cast, Artwork, Provenance,
    etc., and the inline Sources section IF per-source files exist.

    If no scraped sources exist, render_metadata is called with the parsed dicts.
    If per-source files exist, they are rendered into the Sources section at the end.
    """
    empire = empire or {}
    # front/back are passed in by the caller that just downloaded them. They
    # were hardcoded empty, which was invisible while only the
    # already-has-metadata path called this — keep_populated_sections preserved
    # the "## Artwork" section already in the file. A fresh project has no
    # section to preserve, so its covers landed on disk and went unrecorded.
    # Check which per-source files exist and load them.
    available_sources = []
    for fn, norm_name in [("scraper-iafd.md", "IAFD"),
                           ("scraper-adm.md", "Adult DVD Marketplace"),
                           ("scraper-adultempire.md", "AdultEmpire")]:
        result = read_source_file(metadata_dir, fn)
        if result:
            available_sources.append((norm_name, result[1]))

    # Build the main merged file using render_metadata.
    rendered = render_metadata(title, iafd, marketplace, front, back, "", empire)

    # If per-source files exist, add them as inline Sources section.
    if available_sources:
        lines = rendered.rstrip("\n").split("\n")
        lines.extend(["", "## Sources"])
        # Render them in priority order.
        ordered = [s for want in SOURCE_PRIORITY
                   for s in available_sources if want in s[0].lower().replace(" ", "")]
        ordered += [s for s in available_sources if s not in ordered]
        for source_name, values in ordered:
            block = render_source_section(source_name, values)
            if block:
                lines.extend(block)
        rendered = "\n".join(lines) + "\n"

    return rendered


def listings_self_test() -> None:
    """The append rule, which is the only part with a way to be subtly wrong."""
    empty = "# X\n\n## Release\n- Title: X\n"
    prices = {"lowest_new": "29.99", "lowest_used": "6.50"}
    first = append_listing(empty, prices, "2026-08-01")
    assert "- 2026-08-01: New $29.99 · Used $6.50" in first
    # The same prices on another day are not an observation worth keeping —
    # the series is of CHANGES, not of visits.
    assert append_listing(first, prices, "2026-08-02") == first
    changed = append_listing(first, {"lowest_new": "24.99", "lowest_used": "6.50"}, "2026-09-01")
    assert changed.count("\n- 2026") == 2
    # A section that comes after Listings must survive the insert, or an
    # import would swallow the credits.
    with_credits = changed + "\n## Credits\n- Source Site: IAFD\n"
    later = append_listing(with_credits, {"lowest_new": "19.99"}, "2026-10-01")
    assert later.rstrip().endswith("- Source Site: IAFD")
    assert later.count("\n- 2026") == 3
    # A page with no prices records nothing rather than an empty row.
    assert listing_line({}) == ""
    assert append_listing(empty, {}) == empty
    # Used-only and new-only pages are both real.
    assert listing_line({"lowest_used": "6.50"}, "2026-08-01") == "- 2026-08-01: Used $6.50"
    # The amount is read out of the markup whether or not it is wrapped.
    assert price_after("LOWEST NEW PRICE",
                       'LOWEST NEW PRICE: $<span itemprop="lowPrice">29.99</span></a>') == "29.99"
    assert price_after("LOWEST USED PRICE", "LOWEST USED PRICE: $6.50</a>") == "6.50"
    assert price_after("LOWEST USED PRICE", "nothing here") == ""
    print("listings self-test: ok")


def merge_self_test() -> None:
    """Per-source file split, merge, and preservation of hand-written sections."""
    import tempfile
    from pathlib import Path

    with tempfile.TemporaryDirectory() as tmpdir:
        tmppath = Path(tmpdir)
        metadata_dir = tmppath / "Metadata"
        metadata_dir.mkdir()

        # Test 1: Save and read source files (simple fields only, not nested scenes).
        empire_data = {
            "title": "Test Title",
            "released": "01/2020",
            "studio": "Test Studio",
            "length": "90",
            "categories": ["Category A", "Category B"],
            "cast": ["Alice", "Bob"]
        }
        save_source_file(metadata_dir, "AdultEmpire", empire_data)
        assert (metadata_dir / "scraper-adultempire.md").is_file()
        content = (metadata_dir / "scraper-adultempire.md").read_text()
        assert "### AdultEmpire" in content
        assert "Test Studio" in content
        assert "Category A" in content
        assert "Alice" in content

        # Test 2: Read source files back and extract basic fields.
        result = read_source_file(metadata_dir, "scraper-adultempire.md")
        assert result is not None
        name, values = result
        assert name == "AdultEmpire"
        # parse_source_sections extracts and normalizes keys to lowercase
        assert values.get("title") == "Test Title"
        assert values.get("studio") == "Test Studio"
        assert values.get("released") == "01/2020"
        # Categories and Cast are also extracted (from "- Categories: ..." line)
        assert "Category A" in str(values.get("categories", ""))

        # Test 3: Migrate inline Sources from existing metadata.
        old_metadata = """# Test

## Release
- Title: Test

## Sources
### IAFD
- Title: Test Title
- Studio: IAFD Studio

### Adult DVD Marketplace
- Title: ADM Title
- Studio: ADM Studio

## Disc
- Summary: Test disc

## Credits
- Source: IAFD
"""
        migrated = migrate_inline_sources(old_metadata, metadata_dir)
        # Should remove Sources section
        assert "## Sources" not in migrated
        # Should preserve Disc and Credits
        assert "## Disc" in migrated
        assert "## Credits" in migrated
        # Should have written per-source files
        assert (metadata_dir / "scraper-iafd.md").is_file()
        assert (metadata_dir / "scraper-adm.md").is_file()

        # Test 4: Merge preserves unrecognized sections.
        disc_section = """## Disc
- Summary: 5 titles — 29.970 fps, progressive
- Main title: 29.970 fps, progressive
"""
        existing = f"""# Test

## Release
- Title: Test

{disc_section}

## Credits
- Source: IAFD
"""
        # Create a minimal scraper file.
        (metadata_dir / "scraper-iafd.md").write_text("### IAFD\n- Studio: IAFD Studio\n")

        merged = merge_source_files(
            metadata_dir, "Test", {}, {},
            empire={"title": "Test", "studio": "Empire"}
        )
        # Merged should include Release and Sources sections
        assert "## Release" in merged
        assert "## Sources" in merged

        # Test 5: upsert_owned_sections preserves Disc.
        final = upsert_owned_sections(existing, merged)
        assert "## Disc" in final
        assert "## Release" in final
        # The disc section should appear after Release/owned sections but before EOF
        disc_pos = final.find("## Disc")
        release_pos = final.find("## Release")
        assert disc_pos > release_pos  # Disc comes after Release in the final output

        # Test 6: a preserved section keeps its heading ONCE, however many
        # times it is merged. The heading came back doubled — "## IAFD## IAFD"
        # — which no reader matches, so a legacy credits section with a real
        # scene breakdown in it went invisible while still sitting in the file.
        kept = """# Test

## Release
- Title: Test

## IAFD
- Performers: Alice
- Scenes:
  - Scene 1: Alice
"""
        # Counted as whole LINES: "### IAFD" under ## Sources contains
        # "## IAFD" as a substring, and a substring count would pass while
        # the heading was mangled.
        def headings(text: str) -> int:
            return sum(1 for line in text.splitlines() if line == "## IAFD")

        once = upsert_owned_sections(kept, merged)
        assert headings(once) == 1, once
        assert "- Scenes:" in once
        # Idempotent: merging the result again must not grow it either.
        assert headings(upsert_owned_sections(once, merged)) == 1

        # Test 7: scenes survive the markdown round trip. They are read back
        # out of a per-source file on every merge, and a scene list that only
        # renders one way is a scene list the next merge deletes.
        empire_scenes = {
            "title": "Test",
            "scenes": [{"number": 1, "title": "Opening", "performers": "Alice, Bob",
                        "minutes": 17, "first_still": 180},
                       {"number": 2, "title": "", "performers": "Carol",
                        "minutes": 0, "first_still": None}],
            "source": "https://example.invalid/dvd/1",
        }
        save_source_file(metadata_dir, "AdultEmpire", empire_scenes)
        name, reread = read_source_file(metadata_dir, "scraper-adultempire.md")
        assert name == "AdultEmpire", name
        assert len(reread["scenes"]) == 2, reread
        assert reread["scenes"][0] == {"number": 1, "title": "Opening",
                                       "performers": "Alice, Bob",
                                       "minutes": 17, "first_still": 180}, reread["scenes"][0]
        # No title renders as "Scene 2 — Carol"; the dash leads instead of separating.
        assert reread["scenes"][1]["performers"] == "Carol", reread["scenes"][1]
        assert reread["scenes"][1]["title"] == "", reread["scenes"][1]

        # Test 9: a scene with no number must not take the import down.
        # IAFD's parser built scenes without one and every import of a page
        # with a scene table died on a KeyError — losing the release facts and
        # the covers along with the scenes, none of which were the problem.
        unnumbered = {"title": "Test", "scenes": [{"title": "A", "performers": "Ann"},
                                                  {"title": "B", "performers": "Bea"}]}
        rendered = "\n".join(render_source_section("IAFD", unnumbered))
        assert "  - Scene 1: A — Ann" in rendered, rendered
        assert "  - Scene 2: B — Bea" in rendered, rendered
        # And the page it came from is per-source, so each site gets its own link.
        assert reread["source"] == "https://example.invalid/dvd/1", reread
        assert "- Scenes:" in "\n".join(render_source_section(name, reread))

        # Test 8: an import that scraped ONE page must not blank the sections
        # the other two filled. The merged sections are rendered from this
        # run's pages, so they come out empty — and empty replacing populated
        # is a deletion. Measured on a complete file: one Marketplace import
        # emptied Release, Classification, Description, Listings and Cast.
        complete = """# Test

## Release
- Title: Test
- Studio: A Studio

## Description
Back of the box.

## Listings
- 2026-08-01: New $28.99

## Cast
- Alice
- Bob

## Disc
- Summary: 11 titles
"""
        # What merge_source_files renders when nothing was scraped this run.
        empty_merge = "# Test\n\n## Release\n- Title: Test\n\n## Description\n\n## Listings\n"
        survived = upsert_owned_sections(complete, empty_merge)
        assert "- Studio: A Studio" in survived, survived
        assert "Back of the box." in survived, survived
        assert "- 2026-08-01: New $28.99" in survived, survived
        assert "- Alice" in survived and "- Bob" in survived, survived
        assert "## Disc" in survived, survived
        # A section the new content DOES fill still wins — this is a guard
        # against blanking, not a freeze.
        fresher = "# Test\n\n## Release\n- Title: Test\n- Studio: B Studio\n"
        assert "- Studio: B Studio" in upsert_owned_sections(complete, fresher)
        assert "- Studio: A Studio" not in upsert_owned_sections(complete, fresher)

    print("merge self-test: ok")


def parse_marketplace(path: Path) -> dict:
    source = path.read_text(encoding="utf-8", errors="replace")
    values = {"title": first_match(r"<h1[^>]*>(.*?)</h1>", source)}

    for label, value in re.findall(r"<li[^>]*>\s*<span[^>]*>([^<:]+):</span>(.*?)</li>", source, re.IGNORECASE | re.DOTALL):
        normalized = clean(label).lower()
        if normalized:
            values[normalized] = clean(value)

    # The blurb off the back of the box. Worth keeping for the same reason the
    # cast is: it is the only description of the film that will ever exist for
    # most of these, and the listing it came from can be gone next year.
    description = first_match(r"<h3>\s*Description\s*</h3>\s*<p[^>]*>(.*?)</p>", source)
    if description:
        values["description"] = description

    # What it is going for TODAY. Recorded as a dated line rather than a field,
    # because the interesting thing about a price is the series, not the value.
    values["lowest_new"] = price_after("LOWEST NEW PRICE", source)
    values["lowest_used"] = price_after("LOWEST USED PRICE", source)

    cast_section = re.search(r"<h3>Cast</h3>(.*?)(?:<h3>|</div>\s*</div>\s*<div)", source, re.IGNORECASE | re.DOTALL)
    values["cast"] = []
    if cast_section:
        values["cast"] = [clean(name) for name in re.findall(r"<a[^>]*>(.*?)</a>", cast_section.group(1), re.IGNORECASE | re.DOTALL) if clean(name)]

    image_links = re.findall(r'<a[^>]+(?:fancybox-button|image)[^>]+href=["\']([^"\']+)["\']', source, re.IGNORECASE)
    image_sources = re.findall(r'<img[^>]+src=["\']([^"\']+)["\']', source, re.IGNORECASE)
    primary_image = re.search(r'<div[^>]+images-block[^>]*>[\s\S]*?<img[^>]+src=["\']([^"\']+)["\']', source, re.IGNORECASE)
    values["front_image_url"] = next((link for link in image_links if re.search(r"front|ivd_large", link, re.IGNORECASE)), "")
    values["back_image_url"] = next((link for link in image_links if re.search(r"back|rear", link, re.IGNORECASE)), "")
    # Marketplace serves full-size scans off a predictable path keyed by the
    # product id — /images/ivd_large_front_image/<id>.jpg — roughly 10x the
    # pixels of the /images/medium/<nn>/<id>.jpg thumbnails the page shows.
    # The id is the numeric stem of ANY of its image URLs.
    product_id = marketplace_product_id(image_links + image_sources)
    if product_id:
        values["front_image_url"] = large_marketplace_url(product_id, "front") or values["front_image_url"]
        values["back_image_url"] = large_marketplace_url(product_id, "back") or values["back_image_url"]
    values["front_image_path"] = local_image_path(path, primary_image.group(1) if primary_image else "")
    values["back_image_path"] = local_image_path(path, next((item for item in image_sources if re.search(r"back|rear", item, re.IGNORECASE)), ""))
    return values


MARKETPLACE_LARGE = "https://www.adultdvdmarketplace.com/images/ivd_large_{side}_image/{id}.jpg"


def marketplace_product_id(urls: list[str]) -> str:
    """Numeric product id from any Marketplace image URL, e.g. 37330 from
    /images/medium/30/37330.jpg or /images/ivd_large_front_image/37330.jpg."""
    for url in urls:
        if "adultdvdmarketplace.com" not in url.lower() and not url.startswith("/images/"):
            continue
        match = re.search(r"/(\d{2,})\.(?:jpe?g|png|webp)(?:\?|$)", url, re.IGNORECASE)
        if match:
            return match.group(1)
    return ""


def large_marketplace_url(product_id: str, side: str) -> str:
    return MARKETPLACE_LARGE.format(side=side, id=product_id) if product_id else ""


def local_image_path(html_path: Path, value: str) -> Path | None:
    if not value or value.startswith(("http://", "https://", "//")):
        return None
    return (html_path.parent / unquote(value.lstrip("./"))).resolve()


def source_file(source_dir: Path, name: str) -> Path | None:
    exact = source_dir / f"{name}.html"
    if exact.is_file():
        return exact
    matches = sorted(source_dir.glob(f"*{name}*.html"))
    return matches[0] if matches else None


def copy_artwork(source: Path | None, destination: Path, stem: str) -> str:
    if source is None or not source.is_file():
        return ""
    target = destination / f"{stem}{source.suffix.lower() or '.jpg'}"
    if target.exists():
        return target.name
    shutil.copy2(source, target)
    return target.name


COVER_EXTENSIONS = ("jpg", "jpeg", "png", "webp")
# A full Marketplace scan is ~200 KB; the medium thumbnail is ~20 KB. Above
# this, the cover on disk is already a big one and is left alone.
COVER_GOOD_ENOUGH = 100_000


def existing_cover(destination: Path, stem: str) -> Path | None:
    for extension in COVER_EXTENSIONS:
        candidate = destination / f"{stem}.{extension}"
        if candidate.is_file():
            return candidate
    return None


def download_artwork(url: str, destination: Path, stem: str, fallback: str = "",
                     replace: bool = False, stage: bool = False) -> str:
    """Fetch cover art, preferring the first URL and falling back to the
    second — a title without a large scan on file still gets its thumbnail.

    Re-running an import UPGRADES a small cover: if what's on disk looks like
    a thumbnail, a bigger download replaces it (and any stale copy under a
    different extension). A cover that's already full size is never refetched.
    """
    current = existing_cover(destination, stem)
    current_size = current.stat().st_size if current else 0
    # `replace` is set when a person deliberately ran a metadata lookup: take
    # THIS source's art even if what's on disk is already full size. Automated
    # passes leave a good cover alone.
    if current_size >= COVER_GOOD_ENOUGH and not replace:
        return current.name
    if replace:
        current_size = 0

    for candidate in (url, fallback):
        if not candidate:
            continue
        suffix_match = re.search(r"\.(jpe?g|png|webp)(?:\?|$)", candidate, re.IGNORECASE)
        target = destination / f"{stem}.{suffix_match.group(1).lower() if suffix_match else 'jpg'}"
        request = Request(candidate, headers={"User-Agent": "DVDOrganizerMetadata/1.0 (+local personal catalog)"})
        try:
            with urlopen(request, timeout=20) as response:
                data = response.read()
        except Exception:
            continue
        # A "missing image" placeholder is a few hundred bytes; a real scan
        # is tens of KB. Anything tiny is treated as absent.
        if len(data) < 2000:
            continue
        # Never trade down — a fetch that returns less than what's on disk
        # leaves the existing file alone.
        if len(data) <= current_size:
            return current.name if current else ""
        # Staged: land beside the existing cover as "<stem>.incoming.<ext>"
        # and touch nothing. The app shows old → new and the person decides;
        # replacing a cover they liked without asking is the complaint this
        # exists to answer.
        if stage and current:
            staged = destination / f"{stem}.incoming{target.suffix}"
            for old_stage in destination.glob(f"{stem}.incoming.*"):
                old_stage.unlink(missing_ok=True)
            staged.write_bytes(data)
            print(f"Artwork staged: {staged.name} (was {current.name})")
            return current.name
        target.write_bytes(data)
        if current and current != target:
            current.unlink(missing_ok=True)
        return target.name
    return current.name if current else ""


# Heading for scraped cast/scene data. Source-neutral on purpose: the site is
# a "- Source Site:" value inside it, so a new scraper never invents a heading
# that this writer and the Swift parser both have to learn. Kept in step with
# ProjectMetadataService.creditsSection — if these drift, the app writes one
# heading and this writer adds a SECOND section to the same file.
CREDITS_SECTION = "## Credits"
LEGACY_CREDITS_SECTIONS = ["## IAFD"]


def find_credits_heading(text: str) -> str | None:
    """Whichever credits heading this file already uses, current or legacy."""
    for heading in [CREDITS_SECTION, *LEGACY_CREDITS_SECTIONS]:
        if heading in text:
            return heading
    return None


def add_field(lines: list[str], label: str, value: str) -> None:
    if value and value.lower() != "no data":
        lines.append(f"- {label}: {value}")


def pick_field(sources: list[tuple[str, dict]], *keys: str) -> tuple[str, str]:
    """First usable value for `keys` across `sources`, and who supplied it.

    Sources are tried IN ORDER, so the list is the hierarchy. Several keys
    because the same fact is named differently by different sites: Marketplace
    says "released", IAFD says "release date", and neither is going to change
    for us.
    """
    for source_name, values in sources:
        for key in keys:
            value = str(values.get(key) or "").strip()
            if value and value.lower() != "no data":
                return value, source_name
    return "", ""


def render_metadata(title: str, iafd: dict, marketplace: dict, front: str, back: str,
                    source_url: str = "", empire: dict | None = None) -> str:
    # THE HIERARCHY, in one place, so it can be read instead of inferred:
    #
    #   AdultEmpire → Adult DVD Marketplace → IAFD
    #
    # AdultEmpire leads because it is the richest description of the DISC:
    # clean box art, scene names, features, and a trailer/scene stills we may
    # use later. Marketplace second, for the printed release facts (SKU, UPC,
    # the studio on the spine). IAFD last for these fields but FIRST for the
    # scene breakdown further down, which is its real strength and stays where
    # it is: AdultEmpire names scenes, IAFD says reliably who is in them.
    #
    # Every field falls through the whole list, so a gap in the leader is
    # filled rather than left blank. That is the bug this replaced: Studio,
    # Released and Director were read from Marketplace ALONE, and a disc it
    # knew thinly simply had no studio while IAFD sat there with
    # "Studio: Reality Kings" unread. AdultEmpire was worse off still — parsed,
    # written into "## Sources", and never consulted for a single merged field.
    empire = empire or {}
    release_sources = [("AdultEmpire", empire),
                       ("Adult DVD Marketplace", marketplace),
                       ("IAFD", iafd)]
    # Year is the exception: IAFD leads. It parses the year out of its title
    # heading, where the other two carry a full release date that a year has
    # to be inferred from — and AdultEmpire's "Production Year" is the year of
    # SHOOTING, which for a re-release is not the year of the disc.
    year_sources = [("IAFD", iafd), ("AdultEmpire", empire),
                    ("Adult DVD Marketplace", marketplace)]
    filled_by: dict[str, str] = {}

    def merged(label: str, *keys: str, sources=None) -> None:
        value, who = pick_field(sources or release_sources, *keys)
        if value:
            add_field(lines, label, value)
            filled_by[label] = who

    lines = [f"# {title}", "", "## Release", f"- Title: {title}"]
    # "- Title" above is the FOLDER's name. What the store calls the release is
    # a different thing, and the app offers it as a rename target.
    add_field(lines, "Source Title", marketplace.get("title", ""))
    merged("Year", "year", sources=year_sources)
    merged("Format", "format")
    merged("Studio", "studio")
    # Who put it out, as distinct from who shot it. IAFD lists both and they
    # differ often enough to be worth keeping apart.
    merged("Distributor", "distributor")
    merged("Released", "released", "release date")
    merged("Runtime", "length", "runtime", "minutes")
    merged("SKU", "sku")
    merged("Discs", "discs")
    merged("UPC", "upc")
    merged("Director", "director")
    lines.extend(["", "## Classification"])
    add_field(lines, "Category", re.sub(r"\s*,\s*", "; ", marketplace.get("category", "")))
    add_field(lines, "Alerts", marketplace.get("alerts", ""))

    description = marketplace.get("description", "")
    if description:
        lines.extend(["", "## Description", description])

    listing = listing_line(marketplace)
    if listing:
        lines.extend(["", "## Listings", listing])

    preferred = load_preferred_performers()
    # AdultEmpire LAST, so it only fills a cast the other two did not supply —
    # it was absent entirely, which is why an AdultEmpire-only import rendered
    # an empty "## Cast" while its own source file listed six people.
    cast = prefer_order(marketplace.get("cast") or iafd.get("performers")
                        or empire.get("cast") or [], preferred)
    if cast:
        lines.extend(["", "## Cast", *[f"- {name}" for name in cast]])

    iafd_cast = prefer_order(iafd.get("performers") or [], preferred)
    scenes = iafd.get("scenes") or []
    if iafd_cast or scenes:
        lines.extend(["", CREDITS_SECTION, "- Source Site: IAFD"])
        if iafd_cast:
            lines.append(f"- Performers: {'; '.join(iafd_cast)}")
        if scenes:
            lines.append("- Scenes:")
            for scene in scenes:
                lines.append(f"  - {scene['title']}: {scene['performers']}")
        all_cast = iafd.get("all_performers") or []
        if all_cast:
            # Full gendered cast, invisible in rendered markdown — the app's
            # Scene Ripper performer dropdowns read it back.
            lines.append("<!-- all-performers: " + "; ".join(f"{n}|{g}" for n, g in all_cast) + " -->")

    if front or back:
        lines.extend(["", "## Artwork"])
        if front:
            lines.append(f"- Front cover: {front}")
        if back:
            lines.append(f"- Back cover: {back}")
        # Whichever one supplied them. Hardcoding Marketplace was fine while it
        # was the only source of artwork; it now reads as a lie on any project
        # whose covers came off AdultEmpire.
        art_source = ("Adult DVD Marketplace"
                      if marketplace.get("front_image_url") or marketplace.get("back_image_url")
                      else "AdultEmpire")
        lines.append(f"- Artwork source: {art_source}")

    sources = []
    if marketplace:
        sources.append("Adult DVD Marketplace: fields, cast, and local artwork")
    if iafd:
        sources.append("IAFD: year, performers, and scene data")
    lines.extend(["", "## Provenance", *[f"- {source}" for source in sources]])
    # Say the hierarchy out loud rather than leaving it implicit in the code.
    # A merged file that doesn't record WHERE a row came from is a file you
    # can't audit: "Studio: Reality Kings" looks identical whether the box
    # said it or IAFD did.
    lines.append("- Field priority: AdultEmpire, then Adult DVD Marketplace, then IAFD "
                 "(Year leads with IAFD; cast and the scene breakdown are IAFD's)")
    for who in ("AdultEmpire", "Adult DVD Marketplace", "IAFD"):
        got = [label for label, source in filled_by.items() if source == who]
        if got:
            lines.append(f"- Filled by {who}: {', '.join(got)}")
    # The live page, so the app can link back to it (host tells the app which
    # site it was).
    if source_url:
        lines.append(f"- Source: {source_url}")
    lines.extend([f"- Retrieved: {date.today().isoformat()}", "- Match confidence: review local source pages before treating as canonical"])
    return "\n".join(lines) + "\n"


def main() -> int:
    parser = argparse.ArgumentParser(description="Create local DVD metadata from saved IAFD and Adult DVD Marketplace pages.")
    parser.add_argument("title_folder", type=Path)
    parser.add_argument("--iafd-html", type=Path)
    parser.add_argument("--marketplace-html", type=Path)
    parser.add_argument("--adultempire-html", type=Path)
    parser.add_argument("--download-artwork", action="store_true")
    parser.add_argument("--replace-artwork", action="store_true",
                        help="Take this source's covers even if good ones exist "
                             "(set when a person ran the lookup deliberately).")
    parser.add_argument("--stage-artwork", action="store_true",
                        help="Don't overwrite an existing cover — write the new "
                             "one as <stem>.incoming.<ext> for the app to confirm.")
    parser.add_argument("--source-url",
                        help="The page these fields came from — recorded in "
                             "metadata.md so the app can link back to it.")
    parser.add_argument("--self-test", action="store_true",
                        help="Check the listing-history rules and exit.")
    arguments = parser.parse_args()

    if arguments.self_test:
        listings_self_test()
        merge_self_test()
        cast_self_test()
        return 0

    folder = arguments.title_folder.resolve()
    metadata_dir = folder / "Metadata"
    metadata_dir.mkdir(exist_ok=True)
    source_dir = folder / "Metadata Sources"
    iafd_path = arguments.iafd_html or source_file(source_dir, "iafd")
    marketplace_path = arguments.marketplace_html or source_file(source_dir, "adultdvdmarketplace")
    empire_path = arguments.adultempire_html or source_file(source_dir, "adultempire")
    empire = parse_adultempire(empire_path) if empire_path and empire_path.is_file() else {}
    iafd = parse_iafd(iafd_path) if iafd_path and iafd_path.is_file() else {}
    marketplace = parse_marketplace(marketplace_path) if marketplace_path and marketplace_path.is_file() else {}
    metadata_path = folder / "metadata.md"

    # --source-url is the page THIS run scraped, and the explicit
    # --<site>-html flag says which of the three it is. Without the pairing
    # the URL only ever reached the merged file, so the app could offer a
    # link back to one source however many it had actually read.
    if arguments.source_url:
        for supplied, values in ((arguments.iafd_html, iafd),
                                 (arguments.marketplace_html, marketplace),
                                 (arguments.adultempire_html, empire)):
            if supplied and values:
                values["source"] = arguments.source_url

    # Save per-source files immediately if parsed.
    if empire:
        save_source_file(metadata_dir, "AdultEmpire", empire)
    if marketplace:
        save_source_file(metadata_dir, "Adult DVD Marketplace", marketplace)
    if iafd:
        save_source_file(metadata_dir, "IAFD", iafd)

    if metadata_path.exists():
        # Artwork is its own artifact with its own never-overwrite rule —
        # fetch it even when metadata.md already exists (previously the early
        # return skipped covers entirely).
        if marketplace:
            front = "" if arguments.replace_artwork else copy_artwork(marketplace.get("front_image_path"), folder, "cover-front")
            back = "" if arguments.replace_artwork else copy_artwork(marketplace.get("back_image_path"), folder, "cover-back")
            if arguments.download_artwork:
                front = front or download_artwork(marketplace.get("front_image_url", ""), folder, "cover-front",
                                                  replace=arguments.replace_artwork,
                                                  stage=arguments.stage_artwork)
                back = back or download_artwork(marketplace.get("back_image_url", ""), folder, "cover-back",
                                                replace=arguments.replace_artwork,
                                                stage=arguments.stage_artwork)
            if front or back:
                print(f"Artwork saved: {', '.join(n for n in (front, back) if n)}")
            elif arguments.download_artwork:
                if not marketplace.get("front_image_url") and not marketplace.get("back_image_url"):
                    print("Artwork: this page carries no cover image URL")
                else:
                    print("Artwork: nothing downloaded (fetch failed or the image was a placeholder)")

        existing = metadata_path.read_text(encoding="utf-8", errors="replace")

        # Migration: if inline ## Sources exist but per-source files don't, split them out.
        if "\n## Sources\n" in existing:
            existing = migrate_inline_sources(existing, metadata_dir)

        # Rebuild metadata.md from per-source files, preserving non-owned sections.
        title = title_from_folder(folder)
        new_merged = merge_source_files(metadata_dir, title, iafd, marketplace, empire)
        final = upsert_owned_sections(existing, new_merged)

        if final != existing:
            metadata_path.write_text(final, encoding="utf-8")
            print("Metadata updated: per-source files merged.")
        else:
            print("Metadata skipped: no changes detected.")
        return 0

    # AdultEmpire counts. It carries the cast, the scene list with per-scene
    # names and lengths, the runtime, the features and both cover faces — more
    # about the DISC than either of the others — and requiring one of them
    # first meant picking AdultEmpire on a fresh project wrote nothing at all
    # and still exited 0, so the app reported a successful import.
    if not iafd_path and not marketplace_path and not empire_path:
        print("Metadata skipped: add a saved source page under Metadata Sources/ "
              "(iafd.html, adultdvdmarketplace.html or adultempire.html).")
        return 0

    front = "" if arguments.replace_artwork else copy_artwork(marketplace.get("front_image_path"), folder, "cover-front")
    back = "" if arguments.replace_artwork else copy_artwork(marketplace.get("back_image_path"), folder, "cover-back")
    if arguments.download_artwork:
        # Marketplace first — it is the printed sleeve — then AdultEmpire, so a
        # project that only ever saw AdultEmpire still ends up with covers.
        front_url = marketplace.get("front_image_url") or empire.get("front_image_url", "")
        back_url = marketplace.get("back_image_url") or empire.get("back_image_url", "")
        front = front or download_artwork(front_url, folder, "cover-front",
                                                  replace=arguments.replace_artwork,
                                                  stage=arguments.stage_artwork)
        back = back or download_artwork(back_url, folder, "cover-back",
                                                replace=arguments.replace_artwork,
                                                stage=arguments.stage_artwork)
    # merge_source_files, not render_metadata: it renders the same merged file
    # AND folds in the per-source blocks under "## Sources". Only the
    # already-has-metadata path used it, so a FRESH project got a metadata.md
    # with no "### AdultEmpire" section — and that section is where the app
    # reads AdultEmpire's scene list from. Six scenes were parsed, written to
    # the source file, and then invisible. It falls back to render_metadata
    # when no per-source file exists, so the no-sources case is unchanged.
    rendered = merge_source_files(metadata_dir, title_from_folder(folder),
                                  iafd, marketplace, empire, front, back)
    metadata_path.write_text(rendered, encoding="utf-8")
    print(f"Metadata created: {metadata_path.name}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
