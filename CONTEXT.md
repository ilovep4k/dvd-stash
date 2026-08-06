# DVDtoMP4

A library manager for a personal DVD collection: it reads discs, records what
is on them, lets a person mark where each scene begins and ends, and produces
watchable files. One folder per title on a NAS is the database.

## Language

### The three copies of a film

**Original**:
The disc exactly as it came — an ISO or a VIDEO_TS tree. Never modified, never
regenerated, kept forever.
_Avoid_: Source (ambiguous — see below), disc image, rip

**Master**:
A lossless MKV of one whole title, decrypted and remuxed from the Original,
carrying its chapters. Regenerable from the Original at any time, so it is a
cache rather than an archive.
_Avoid_: Rip, intermediate, lossless copy

**Deliverable**:
The finished MP4 of a single Scene. The thing actually watched, and the only
copy the remote viewers can play.
_Avoid_: Export, output, final

### Where things live

**Project**:
One folder for one title, named `{Title} - {Performer(s)}`. Holds every copy of
that film plus its metadata, artwork and history.
_Avoid_: Movie, album, item

**Source**:
The folder inside a Project holding one Disc's Original and its Masters. A
multi-disc set has one Source folder per Disc.
_Avoid_: Media folder — and note this is a LOCATION, not a copy; the copy at the
root of it is the Original.

**Disc**:
One physical disc's worth of content. A two-disc set is two Discs and therefore
two Sources, each independently scanned and ripped.
_Avoid_: Volume, side

### Marking up a film

**Scene**:
A named span of the Feature — one or more consecutive Chapters — with credited
performers and at most one Deliverable. A Scene exists as soon as it is defined,
before anything is encoded: it can be watched, renamed and favourited while it
is still only a start and an end. Only Features have Scenes; an Extra is
delivered whole.
_Avoid_: Segment, clip, chapter group

**Chapter**:
A boundary the disc itself declares. Chapters are evidence used to guess where
Scenes begin; they are not Scenes.
_Avoid_: Marker

**Title**:
One whole program on a Disc, as the disc structures it. A Disc holds several:
usually one Feature plus Extras and junk. Titles are what a Scan finds; they are
not Scenes.
_Avoid_: Track, item

**Feature**:
The Title that is the film itself — the one divided into Scenes.
_Avoid_: Main title, main movie

**Extra**:
A Title kept whole rather than divided: behind-the-scenes, interview, trailer,
photo gallery. Delivered to `Scenes/Extras/` under its own name, never numbered
as a Scene.
_Avoid_: Featurette, bonus, special feature

**Junk**:
A Title nobody wants — studio logo, warning card, or a phantom playlist over
cells another Title already covers. Recorded by the Scan so the decision is
visible, never ripped by default.
_Avoid_: Filler, garbage

**Role**:
What a Title is for — Feature, Extra or Junk. Proposed by the app from duration
and structure, shown for every Title, and overridable per Title. Replaces a
hidden duration threshold, so nothing is ever skipped without saying so.

**Menu**:
The disc's navigation video, wanted for its artwork rather than its content. Not
a Title at all — it lives in the disc's menu domain (`VTS_xx_0.VOB`) and is
extracted directly from the Original, so no Role or duration rule applies to it.
_Avoid_: Title, intro

**Auto-detect**:
Proposing Scene starts without a person — from a black first frame, or from
chapter names that already number the scenes. Always a proposal, never the
final answer.

### The project's own records

**Metadata**:
The folder inside a Project holding everything the app has learned or been told
about that title — scans, scraper results, scene choices, and the images derived
from them. It travels with the Project, so moving a Project into a collection
folder never costs it anything.
_Avoid_: Cache, sidecar, app data — and note the distinction from `metadata.md`,
which is one file of film facts, not the whole record.

**Scan**:
What one Disc says about itself — its titles, their durations, and their chapters.
A property of the Disc, not of the app, so it is recorded once and never asked
for again unless the Original changes.
_Avoid_: Probe, disc info, title list

**Assets**:
Images the app generated rather than downloaded — chapter thumbnails, frame
grabs. Regenerable, kept because regenerating them costs a disc read.
_Avoid_: Thumbnails (too narrow), cache

### Lifecycle

**Recycle Bin**:
Where a Master goes when its Scenes have all been delivered. Contents can be
restored or emptied by hand, and are removed automatically after 30 days. Lives
on the same volume as the Project so that binning is a rename, not a copy.
_Avoid_: Trash (that is the system's, and holds unrelated things), archive
