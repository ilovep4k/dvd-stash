# Marking a film is separate from rendering it

A Disc is read exactly once, into lossless Masters of its Feature and Extras.
Everything after that — defining Scenes, naming them, assigning cast,
reviewing them, favouriting them — happens against those local Masters and
costs no encoding at all. Producing Deliverables is a separate, deferred,
batchable phase that may not even run on this machine.

We chose this because the expensive resources are disc reads and encode time,
and neither should be spent while a person is still making decisions. Cutting
Scenes straight from the Original means re-reading the disc every time a
boundary moves; rendering as you mark means paying for every version of a
decision you later change. Splitting the phases means a whole evening of
marking costs one disc read, and the rendering can be queued in one go
afterwards — on this Mac, or handed to other hardware.

## Consequences

- A Scene is watchable before it is rendered: the player opens the Deliverable
  when one exists, otherwise plays a bounded range of the Master, labelled so
  the two are never confused.
- Scene cuts are `-c copy` and therefore keyframe-bound — about half a second
  on DVD MPEG-2, which is inside the fade most boundaries sit on. Accepted in
  exchange for instant, lossless cutting. Frame-exact trimming would require
  re-encoding and is not offered.
- Masters must outlive marking. The Recycle Bin may not take a Master while any
  of its Scenes lack a Deliverable, or Scenes become unwatchable AND
  unrenderable.
- Titles carry a Role (Feature / Extra / Junk) proposed by the app and visible
  per Title, rather than being dropped by a hidden duration threshold. Ripping
  covers everything not marked Junk. Menus are outside this entirely — they are
  not Titles and are extracted from the Original directly.
- Metadata failure never blocks marking. Without a scene breakdown the app
  still detects boundaries and still cuts; it only lacks performer names, so
  Scenes are delivered as `{Title} ({Year}) - Scene N` and can be renamed later
  from the breakdown, on offer and never silently.
