// Scene-file renaming, ported from SceneRename.swift. The scene NUMBER in a
// filename is the join key to the IAFD breakdown: whatever else the name
// says, "Scene 3" means breakdown scene 3, which names the performer.
// Constraints carried over:
//   - The number requires the word "scene"/"sc" beside it, so a series
//     number in the title can't be mistaken for one — "Rolling Thunder 5 -
//     Scene 1" is scene 1, not scene 5.
//   - BTS/behind-the-scenes files carry no scene number and claim nothing.
//   - "/" and ":" are illegal in a filename; ":" also shows as "/" in Finder.

/** Scene number from a filename, or null when it names none. */
export function sceneNumber(filename: string): number | null {
  const stem = filename.replace(/\.[^./]+$/, '');
  for (const pattern of [/\bscene\s*[_\-–]?\s*(\d{1,2})\b/i, /\bsc[_-]?(\d{1,2})\b/i]) {
    const m = pattern.exec(stem);
    if (m) return parseInt(m[1], 10);
  }
  return null;
}

/** "{title} ({year}) - {performer} - Scene N, {res}p.{ext}" — the same
 *  convention the rip pipelines write. Empty parts drop out. */
export function newName(title: string, year: number | null, performer: string,
                        scene: number, res: string, ext: string): string {
  let name = title;
  if (year) name += ` (${year})`;
  if (performer) name += ` - ${performer}`;
  name += ` - Scene ${scene}`;
  if (res) name += `, ${res}p`;
  name = name.replace(/\//g, '-').replace(/:/g, ' -');
  return ext ? `${name}.${ext}` : name;
}
