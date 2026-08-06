#!/bin/zsh
# Run every DEBUG self-test in the macOS app, without launching the app.
#
# This exists because in a DEBUG build an `assert` is not a failing test, it is
# a SIGTRAP — the app dies on the spot. Three crashes in this repo have come
# from an assert that nobody could run without opening the app and clicking the
# exact thing that reaches it. That is a terrible feedback loop: you ship the
# crash to find the crash.
#
# So: compile every source EXCEPT the @main entry point, add a driver that
# calls each self-test, and run it at -Onone (asserts live) with -D DEBUG (the
# tests are inside `#if DEBUG`). Under a minute, no Xcode, no window.
#
# The driver is GENERATED from the source, so a self-test added tomorrow is
# picked up without anyone remembering to add it to a list here.
#
#   ./tools/run-selftests.sh
#
set -uo pipefail
cd "$(dirname "$0")/.."

BUILD="${TMPDIR:-/tmp}/dvdstash-selftests"
rm -rf "$BUILD" && mkdir -p "$BUILD/src"

# `find | cp` rather than a glob: sources sit several folders deep and swiftc
# wants them all in one command.
find DVDtoMP4/DVDtoMP4 -name '*.swift' ! -name 'DVDtoMP4App.swift' \
  -exec cp {} "$BUILD/src/" \;

python3 - "$BUILD" <<'PY'
import pathlib, re, sys
build = pathlib.Path(sys.argv[1])
calls = []
# Nearest enclosing declaration wins — every self-test in this app sits either
# directly in its type or in an `extension Type` at the bottom of the file.
owner = re.compile(r'^(?:public |private |internal )?(?:final )?'
                   r'(?:extension|enum|struct|class|actor)\s+(\w+)')
tests = re.compile(r'^\s*static (let|func) (selfTest|\w*[sS]elfTest)\b')
for file in sorted(build.glob('src/*.swift')):
    current = None
    for line in file.read_text(errors='ignore').splitlines():
        if (m := owner.match(line)):
            current = m.group(1)
        elif (m := tests.match(line)) and current:
            kind, name = m.group(1), m.group(2)
            call = f'{current}.{name}()' if kind == 'func' else f'_ = {current}.{name}'
            calls.append((f'{current}.{name}', call))
calls = sorted(set(calls))
body = '\n'.join(f'        run("{label}") {{ {call} }}' for label, call in calls)
(build / 'src' / 'zz_driver.swift').write_text(f'''import Foundation
@main struct SelfTestDriver {{
    static func main() {{
        func run(_ name: String, _ body: () -> Void) {{ body(); print("  ok  \\(name)") }}
{body}
        print("\\nALL {len(calls)} SELF-TESTS PASSED")
    }}
}}
''')
print(f"driver: {len(calls)} self-test(s)")
PY

cd "$BUILD"
if ! swiftc -Onone -D DEBUG -swift-version 5 -sdk "$(xcrun --show-sdk-path)" \
     -target arm64-apple-macos14.0 src/*.swift -o selftests 2>compile.log; then
  echo "BUILD FAILED"; grep -E 'error:' compile.log | head -10; exit 1
fi
# A failed assert traps, so a non-zero exit IS the failure report. The line it
# names is the assert, which is the only thing anyone needs.
./selftests || { echo "\nSELF-TEST FAILED — the line above is the assert"; exit 1; }
