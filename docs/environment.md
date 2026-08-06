# Environment

The machines, paths and installed-tool quirks this project assumes. Written
down because none of it is discoverable from the code, and every item here has
cost someone time.

## Machines

| | |
|---|---|
| **Dev Mac** | This machine. Has Xcode, so `xcodegen` + `xcodebuild` work. Runs the app for testing. |
| **NAS** | Synology **DS920+** — Intel J4125, Container Manager capable, which is what makes the Docker engine in `docker/` viable. Hosts the library. |
| **Second Mac** | Runs the app without Xcode, built via `./build-clt.sh` (swiftc + ad-hoc codesign, unsandboxed, no asset catalog). |

## Paths

- **Library:** `/Volumes/DVD/DVDISO`, an SMB mount from the NAS. ~328 project
  folders. See `AGENTS.md` for the rules about writing to it — they matter.
- **`@eaDir` directories are Synology's own metadata.** Never touch, never
  delete, never walk into them. Every tool here skips them explicitly.
- **`.part` files in the library are in-flight downloads**, not app leftovers.
  Leave them alone.
- **`.folder_updated.txt`** is a script the user runs on jdownloader to refresh
  folder mtimes. Not ours; do not delete it.

## Homebrew is split across two prefixes

This trips people up because it is not the usual layout:

```
/opt/homebrew/bin/ffmpeg      /opt/homebrew/bin/ffprobe
/usr/local/bin/HandBrakeCLI   /usr/local/bin/lsdvd   /usr/local/bin/vspipe
```

`FFmpegService.findInPath` searches bundle → `/opt/homebrew/bin` →
`/usr/local/bin` → `/usr/bin` for exactly this reason. Do not assume one prefix.

`makemkvcon` is inside the app bundle:
`/Applications/MakeMKV.app/Contents/MacOS/makemkvcon`.

## iafd.com is null-routed on this Mac

Tailscale's DNS adult filter blocks `iafd.com`. IAFD lookups fail with what
looks like a network error until that is unblocked (Tailscale admin DNS config,
or a manual DNS override).

Separately and unrelated: IAFD sits behind Cloudflare, which 403s a plain
`URLSession` request. The app routes through `BrowserSession` — one hidden
WKWebView with a persistent cookie store — to get past it. A `curl` that 403s
proves nothing about whether the app can reach it.

## Testing the app headlessly

The app is gated by an encrypted vault and then a PIN, so a cold launch cannot
be driven from a script. Once it is unlocked and running, two HTTP surfaces
exist:

```bash
# LibraryServer, port 8971. Token lives in the vault, never in this repo.
TOKEN=$(python3 -c "import json;print(json.load(open('/Volumes/DVD Vault/Secrets/secrets.json'))['remoteAccessToken'])")
curl -s "http://127.0.0.1:8971/library?token=$TOKEN"
curl -s "http://127.0.0.1:8971/queue?token=$TOKEN"          # in-flight work
curl -s -X POST "http://127.0.0.1:8971/step?token=$TOKEN&key=<project>&step=full"

# AutomationServer — only when DVDTOMP4_AUTOMATION_PORT is set at launch.
# Launch the Debug build with DVDTOMP4_AUTOMATION_PORT=8973, then:
#   /state /log /reload /scan /chapters /chapter-rip /full-rip /organize
#   /import-metadata /encode-mp4
```

`/step` is POST-only on purpose: a GET route fires from any page's `<img src>`,
so a drive-by page could start an organize.

## Restarting the app

There is **standing authorization to kill and relaunch it** without asking,
with one exception: never while a rip or encode is running.

```bash
pgrep -f '[m]akemkvcon|[H]andBrakeCLI|[f]fmpeg'    # anything back = do not restart
curl -s "http://127.0.0.1:8971/queue?token=$TOKEN" # jobs[] and steps{} empty = idle
```

A pending backlog is fine; a running job is not — a rip is a disc pass measured
in minutes and killing one throws away everything read so far.

The reason the permission exists: the DEBUG self-tests are `assert`s, so a
stale one is a SIGTRAP rather than a failing test. Verifying a build therefore
requires actually running it, and stopping to ask every time blocked
verification of work that was already committed.

**Note:** a restart means the vault passphrase is needed again unless the vault
is still mounted. `pkill` does not run `applicationWillTerminate`, so it leaves
the vault mounted; a real ⌘Q unmounts it.
