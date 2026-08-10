// Synthetic IFO buffers: hand-built minimal VMG + VTS tables for 2 titles ×
// 3 chapters with known sector values, pinning the exact byte offsets the
// parser reads (the offsets are the whole knowledge).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { parseVMG, parseVTS, frameArgs, looksScrambled } from './ifo.js';

function u8(buf: Uint8Array, o: number, v: number) {
  buf[o] = v;
}
function u16(buf: Uint8Array, o: number, v: number) {
  buf[o] = (v >> 8) & 0xff;
  buf[o + 1] = v & 0xff;
}
function u32(buf: Uint8Array, o: number, v: number) {
  u16(buf, o, (v >>> 16) & 0xffff);
  u16(buf, o + 2, v & 0xffff);
}

test('parseVMG reads TT_SRPT entries', () => {
  const vmg = new Uint8Array(2 * 2048 + 64);
  u32(vmg, 0xc4, 1); // TT_SRPT at sector 1
  const tt = 2048;
  u16(vmg, tt, 2); // two titles
  for (let i = 0; i < 2; i++) {
    const entry = tt + 8 + i * 12;
    u16(vmg, entry + 2, 3); // 3 chapters
    u8(vmg, entry + 6, 1); // VTS 1
    u8(vmg, entry + 7, i + 1); // VTS_TTN
  }
  assert.deepEqual(parseVMG(vmg), [
    { titleNumber: 1, chapters: 3, vtsNumber: 1, vtsTitleNumber: 1 },
    { titleNumber: 2, chapters: 3, vtsNumber: 1, vtsTitleNumber: 2 },
  ]);
});

test('parseVTS follows PTT_SRPT → PGC program map → cell first sector', () => {
  const ifo = new Uint8Array(8192);
  u32(ifo, 0xc8, 1); // PTT_SRPT at sector 1
  u32(ifo, 0xcc, 2); // PGCI at sector 2
  const ptt = 2048;
  const pgcit = 4096;

  u16(ifo, ptt, 2); // two titles in this VTS
  // Chapter lists: (pgcn, pgn) pairs, 4 bytes each, offsets relative to PTT.
  const start1 = 16; // right after the two start-offset slots
  const start2 = start1 + 3 * 4;
  u32(ifo, ptt + 4, start2 + 3 * 4 - 1); // last byte of the table
  u32(ifo, ptt + 8, start1);
  u32(ifo, ptt + 12, start2);
  for (let i = 0; i < 3; i++) {
    u16(ifo, ptt + start1 + 4 * i, 1); // title 1 → PGC 1
    u16(ifo, ptt + start1 + 4 * i + 2, i + 1); // program i+1
    u16(ifo, ptt + start2 + 4 * i, 2); // title 2 → PGC 2
    u16(ifo, ptt + start2 + 4 * i + 2, i + 1);
  }

  // PGCI: PGC offsets (relative to PGCI) at +8 + 8*(pgcn-1) + 4.
  const pgc1 = 256;
  const pgc2 = 1024;
  u32(ifo, pgcit + 8 + 4, pgc1);
  u32(ifo, pgcit + 8 + 8 + 4, pgc2);

  const sectors = [
    [100, 200, 300],
    [1000, 2000, 3000],
  ];
  for (const [n, pgc] of [pgc1, pgc2].entries()) {
    const pmOff = 0x100; // program map: one u8 cell number per program
    const cpOff = 0x110; // cell playback table: 24 bytes per cell
    u16(ifo, pgcit + pgc + 0xe6, pmOff);
    u16(ifo, pgcit + pgc + 0xe8, cpOff);
    for (let cell = 1; cell <= 3; cell++) {
      u8(ifo, pgcit + pgc + pmOff + (cell - 1), cell);
      u32(ifo, pgcit + pgc + cpOff + 24 * (cell - 1) + 8, sectors[n][cell - 1]);
    }
  }

  assert.deepEqual(parseVTS(ifo), [
    { vtsTitleNumber: 1, chapterSectors: [100, 200, 300] },
    { vtsTitleNumber: 2, chapterSectors: [1000, 2000, 3000] },
  ]);
});

test('looksScrambled checks pack start code + PES scramble bits', () => {
  const sector = new Uint8Array(2048);
  sector.set([0x00, 0x00, 0x01, 0xba]);
  sector[0x14] = 0x30;
  assert.equal(looksScrambled(sector), true);

  sector[0x14] = 0x00; // clear sector — decrypted rip
  assert.equal(looksScrambled(sector), false);

  sector[3] = 0xbb; // not a pack header at all
  sector[0x14] = 0x30;
  assert.equal(looksScrambled(sector), false);

  assert.equal(looksScrambled(new Uint8Array(4)), false); // too short
});

test('frameArgs byte-seeks into the concatenated VOB set', () => {
  const args = frameArgs(['VTS_01_1.VOB', 'VTS_01_2.VOB'], 100, 'out.png');
  const seek = args.indexOf('-skip_initial_bytes');
  assert.ok(seek >= 0);
  assert.equal(args[seek + 1], String(100 * 2048)); // byte offset, never a timestamp
  const input = args.indexOf('-i');
  assert.equal(args[input + 1], 'concat:VTS_01_1.VOB|VTS_01_2.VOB');
  assert.ok(args.includes('-frames:v') && args[args.indexOf('-frames:v') + 1] === '1');
  assert.equal(args[args.length - 1], 'out.png');
});
