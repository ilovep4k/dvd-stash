# Tdarr integration — why no scene has ever been transcoded

Status as of 2026-08-01: **zero DVD scenes have ever been transcoded by Tdarr.**
Not "it works sometimes" — it has never once completed. Three independent
blockers, each confirmed by measurement rather than inferred from a log, plus
one API mistake in our own code.

Written down because every one of these looks like a different problem than it
is, and because `TdarrService` in the app currently believes it is working.

## 1. The Mac Mini cannot read the library (macOS TCC)

`Tdarr_Server` (10.0.0.8, running as user `jabflix`) is denied read access to
the BEELINK volume by macOS privacy protection.

The symptom is misleading: every library scan of `/Volumes/DVD/...` returns
`Files found:0`, which reads as a path or permissions problem in Tdarr. It is
not. A spawned `ffprobe` reads files in the same directory perfectly — a bogus
path errors, a real one returns exact duration and byte size. So the process
CAN read the files; the scanner specifically is being blocked by TCC.

`/Volumes/media` (JARVIS) was consented to earlier and scans normally, which is
what makes the DVD share look uniquely broken.

**Fix:** System Settings → Privacy & Security → Full Disk Access → add
`~/Downloads/Tdarr/Tdarr_Server/Tdarr_Server`, then restart Tdarr.

## 2. The Windows node has no credentials for the share

Node `uW-vmtren` (10.0.0.42, win32) has no access to the DVD share.

The trap: `/Volumes/DVD` is `//scruffy@10.0.0.114/DVD` on host `BEELINK--N100`
— a **different box and a different user** from `//joeyjoejoe99@JARVIS/media`.
The node's working JARVIS credentials do not carry over, and nothing says so.

**Fix, on that node:** `net use \\10.0.0.114\DVD /user:scruffy`

## 3. Path translators are node-side, not server-side

They live in `Tdarr_Node_Config.json` on each node, **not** in the server
database. Editing them through the server API appears to succeed and is inert.

## 4. Our own bug: `scan-individual-file` is probe-only

`TdarrService.enqueue()` has never actually queued anything.

`scan-individual-file` builds a complete file record, returns it, and **never
saves it**. It is a probe endpoint. The call succeeds, the response looks
correct, and nothing is enqueued.

**The correct endpoint** is `scan-files`, with:

```json
{ "mode": "scanFolderWatcher", "arrayOrPath": ["<absolute /Volumes path>"] }
```

## Tdarr API notes

- Writes go through `cruddb` with `mode: "update"` and the payload key `obj`.
- A library `output` of `"."` **REPLACES the source** on a container change.
  What keeps the MKV masters while writing MP4s into `Scenes/` is
  `folderToFolderConversion: true` with
  `folderToFolderConversionDeleteSource: false`.

## Interlaced DVD needs a real deinterlace

No Migz plugin does one, which is the whole reason the stock configurations
produce bad output from this library. The working configuration is
`Tdarr_Plugin_075a_Transcode_Customisable` with `cli: ffmpeg` and:

```
,-map 0:v:0 -map 0:a? -vf bwdif=mode=send_field:parity=auto
 -c:v hevc_nvenc -preset p5 -rc vbr -cq 24 -b:v 0
 -pix_fmt yuv420p -tag:v hvc1 -c:a aac -b:a 192k -movflags +faststart
```

`-tag:v hvc1` is the part that makes HEVC-in-MP4 play in QuickTime. Without it
the file is valid and macOS refuses it, which reads as a corrupt encode.

## Relationship to the app's own MP4 encode

The app already encodes MP4s itself (pipeline 4, `runMP4Encode` →
`HandBrakeService`, using the same imported preset as the disc rips). Tdarr was
intended to move that work off this Mac. Until the blockers above are cleared,
the in-app path is the one that actually works, and "Encode All" in the queue
panel grinds the backlog locally.
