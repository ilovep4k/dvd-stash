#!/usr/bin/env python3

import argparse
import html
import re
import shutil
from datetime import date
from pathlib import Path
from urllib.parse import unquote
from urllib.request import Request, urlopen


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
    performers_section = re.search(r"<h3>Performers</h3>(.*?)(?:id=[\"']sceneinfo|<div class=[\"']panel panel-default[\"'])", source, re.IGNORECASE | re.DOTALL)
    if performers_section:
        for castbox in re.findall(r'<div\s+class=["\']castbox["\'].*?</div>', performers_section.group(1), re.IGNORECASE | re.DOTALL):
            performer = first_match(r"<a[^>]*>.*?<br\s*/?>(.*?)</a>", castbox)
            if performer and performer not in cast:
                cast.append(performer)
    values["performers"] = cast

    scenes = []
    scene_table = re.search(r'id=["\']sceneinfo["\'][\s\S]*?<tbody>(.*?)</tbody>', source, re.IGNORECASE | re.DOTALL)
    if scene_table:
        for row in re.findall(r"<tr[^>]*>(.*?)</tr>", scene_table.group(1), re.IGNORECASE | re.DOTALL):
            cells = [clean(cell) for cell in re.findall(r"<td[^>]*>(.*?)</td>", row, re.IGNORECASE | re.DOTALL)]
            if len(cells) >= 2 and cells[0]:
                scenes.append({"title": cells[0], "performers": cells[1]})
    values["scenes"] = scenes
    return values


def parse_marketplace(path: Path) -> dict:
    source = path.read_text(encoding="utf-8", errors="replace")
    values = {"title": first_match(r"<h1[^>]*>(.*?)</h1>", source)}

    for label, value in re.findall(r"<li[^>]*>\s*<span[^>]*>([^<:]+):</span>(.*?)</li>", source, re.IGNORECASE | re.DOTALL):
        normalized = clean(label).lower()
        if normalized:
            values[normalized] = clean(value)

    cast_section = re.search(r"<h3>Cast</h3>(.*?)(?:<h3>|</div>\s*</div>\s*<div)", source, re.IGNORECASE | re.DOTALL)
    values["cast"] = []
    if cast_section:
        values["cast"] = [clean(name) for name in re.findall(r"<a[^>]*>(.*?)</a>", cast_section.group(1), re.IGNORECASE | re.DOTALL) if clean(name)]

    image_links = re.findall(r'<a[^>]+(?:fancybox-button|image)[^>]+href=["\']([^"\']+)["\']', source, re.IGNORECASE)
    image_sources = re.findall(r'<img[^>]+src=["\']([^"\']+)["\']', source, re.IGNORECASE)
    primary_image = re.search(r'<div[^>]+images-block[^>]*>[\s\S]*?<img[^>]+src=["\']([^"\']+)["\']', source, re.IGNORECASE)
    values["front_image_url"] = next((link for link in image_links if re.search(r"front|ivd_large", link, re.IGNORECASE)), "")
    values["back_image_url"] = next((link for link in image_links if re.search(r"back|rear", link, re.IGNORECASE)), "")
    values["front_image_path"] = local_image_path(path, primary_image.group(1) if primary_image else "")
    values["back_image_path"] = local_image_path(path, next((item for item in image_sources if re.search(r"back|rear", item, re.IGNORECASE)), ""))
    return values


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


def download_artwork(url: str, destination: Path, stem: str) -> str:
    if not url:
        return ""
    suffix_match = re.search(r"\.(jpe?g|png|webp)(?:\?|$)", url, re.IGNORECASE)
    target = destination / f"{stem}.{suffix_match.group(1).lower() if suffix_match else 'jpg'}"
    if target.exists():
        return target.name
    request = Request(url, headers={"User-Agent": "DVDOrganizerMetadata/1.0 (+local personal catalog)"})
    with urlopen(request, timeout=20) as response:
        target.write_bytes(response.read())
    return target.name


