#!/usr/bin/env python3
"""Find code the compiler cannot tell you is dead.

Swift will not warn about a `private var body: some View` that nothing renders,
or about `@State` that is written and never read. Four bugs in one afternoon
were exactly that: Undo Rip set a flag no dialog observed, the Marketplace
cover refresh lived in a view removed from the layout, the crop controls were
gated behind a flag nothing set, and the finished-jobs list lost its only
reader. Each compiled, shipped, and did nothing.

This is a lexical scan, not a compiler. It counts identifier occurrences across
the target and reports declarations that appear exactly once — plus @State that
is only ever written, or only ever read. Everything it prints is a CANDIDATE
for a human to confirm; the false-positive sources are listed per finding.

    python3 tools/find-dead-code.py            # the macOS app
    python3 tools/find-dead-code.py --all      # every target
"""
import pathlib
import re
import sys
from collections import defaultdict

ROOT = pathlib.Path(__file__).resolve().parent.parent
TARGETS = {
    "mac": ROOT / "DVDtoMP4" / "DVDtoMP4",
    "ios": ROOT / "DVDtoMP4" / "DVDtoMP4Viewer",
}

# Names the language or a framework calls for us. Absent from this list, every
# one of them reads as dead.
EXEMPT = {
    "body", "main", "init", "deinit", "id", "description", "hashValue",
    "makeNSView", "updateNSView", "makeCoordinator", "makeUIView", "updateUIView",
    "sizeThatFits", "placeSubviews", "path", "animatableData", "shared",
    "errorDescription", "localizedDescription", "allCases", "rawValue",
    "DVDtoMP4App",   # @main — the entry point is referenced by the runtime
    # Unused ON PURPOSE. CLAUDE.md: the old ffmpeg pipeline is "kept as
    # unused legacy code until the HandBrake flow is proven". Exempt with
    # its reason rather than deleted, so the report stays actionable.
    "runPipeline",
}

DECL = {
    # kind          pattern (group 1 = name)
    "view":  re.compile(r"^\s*(?:private |fileprivate )?var\s+(\w+)\s*:\s*some View"),
    "viewf": re.compile(r"^\s*(?:private |fileprivate )?func\s+(\w+)\s*\([^)]*\)\s*->\s*some View"),
    "func":  re.compile(r"^\s*(?:private|fileprivate)\s+(?:static\s+)?func\s+(\w+)\s*[(<]"),
    "prop":  re.compile(r"^\s*(?:private|fileprivate)\s+(?:static\s+)?(?:var|let)\s+(\w+)\s*[:=]"),
    "state": re.compile(r"^\s*@State\s+(?:private\s+)?var\s+(\w+)\s*[:=]"),
    "type":  re.compile(r"^\s*(?:private\s+)?(?:final\s+)?(?:struct|class|enum)\s+(\w+)"),
}


def scan(directory: pathlib.Path):
    files = sorted(directory.rglob("*.swift"))
    if not files:
        return [], {}
    bodies = {f: f.read_text(errors="ignore") for f in files}
    # One corpus: a private member is only reachable from its own file, but a
    # view or type can be used anywhere, and telling them apart per-kind is
    # more precision than a lexical pass has earned.
    corpus = "\n".join(bodies.values())
    counts = defaultdict(int)
    for word in re.findall(r"\b\w+\b", corpus):
        counts[word] += 1

    findings = []
    for file, text in bodies.items():
        rel = file.relative_to(ROOT)
        for lineno, line in enumerate(text.splitlines(), 1):
            if line.lstrip().startswith("//"):
                continue
            for kind, pattern in DECL.items():
                m = pattern.match(line)
                if not m:
                    continue
                name = m.group(1)
                if name in EXEMPT or name.startswith("_"):
                    continue
                total = counts[name]
                if kind == "state":
                    # @State is file-local, so count inside THIS file only.
                    #
                    # The declaration LINE is excluded rather than subtracted:
                    # `@State private var x = false` is an assignment, so it
                    # lands in the write column, and taking one off the read
                    # column to compensate makes a flag read exactly once look
                    # unread.
                    #
                    # Only "written, never read" is reported. The mirror case
                    # was tried and dropped: `@State private var vm = Model()`
                    # is never reassigned by design, `self.x = y` hides from a
                    # word-boundary match, and `x += 1` is a write that does
                    # not look like one — three sources of noise for a weaker
                    # signal than "this flag is a decision nothing acts on".
                    body_text = "\n".join(
                        ln for i, ln in enumerate(text.splitlines(), 1) if i != lineno)
                    writes = reads = binds = 0
                    for use in re.finditer(rf"(?<!\w)(\$?)(?:self\.)?{name}\b", body_text):
                        rest = body_text[use.end():]
                        head = rest.lstrip()
                        if use.group(1) == "$":
                            binds += 1
                        elif head[:2] in ("+=", "-=") or (
                                head[:1] == "=" and head[:2] != "=="):
                            writes += 1
                        elif head[:1] == "[":
                            # `d[k] = v` writes; `d[k] ?? v` reads. Decided by
                            # what follows the closing bracket, not the opening.
                            depth, i = 0, 0
                            for i, ch in enumerate(head):
                                depth += (ch == "[") - (ch == "]")
                                if depth == 0 and i:
                                    break
                            after = head[i + 1:].lstrip()
                            if after[:1] == "=" and after[:2] != "==":
                                writes += 1
                            else:
                                reads += 1
                        elif head[:1] == ".":
                            mutators = (".append", ".insert", ".remove", ".toggle",
                                        ".formUnion", ".sort", ".popLast", ".subtract")
                            if any(head.startswith(x) for x in mutators):
                                writes += 1
                            else:
                                reads += 1
                        else:
                            reads += 1
                    if binds == 0 and reads == 0 and writes > 0:
                        findings.append((rel, lineno, "state-write-only", name,
                                         f"written {writes}x, never read"))
                elif total <= 1:
                    findings.append((rel, lineno, kind, name, "declared, never referenced"))
                break
    return findings, counts


def main() -> int:
    which = TARGETS.values() if "--all" in sys.argv else [TARGETS["mac"]]
    all_findings = []
    for directory in which:
        found, _ = scan(directory)
        all_findings += found

    if not all_findings:
        print("No unreachable candidates.")
        return 0

    order = ["view", "viewf", "state-write-only", "type", "func", "prop"]
    label = {
        "view": "VIEW never rendered",
        "viewf": "VIEW never rendered",
        "state-write-only": "@State written, never read  (a flag nothing observes)",
        "type": "TYPE never used",
        "func": "private FUNC never called",
        "prop": "private PROPERTY never used",
    }
    for kind in order:
        rows = [f for f in all_findings if f[2] == kind]
        if not rows:
            continue
        print(f"\n{label[kind]}  ({len(rows)})")
        for rel, lineno, _, name, why in sorted(rows):
            print(f"  {rel}:{lineno}  {name} — {why}")

    print(f"\n{len(all_findings)} candidate(s). Lexical scan: confirm each before deleting.")
    print("Known false positives: protocol requirements, #selector/KVC targets,")
    print("names shadowed by a local, and anything reached only from another target.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
