# ADR 0002 — An encrypted local vault for the app's own data

Status: **Accepted** (built 2026-08-05)
Date: 2026-08-05

Supersedes the "Proposed" draft of this ADR, which was written around a vaguer
requirement ("the data should be private") and recommended a mechanism without
deciding what went inside it. The mechanism survived. The scope did not.

## The threat model, stated properly

Everything below follows from one scenario, and nothing below is defensible
without it:

> The laptop is stolen. The thief knows the macOS login password and logs in.
> They open DVD Stash and hit the PIN. They do not know it and will not brute
> force it. So they go looking in Application Support instead, to find out what
> was in the collection.
>
> **They must find nothing.** One encrypted file, and no way in.

Two things this deliberately does NOT cover:

- **Brute-forcing the PIN.** Four digits is ten thousand guesses. Accepted, and
  it stopped mattering — see "the PIN's demotion" below.
- **The library itself.** The films are on the NAS under names like
  `River Road 7 (2007) - Rin Adler - Scene 1, 480p.mp4`. No amount of encrypting
  this Mac's thumbnails changes that. If the share auto-mounts with a saved
  credential, *that* is the open door and this ADR is a good lock beside it.
  Removing that credential is an operational step, not a code change, and it
  does more for the scenario above than everything here.

## What was actually true when this was written

Measured, not assumed:

| | cost |
|---|---|
| one `stat` on the NAS | ~4–5 ms |
| one `stat` on local disk | ~0.05 ms |
| one directory listing on the NAS | ~13 ms |
| a whole project walked at once | 15–316 ms |

Local is ~100× faster per operation and this app asks a great many tiny
questions, so the data has to be local. `ProjectSnapshot` closed most of the
per-project gap by asking once instead of five hundred times.

And in Application Support, in the clear:

| | what it gave away |
|---|---|
| `library-<hash>.json` | 542 KB. **328 titles with their cast in the search blob.** One file, whole answer. |
| `performers/` | 343 headshots (2026-08-05), filenames are the names |
| `chapter-thumbs/`, `scene-stills/`, `scene-frames/` | decoded frames from the discs |
| `iafd-cache/` | 42 scraped movie pages — titles, years, cast, scene breakdowns |
| `logs/`, `metadata-history/`, `preferred-performers.txt` | titles, names, paths |
| `com.dvd2mp4.DVDtoMP4.plist` | **the Stash API key and the remote-access token, plaintext** |

"The machine indexes it" was already false — `/Volumes/DVD` has Spotlight
disabled and `~/Library` is not content-indexed. What was true, and is the
whole point, is that anyone at the unlocked Mac can open the folder and read it.

## Decision

**An encrypted sparsebundle.** `hdiutil create -type SPARSEBUNDLE -encryption
AES-256 -fs APFS -stdinpass`. Mounted, it is an ordinary fast local volume and
every existing code path works untouched — which matters enormously, because
this app hands file *paths* to ffmpeg, HandBrake, makemkvcon, a Python scraper
and `NSImage`. Unmounted, it is one opaque file.

Rejected: per-file encryption in app code (CryptoKit) — would mean decrypting
to a temp file for each of those consumers, putting the plaintext back on disk
and adding a copy to every read. Rejected: an APFS encrypted volume — same
properties, but it cannot be moved or copied as a file, which is worse for
backup.

### In the vault

Everything the app derives about the collection, plus its credentials:
headshots, chapter frames, scene stills, scene frames, scraped pages, logs, the
library scan cache, the metadata history, the Stash API key and the
remote-access token.

### Not in the vault

`metadata.md`, covers, `rip-choices.json`, `Metadata/scan-*.json`. These travel
with the film — that is ADR 0001's "scan once, ever" — and encrypting them
locally would buy nothing, because they sit beside the film under a descriptive
name.

**This is what makes losing the vault survivable**, and it is the reason we did
not follow Stash's model of putting everything in one database. Stash's "lose
the library file and lose everything" costs a re-scan of files. Here the same
loss costs a folder re-read of about ten seconds — not 328 disc reads, and not
one hand-marked scene boundary, because those live in `rip-choices.json` beside
the film. Choosing to keep per-film data on the NAS is what converts a
catastrophe into an inconvenience.

### No fallback

`LibraryStore.fast` resolved vault → Application Support. That fallback quietly
made the whole feature optional: close the vault and the app rebuilds in the
clear everything you just encrypted. **No vault now means nil**, and callers
degrade. A vault that fails to mount must never silently write plaintext —
that would defeat the entire feature in silence, and the self-test pins it.

### Two secrets, and the PIN's demotion

The vault passphrase is asked for **once per launch** and is the real key. The
4-digit PIN keeps working for ⌘⇧L inside that session, while the vault stays
mounted. Same split as FileVault plus a screen lock: the strong thing once a
day, the quick thing as often as you like.

The Keychain was considered for the passphrase and **rejected on the threat
model, not on ergonomics**: the thief is logged in as the user, so a key the
app can read without asking a human is a key they can read by launching the
app. It would make the vault decorative. (The PIN's own note in `AppLock.swift`
rejects the Keychain for a different reason — the ACL is bound to the code
signature and breaks on every locally-signed rebuild. Both reasons hold.)

Deriving the vault key from the PIN was also considered. It would promote the
PIN from a comparison to a real key, but 10,000 guesses offline against a file
they can copy is not something a KDF cost factor rescues. A separate passphrase
of 8+ characters is the same idea without the fatal parameter.

The knock-on is the good kind: **the PIN no longer protects anything, so its
weakness no longer matters.** Delete `appLockCredential` from UserDefaults and
you get an app with nothing in it.

## Consequences

- **The vault is mandatory.** `VaultGateView` owns the window before the PIN
  screen; with it closed there is no library to draw and the honest thing is to
  say so. First run creates one.
- **Migration moves user data, so it shows you first.** Settings › Security
  lists what is still readable, with file counts and bytes, and moves it on a
  button. Copy → verify by count *and* bytes → delete. Never `moveItem`, which
  is copy+delete internally and can leave you having deleted the only copy.
- **The sweep is exhaustive by construction**, not by a list someone maintains:
  every entry under the app's Application Support folder is moved, and anything
  unrecognised lands in `Adopted/` rather than being left behind.
- **Chapter frames keep their old hashed layout** inside the vault. Their key
  is `sha16(path#title)` where the current scheme keys on the disc name, and
  the two cannot be remapped without every source path — so the directory moves
  wholesale and `legacyCacheDir` follows it. 85 MB of decoded film is not
  re-read off the 154 discs that had frames cached in 2026-08-05.
- **No "Lock Vault" button.** Closing the vault under a running app leaves every
  derived path nil, which looks like the app broke rather than like it locked.
  It closes on quit.
- **`Vault.isMounted` caches for one second.** Every derived path resolves
  through `folder(_:)` and `PerformerStore.headshotURL` asks once per cast
  member per render. A *permanent* memo was rejected: it would go on handing out
  `/Volumes/DVD Vault/…` after an external eject, and writes would land in an
  ordinary folder of that name, in the clear, looking exactly like success.
- **The headless automation harness runs without a vault** and therefore without
  caches. It has no passphrase and should not have one; an environment variable
  holding it would be readable by `ps -E`.
- **Nothing is recoverable without the passphrase**, and the gate says so. What
  is lost is what this Mac can rebuild.
