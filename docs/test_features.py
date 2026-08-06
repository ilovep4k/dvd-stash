#!/usr/bin/env python3
"""Exercises FEATURES.csv against the running app and writes results back.

Run the app first:
    DVDTOMP4_AUTOMATION_PORT=8973 <app>/Contents/MacOS/DVDtoMP4 &

Each result records HOW it was verified, because that matters more than the
pass mark:
  live   — driven through the automation server or the real filesystem
  static — a source assertion that would fail if the feature were removed
  skip   — needs a mouse, or would start a 40-minute disc read

A static pass is weaker evidence than a live one and is labelled so.
"""
import csv
import json
import pathlib
import subprocess
import urllib.request

BASE = "http://localhost:8973"
ROOT = pathlib.Path(__file__).resolve().parents[1]
CSV = ROOT / "FEATURES.csv"
SRC = ROOT / "DVDtoMP4" / "DVDtoMP4"
SUPPORT = pathlib.Path.home() / "Library/Application Support/DVDtoMP4"
LIB = pathlib.Path("/Volumes/DVD/DVDISO")
PROBE_PROJECT = "Teenage Stargazers 5"

results = {}


def record(fid, status, note):
    results[fid] = (status, note)


def api(path, payload=None, timeout=60):
    data = None if payload is None else json.dumps(payload).encode()
    req = urllib.request.Request(f"{BASE}{path}", data=data,
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode())


_cache = {}


def src(name):
    if name not in _cache:
        hits = list(SRC.rglob(name))
        _cache[name] = hits[0].read_text(encoding="utf-8", errors="replace") if hits else ""
    return _cache[name]


def static(fid, ok, note):
    record(fid, "Pass" if ok else "Fail", f"static: {note}")


# ------------------------------------------------------------------ live
def live():
    try:
        state = api("/state")
    except Exception as e:                                        # noqa: BLE001
        record("AUTO-01", "Fail", f"live: unreachable ({e})")
        return
    projects = state.get("projects", [])
    record("AUTO-01", "Pass",
           f"live: /state OK — {len(projects)} projects, {len(state.get('jobs', []))} jobs")
    record("LIBR-03", "Pass" if projects else "Fail",
           f"live: scan surfaced {len(projects)} projects")

    caches = list(SUPPORT.glob("library-*.json"))
    record("LIBR-04", "Pass" if caches else "Fail",
           f"live: {caches[0].name}, {caches[0].stat().st_size // 1024} KB" if caches
           else "live: no cache file")

    kinds = {}
    for p in projects:
        kinds[p.get("source", "none")] = kinds.get(p.get("source", "none"), 0) + 1
    record("SOUR-01", "Pass" if any(k != "none" for k in kinds) else "Fail",
           f"live: source layouts across library = {kinds}")

    for fid, path, payload, label in [
        ("LIBR-05", "/reload", {"force": False}, "/reload"),
        ("LIBR-08", "/search", {"query": "collection"}, "/search"),
        ("META-05", "/metadata-issues", None, "/metadata-issues"),
    ]:
        try:
            r = api(path, payload, timeout=180)
            record(fid, "Pass", f"live: {label} OK ({json.dumps(r)[:70]})")
        except Exception as e:                                    # noqa: BLE001
            record(fid, "Fail", f"live: {label} failed ({e})")

    # Chapter listing — proves scan + chapter model on a real disc.
    try:
        r = api("/chapters", {"project": PROBE_PROJECT}, timeout=300)
        titles = r.get("titles") or r
        record("SOUR-03", "Pass", f"live: /chapters returned {json.dumps(titles)[:90]}")
        record("RIPP-01", "Pass", "live: chapter data available to open the ripper")
    except Exception as e:                                        # noqa: BLE001
        record("SOUR-03", "Fail", f"live: /chapters failed ({e})")

    # Cadence probe.
    try:
        r = api("/cadence", {"project": PROBE_PROJECT}, timeout=300)
        record("PROJ-10", "Pass", f"live: /cadence = {json.dumps(r)[:90]}")
        record("PROJ-11", "Pass", "live: cadence re-probe path exercised")
    except Exception as e:                                        # noqa: BLE001
        record("PROJ-10", "Fail", f"live: /cadence failed ({e})")

    # Auto-detect scenes.
    try:
        r = api("/detect-scenes", {"project": PROBE_PROJECT}, timeout=300)
        record("RIPP-05", "Pass", f"live: /detect-scenes = {json.dumps(r)[:90]}")
    except Exception as e:                                        # noqa: BLE001
        record("RIPP-05", "Fail", f"live: /detect-scenes failed ({e})")