def add_field(lines: list[str], label: str, value: str) -> None:
    if value and value.lower() != "no data":
        lines.append(f"- {label}: {value}")


def render_metadata(title: str, iafd: dict, marketplace: dict, front: str, back: str) -> str:
    lines = [f"# {title}", "", "## Release", f"- Title: {title}"]
    add_field(lines, "Year", iafd.get("year", ""))
    for label in ("Format", "Studio", "Released", "SKU", "UPC", "Director"):
        add_field(lines, label, marketplace.get(label.lower(), ""))
    lines.extend(["", "## Classification"])
    add_field(lines, "Category", re.sub(r"\s*,\s*", "; ", marketplace.get("category", "")))
    add_field(lines, "Alerts", marketplace.get("alerts", ""))

    cast = marketplace.get("cast") or iafd.get("performers") or []
    if cast:
        lines.extend(["", "## Cast", *[f"- {name}" for name in cast]])

    iafd_cast = iafd.get("performers") or []
    scenes = iafd.get("scenes") or []
    if iafd_cast or scenes:
        lines.extend(["", "## IAFD"])
        if iafd_cast:
            lines.append(f"- Performers: {'; '.join(iafd_cast)}")
        if scenes:
            lines.append("- Scenes:")
            for scene in scenes:
                lines.append(f"  - {scene['title']}: {scene['performers']}")

    if front or back:
        lines.extend(["", "## Artwork"])
        if front:
            lines.append(f"- Front cover: {front}")
        if back:
            lines.append(f"- Back cover: {back}")
        lines.append("- Artwork source: Adult DVD Marketplace")

    sources = []
    if marketplace:
        sources.append("Adult DVD Marketplace: fields, cast, and local artwork")
    if iafd:
        sources.append("IAFD: year, performers, and scene data")
    lines.extend(["", "## Provenance", *[f"- {source}" for source in sources], f"- Retrieved: {date.today().isoformat()}", "- Match confidence: review local source pages before treating as canonical"])
    return "\n".join(lines) + "\n"


def main() -> int:
    parser = argparse.ArgumentParser(description="Create local DVD metadata from saved IAFD and Adult DVD Marketplace pages.")
    parser.add_argument("title_folder", type=Path)
    parser.add_argument("--iafd-html", type=Path)
    parser.add_argument("--marketplace-html", type=Path)
    parser.add_argument("--download-artwork", action="store_true")
    arguments = parser.parse_args()

    folder = arguments.title_folder.resolve()
    source_dir = folder / "Metadata Sources"
    iafd_path = arguments.iafd_html or source_file(source_dir, "iafd")
    marketplace_path = arguments.marketplace_html or source_file(source_dir, "adultdvdmarketplace")
    metadata_path = folder / "metadata.md"

    if metadata_path.exists():
        print("Metadata skipped: metadata.md already exists.")
        return 0
    if not iafd_path and not marketplace_path:
        print("Metadata skipped: add saved source pages as Metadata Sources/iafd.html and/or Metadata Sources/adultdvdmarketplace.html.")
        return 0

    iafd = parse_iafd(iafd_path) if iafd_path and iafd_path.is_file() else {}
    marketplace = parse_marketplace(marketplace_path) if marketplace_path and marketplace_path.is_file() else {}
    front = copy_artwork(marketplace.get("front_image_path"), folder, "cover-front")
    back = copy_artwork(marketplace.get("back_image_path"), folder, "cover-back")
    if arguments.download_artwork:
        front = front or download_artwork(marketplace.get("front_image_url", ""), folder, "cover-front")
        back = back or download_artwork(marketplace.get("back_image_url", ""), folder, "cover-back")
    metadata_path.write_text(render_metadata(title_from_folder(folder), iafd, marketplace, front, back), encoding="utf-8")
    print(f"Metadata created: {metadata_path.name}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
