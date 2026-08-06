# Windows Port — Plan

Goal: the same "drop in ISO/folder → rip all titles → contact sheets, scenes,
menus, photos" pipeline on Windows. Nothing here blocks the macOS build; it maps
each macOS-specific piece to a Windows equivalent.

## What ports for free (already OS-agnostic)

- **HandBrakeCLI** — same CLI, same `UserPresets.json`, same flags (`-Z`, `-m`,
  `--cfr`, `--no-multi-pass`). Ships on Windows.
- **ffmpeg / ffprobe** — identical invocations. Windows builds exist.
- **The rip/catalogue logic** — chapter parsing, black-open scene detection,
  mpdecimate photo detection, menu-VOB selection: all pure ffmpeg/ffprobe.

## What needs a Windows equivalent

| macOS piece | Purpose | Windows plan |
|---|---|---|
| SwiftUI app | GUI | Rewrite UI layer. Options: **.NET/WinUI 3 (C#)** — recommended, native + best tooling; or a cross-platform shell (Avalonia/Tauri) to share one codebase. |
| `hdiutil attach` | mount ISO for menu grab | `Mount-DiskImage` (PowerShell) or `libdvdread` reading the ISO directly (no mount). |
| AppKit `contactsheet` tool | draw sheet text (ffmpeg lacks drawtext) | Windows ffmpeg is usually built **with** libfreetype, so `drawtext` works — draw the header in ffmpeg directly, or use System.Drawing/SkiaSharp in C#. |
| `defaults` (UserDefaults) | settings store shared with catalog.sh | Registry or a JSON settings file both the app and a `catalog.ps1`/`catalog.cmd` read. |
| `catalog.sh` (zsh) | post-rip orchestrator | Port to **PowerShell** (`catalog.ps1`) — same ffmpeg calls, same output layout. |
| `open -a` / LaunchServices | queue files into running app | File association + single-instance IPC (named pipe), or a watched-folder drop. |
| `nice` / QoS | low-priority encoding | `start /LOW` or `Process.PriorityClass = BelowNormal`. |
| ad-hoc codesign | run unsigned locally | Authenticode sign, or run unsigned (SmartScreen prompt). |

## Recommended architecture for cross-platform

Keep the **engine** (HandBrake + ffmpeg orchestration, catalogue rules) as a
thin, OS-neutral core invoked the same way on both platforms; only the GUI and
the few OS calls (mount, settings store, file-drop) are platform-specific.

- **Least work, ships fastest:** port `catalog.sh` → `catalog.ps1` and pair it
  with a small WinUI 3 front end. Two UIs, one engine contract.
- **One codebase long-term:** Avalonia (C#) or Tauri (web UI + Rust/JS) so macOS
  and Windows share the GUI too — bigger rewrite, but no double UI maintenance.

## Open questions to settle before starting

1. One shared cross-platform GUI, or a native GUI per OS?
2. Settings format that both the app and the catalogue script read on both OSes
   (JSON file is the clean common denominator — drop `defaults`/Registry).
3. Path/filename handling: Windows reserved chars (`: ? " < > |`) appear in these
   titles/performer names — the filename builder must sanitise per-OS.