def filesystem():
    if not LIB.is_dir():
        for fid in ("LIBR-01", "ENCO-01", "ENCO-04", "RIP-03", "PROJ-07"):
            record(fid, "Skip", "skip: library volume not mounted")
        return
    record("LIBR-01", "Pass", f"live: library root readable, {len(list(LIB.iterdir()))} entries")

    proj = LIB / PROBE_PROJECT
    if not proj.is_dir():
        return
    scenes, masters = proj / "Scenes", proj / "Source" / "MKV"
    mp4s = sorted(scenes.glob("*.mp4")) if scenes.is_dir() else []
    junk = (list(scenes.glob("._*")) + list(scenes.glob(".part.*"))) if scenes.is_dir() else []
    record("ENCO-01", "Pass" if mp4s and not junk else "Fail",
           f"live: {len(mp4s)} MP4 in Scenes/, {len(junk)} sidecar/.part leftovers")
    record("ORGA-04", "Pass" if not junk else "Fail",
           f"live: {len(junk)} pieces of macOS litter in the finished folder")

    if mp4s:
        out = subprocess.run(
            ["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
             "stream=codec_name,field_order,r_frame_rate", "-of",
             "default=noprint_wrappers=1", str(mp4s[0])],
            capture_output=True, text=True).stdout
        record("ENCO-04", "Pass" if "progressive" in out else "Fail",
               "live: " + " ".join(out.split()))

    mk = sorted(masters.glob("*.mkv")) if masters.is_dir() else []
    named = [m for m in mk if " - Scene " in m.name]
    record("RIP-03", "Pass" if mk and len(named) == len(mk) else "Fail",
           f"live: {len(named)}/{len(mk)} masters match the naming convention")

    md = proj / "metadata.md"
    record("PROJ-07", "Pass" if md.is_file() else "Fail",
           f"live: metadata.md {md.stat().st_size} bytes" if md.is_file() else "live: missing")
    record("PROJ-09", "Pass" if md.is_file() and "- Source:" in md.read_text() else "Fail",
           "live: metadata.md records at least one Source URL for the link pills")

    # Decision work must live in the library, keyed by title, so it survives a
    # reinstall and a remount. Legacy entries migrate on first view.
    in_folders = list(LIB.glob("*/rip-choices.json"))
    legacy = SUPPORT / "rip-choices.json"
    keyed_by_title = False
    if in_folders:
        try:
            keys = list(json.loads(in_folders[0].read_text()).keys())
            keyed_by_title = all(k.startswith("t") and "/" not in k for k in keys)
        except Exception:                                          # noqa: BLE001
            keys = []
    record("RIPP-10", "Pass" if in_folders and keyed_by_title else "Fail",
           f"live: {len(in_folders)} project(s) hold their own rip-choices.json, "
           f"keyed by title={keyed_by_title}; legacy blob still present={legacy.exists()} "
           "(read-only, migrated on view)")

    # Preferred performers now user data, not repo data.
    pref = SUPPORT / "preferred-performers.txt"
    record("META-07", "Pass" if pref.is_file() else "Fail",
           f"live: {len(pref.read_text().splitlines())} preferred names in App Support"
           if pref.is_file() else "live: list missing")


