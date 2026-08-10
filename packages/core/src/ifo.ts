// DVD IFO chapter-offset parser, ported from ChapterThumbnailService.swift.
//
// A chapter's first frame comes from the disc's own IFO tables (title → PGC
// program → cell → first sector), so the frame really is the chapter's first
// GOP, not a bitrate-estimated seek: ffmpeg's timestamp seek is unusable on
// VOBs because their PTS resets per cell. Sector numbers are absolute within
// the title-set VOB space (VTS_nn_1…9 concatenated, split at 1 GB boundaries).
//
// All table offsets are big-endian; a DVD sector is 2048 bytes.

const SECTOR = 2048;

export interface ChapterCell {
  title: number;
  chapter: number;
  vts: number;
  pgc: number;
  cellFirstSector: number;
}

// -- Byte helpers (bounds-checked big-endian reads) --------------------------

function byte(d: Uint8Array, o: number): number {
  if (o < 0 || o >= d.length) throw new Error(`IFO parse: offset ${o} out of range`);
  return d[o];
}

function be16(d: Uint8Array, o: number): number {
  return (byte(d, o) << 8) | byte(d, o + 1);
}

function be32(d: Uint8Array, o: number): number {
  // >>> 0 keeps a top-bit sector count unsigned.
  return ((be16(d, o) << 16) | be16(d, o + 2)) >>> 0;
}

// -- VMG (VIDEO_TS.IFO) ------------------------------------------------------

/**
 * Parse the VMG ifo (VIDEO_TS.IFO bytes) → global title list.
 *
 * 0xC4 (be32): sector of TT_SRPT, the title search pointer table.
 * TT_SRPT: +0 (be16) title count; entries start at +8, 12 bytes each:
 *   +2 (be16) chapter (PTT) count, +6 (u8) VTS number the title lives in,
 *   +7 (u8) title number WITHIN that VTS (VTS_TTN).
 */
export function parseVMG(
  buffer: Uint8Array,
): { titleNumber: number; vtsNumber: number; vtsTitleNumber: number; chapters: number }[] {
  const tt = be32(buffer, 0xc4) * SECTOR;
  const titleCount = be16(buffer, tt);
  const titles = [];
  for (let i = 0; i < titleCount; i++) {
    const entry = tt + 8 + i * 12;
    titles.push({
      titleNumber: i + 1,
      chapters: be16(buffer, entry + 2),
      vtsNumber: byte(buffer, entry + 6),
      vtsTitleNumber: byte(buffer, entry + 7),
    });
  }
  return titles;
}

// -- VTS (VTS_xx_0.IFO) ------------------------------------------------------

/**
 * Parse a VTS ifo (VTS_xx_0.IFO bytes) → per-title chapter first sectors.
 *
 * Header: 0xC8 (be32) sector of PTT_SRPT (part-of-title search pointer
 * table), 0xCC (be32) sector of PGCI (program chain information table).
 *
 * PTT_SRPT: +0 (be16) VTS title count; +4 (be32) last byte of the table;
 * +8 a be32 start offset (relative to the table) per title. Each title's
 * chapter list is (pgcn be16, pgn be16) pairs, 4 bytes per chapter, running
 * to the next title's start offset (last title: lastByte + 1).
 *
 * PGCI: +8 + 8*(pgcn-1) + 4 (be32) offset of PGC n relative to the table.
 * PGC: +0xE6 (be16) program-map offset, +0xE8 (be16) cell-playback-table
 * offset, both relative to the PGC. Program map is one u8 cell number per
 * program; cell playback entries are 24 bytes with the cell's first sector
 * at +8 (be32).
 */
export function parseVTS(buffer: Uint8Array): { vtsTitleNumber: number; chapterSectors: number[] }[] {
  const ptt = be32(buffer, 0xc8) * SECTOR;
  const pgcit = be32(buffer, 0xcc) * SECTOR;
  const vtsTitleCount = be16(buffer, ptt);
  const lastByte = be32(buffer, ptt + 4);
  const titles = [];
  for (let ttn = 1; ttn <= vtsTitleCount; ttn++) {
    const startOff = be32(buffer, ptt + 8 + 4 * (ttn - 1));
    const endOff = ttn < vtsTitleCount ? be32(buffer, ptt + 8 + 4 * ttn) : lastByte + 1;
    const chapterTotal = Math.max(0, Math.floor((endOff - startOff) / 4));
    const chapterSectors: number[] = [];
    for (let i = 0; i < chapterTotal; i++) {
      const pgcn = be16(buffer, ptt + startOff + 4 * i);
      const pgn = be16(buffer, ptt + startOff + 4 * i + 2);
      if (pgcn < 1) continue;
      const pgc = pgcit + be32(buffer, pgcit + 8 + 8 * (pgcn - 1) + 4);
      const pmOff = be16(buffer, pgc + 0xe6);
      const cpOff = be16(buffer, pgc + 0xe8);
      const cellNr = byte(buffer, pgc + pmOff + (pgn - 1));
      if (cellNr < 1) continue;
      chapterSectors.push(be32(buffer, pgc + cpOff + 24 * (cellNr - 1) + 8));
    }
    titles.push({ vtsTitleNumber: ttn, chapterSectors });
  }
  return titles;
}

// -- ffmpeg invocation -------------------------------------------------------

/**
 * ffmpeg args to decode one frame at a chapter's first sector. The seek is a
 * BYTE offset (sector * 2048) into the concatenated VTS VOB set
 * (`concat:VTS_nn_1.VOB|…`), mirroring the Swift service — never a timestamp.
 */
export function frameArgs(vobPaths: string[], sector: number, outPng: string): string[] {
  return [
    '-nostdin',
    '-loglevel',
    'error',
    '-skip_initial_bytes',
    String(sector * SECTOR),
    '-i',
    'concat:' + vobPaths.join('|'),
    '-map',
    '0:v:0',
    '-frames:v',
    '1',
    '-y',
    outPng,
  ];
}

/**
 * True when a 2048-byte sector shows the CSS scramble bit: MPEG pack start
 * code (00 00 01 BA) plus the PES scrambling-control bits (byte 0x14 & 0x30).
 * Library ISOs are decrypted rips, so a scrambled sector means direct frame
 * reads would be garbage and the disc is refused.
 */
export function looksScrambled(sector: Uint8Array): boolean {
  return (
    sector.length >= 0x15 &&
    sector[0] === 0x00 &&
    sector[1] === 0x00 &&
    sector[2] === 0x01 &&
    sector[3] === 0xba &&
    (sector[0x14] & 0x30) !== 0
  );
}