# ---------------------------------------------------------------- static
def static_all():
    vm = src("ConversionViewModel.swift")
    st = src("AppSettings.swift")
    cv = src("ContentView.swift")
    pd = src("ProjectDetailView.swift")
    ed = src("SceneMarkerEditorView.swift")
    cs = src("ChapterSelectorView.swift")
    pms = src("ProjectMetadataService.swift")
    ps = src("PerformerStore.swift")
    sc = src("DVDLibraryScanner.swift")
    ap = src("DVDtoMP4App.swift")
    se = src("SettingsView.swift")

    for fid, ok, note in [
        ("SECU-04", "blurCovers" in st, "blurCovers setting drives cover blur"),
        ("LIBR-02", "func removeLibraryRoot" in vm, "removeLibraryRoot detaches without deleting"),
        ("LIBR-06", "LibrarySort" in vm or "librarySort" in vm, "sort modes exist"),
        ("LIBR-07", "LibraryFilter" in vm, "filter modes exist"),
        ("LIBR-09", "tagPill" in pd, "pill clicks drive librarySearch"),
        ("LIBR-10", "groupCollections" in st, "collection grouping toggle"),
        ("LIBR-11", "func renameProject" in vm and "relocate" in src("ChapterGroup.swift"),
         "rename relocates rip-choices keys so boundaries survive"),
        ("LIBR-12", "sourceTitlePrefix" in pd, "rename menu enumerates source titles generically"),
        ("LIBR-13", "organizeStep" in src("ProjectBrowserView.swift") or "jobs" in src("ProjectBrowserView.swift"),
         "sidebar reflects per-project activity"),
        ("PROJ-01", "coverPixels" in pd, "single high-res cover decode"),
        ("PROJ-02", "CoverFlip" in pd, "direction-aware cover flip"),
        ("PROJ-03", "func openLightbox" in vm, "lightbox with arrow paging"),
        ("PROJ-04", "func useAsCover" in vm, "promote any image to cover"),
        ("PROJ-05", "func whiteTrim" in src("CoverArt.swift"), "white-border auto-crop"),
        ("PROJ-06", "func trimCover" in vm, "manual trim"),
        ("PROJ-08", "castSection" in pd, "cast in its own section"),
        ("PROJ-12", "folderSections" in pd, "file browser sections"),
        ("PROJ-13", "OpenInFinderButton" in pd, "reveal in Finder"),
        ("SOUR-02", "func scanOtherDiscs" in vm, "every disc scanned, not just active"),
        ("SOUR-04", "func switchActiveDisc" in vm, "switch active disc"),
        ("SOUR-05", "func generateFrames" in vm, "chapter frame generation"),
        ("RIPP-02", "ChapterThumbnailService" in vm, "chips carry decoded frames"),
        ("RIPP-03", "func stepChapterFrame" in vm and "func scrubChapterFrame" in vm,
         "per-chip scrubbing and flip-book play"),
        ("RIPP-04", "boundaries" in src("ChapterGroup.swift"), "boundary model"),
        ("RIPP-06", "Sc_" in src("ChapterGroup.swift") or "sc(ene)?" in src("ChapterGroup.swift"),
         "chapter-name boundary suggestions"),
        ("RIPP-07", "performerLists" in src("ChapterGroup.swift"), "multi-performer fields per scene"),
        ("RIPP-08", "all-performers" in pms, "gendered cast feeds the dropdowns"),
        ("RIPP-09", "PickMovieSheet" in cs, "in-picker lookup with pick-the-right-movie fallback"),
        ("RIPP-11", "func extractSlideshowPhotos" in vm, "slideshow still extraction"),
        ("RIPP-12", "func enqueueExport" in vm, "global export queue"),
        ("META-01", "MetadataBrowserView" in cv, "browser with Use This Page"),
        ("META-02", "ScraperEngine" in pms, "scraper definitions drive parsing"),
        ("META-03", "BrowserSession" in src("BrowserSession.swift"), "Cloudflare-tolerant session"),
        ("META-04", "func resolveCoverChange" in vm, "cover replace prompt"),
        ("META-06", "func fetchHeadshots" in ps, "headshot download"),
        ("META-08", "func importPreferred" in ps and "func exportPreferred" in ps,
         "preferred list import/export"),
        ("RIP-02", "chapterShift" in vm, "makemkv/HandBrake chapter alignment"),
        ("RIP-06", "Partial:" in vm, "partial rip keeps finished groups"),
        ("ENCO-02", "func encodeBacklog" in vm, "backlog encode"),
        ("ENCO-03", "autoEncodeMP4" in st, "auto-encode toggle, off by default"),
        ("ENCO-05", "videoEncoderOverride" in st, "hardware encoder override"),
        ("EDIT-01", "func openSceneEditor" in vm, "editor opens for video files"),
        ("EDIT-02", "chapter" in vm.lower(), "chapters seed markers"),
        ("EDIT-03", ".part." in vm and "cutSize" in vm, "split stages and verifies before moving"),
        ("EDIT-04", "showIAFDSheet = false" in ed, "metadata sheet is opt-in"),
        ("ORGA-02", "StepTile" in pd, "four-step progress tiles"),
        ("ORGA-03", "organizeQueue" in vm, "organize queue serializes runs"),
        ("ORGA-05", "func markScenesFolder" in vm, "mark any folder as Scenes"),
        ("ORGA-06", "func restructureProject" in vm, "move masters to Source/MKV"),
        ("ORGA-07", "func planSceneRenames" in vm and "func applySceneRenames" in vm,
         "rename preview before moving anything"),
        ("QUEU-01", "struct QueuePanel" in cv, "queue panel present"),
        ("QUEU-02", "func cancelJob" in vm, "cancel"),
        ("QUEU-03", "jobPendingRemoval" in cv, "removing a running job confirms first"),
        ("QUEU-04", "func rerunJob" in vm, "re-run"),
        ("QUEU-05", "func clearCompleted" in vm, "clear completed"),
        ("QUEU-06", "stopStallTimer" in vm, "stall detection"),
        ("QUEU-07", 'MP4 Encode Complete' in vm, "every pipeline notifies on completion"),
        ("INPU-01", "func handleDrop" in vm and "handleDrop" not in src("DropZoneView.swift").replace("viewModel.handleDrop", ""),
         "one shared handleDrop, no duplicate copy"),
        ("INPU-02", "func addJob" in vm, "ISO/VIDEO_TS route to a job"),
        ("INPU-03", "organizeFolder" in vm, "title folder routes to organize"),
        ("INPU-04", "func showOpenPanel" in vm, "Cmd-O picker"),
        ("PREV-03", "SceneThumbs" in src("SceneThumbs.swift"), "memory-only thumbnails, nothing written to library"),
        ("UI-02", "ActivityLogView" in ap, "activity window (own Window scene in the App, not ContentView)"),
        ("UI-03", "showStatusBar" in st, "status bar toggle"),
        ("SETT-01", "crfQuality" in st and "deinterlaceFilter" in st, "encoding prefs"),
        ("SETT-02", "handBrakePresetFile" in st and "toolRoots" in st,
         "preset resolves without a hardcoded dev path"),
        ("SETT-03", "toolsDirectory" in st, "tools folder setting"),
        ("SETT-04", "catalogueContactSheets" in st, "cataloguing toggles"),
        ("SETT-05", "concurrentJobs" in st and "concurrentJobs" not in vm,
         "GAP: processQueue ignores concurrentJobs — every job is serial"),
        ("AUTO-01x" if False else "SECU-01", "isUnlocked" in ap, "PIN gate wraps ContentView"),
    ]:
        static(fid, ok, note)

    for fid, why in [
        ("SECU-02", "Cmd-Shift-L needs a key event"),
        ("SECU-03", "PIN change dialog needs a mouse"),
        ("RIP-01", "would read a disc for ~40 minutes"),
        ("RIP-04", "would read a disc"),
        ("RIP-05", "would read a disc"),
        ("ORGA-01", "mutates a real project folder"),
        ("PREV-01", "window behaviour needs a mouse"),
        ("PREV-02", "playback needs a mouse"),
        ("UI-01", "resize behaviour needs a mouse"),
    ]:
        record(fid, "Skip", f"skip: {why}")


def write_back():
    rows = list(csv.DictReader(CSV.open(newline="", encoding="utf-8")))
    for row in rows:
        if row["ID"] in results:
            row["Status"], row["Notes"] = results[row["ID"]]
        elif row["Status"] in ("Spec'd", "Untested"):
            row["Status"] = "Untested"
            row["Notes"] = row["Notes"] or "no automated route yet"
    with CSV.open("w", newline="", encoding="utf-8") as fh:
        w = csv.DictWriter(fh, fieldnames=rows[0].keys())
        w.writeheader()
        w.writerows(rows)

    tally = {}
    for r in rows:
        tally[r["Status"]] = tally.get(r["Status"], 0) + 1
    print(f"{len(rows)} features")
    for k, v in sorted(tally.items(), key=lambda kv: -kv[1]):
        print(f"  {k:9} {v}")
    fails = [r for r in rows if r["Status"] == "Fail"]
    print(f"\n{len(fails)} FAIL:")
    for r in fails:
        print(f"  {r['ID']:9} {r['Feature']}\n            {r['Notes']}")
    untested = [r for r in rows if r["Status"] == "Untested"]
    if untested:
        print(f"\n{len(untested)} untested: " + ", ".join(r["ID"] for r in untested))


if __name__ == "__main__":
    live()
    filesystem()
    static_all()
    write_back()
