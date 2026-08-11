// Injectable process runner. Every pipeline call goes through a Runner so
// tests script tool output instead of needing makemkvcon/HandBrakeCLI/ffmpeg
// installed — same reason the Swift services take closures for progress.

import { spawn } from 'node:child_process';
import { access, constants } from 'node:fs/promises';
import path from 'node:path';

export interface RunResult { code: number; stdout: string; stderr: string }

export type Runner = (bin: string, args: string[],
                      onLine?: (line: string) => void,
                      signal?: AbortSignal) => Promise<RunResult>;

// Line-buffered on BOTH pipes: HandBrake logs progress to stdout but errors to
// stderr, makemkvcon robot output is stdout — callers just watch lines.
// Progress lines are \r-terminated as often as \n (both tools redraw in place).
//
// `signal` is how cancel actually cancels: spawn() SIGTERMs the child on
// abort and rejects, and a signal that is ALREADY aborted refuses to spawn —
// so a cancelled pipeline's next stage dies before it starts. Without it the
// queue's cancel was a label: the job read "cancelled" while makemkvcon kept
// reading the disc to the end.
export const spawnRunner: Runner = async (bin, args, onLine, signal) => {
  // Resolve through findTool so a docker/launchd process with a bare PATH
  // still finds makemkvcon inside MakeMKV.app or ffmpeg under Homebrew —
  // this is the one choke point every pipeline spawn goes through.
  const resolved = await resolveTool(bin);
  return new Promise((resolve, reject) => {
    const child = spawn(resolved, args, { signal });
    let stdout = '';
    let stderr = '';
    let buf = '';
    const feed = (chunk: string) => {
      buf += chunk;
      const lines = buf.split(/\r\n|\r|\n/);
      buf = lines.pop() ?? '';
      for (const line of lines) if (line) onLine?.(line);
    };
    child.stdout.on('data', (d: Buffer) => { const s = d.toString(); stdout += s; feed(s); });
    child.stderr.on('data', (d: Buffer) => { const s = d.toString(); stderr += s; feed(s); });
    child.on('error', reject);
    child.on('close', code => {
      if (buf) onLine?.(buf);
      resolve({ code: code ?? -1, stdout, stderr });
    });
  });
};

// Where the tools actually live when PATH doesn't say: the Mac app's search
// paths (MakeMKV.app bundle, Homebrew) plus the Linux/NAS spots the docker
// engine uses.
const EXTRA_DIRS = [
  '/Applications/MakeMKV.app/Contents/MacOS',
  '/opt/homebrew/bin',
  '/usr/local/bin',
  '/usr/lib/jellyfin-ffmpeg',
  '/usr/bin',
];

export async function findTool(name: string, dirs?: string[]): Promise<string | null> {
  const search = dirs ?? [
    ...(process.env.PATH ?? '').split(path.delimiter).filter(Boolean),
    ...EXTRA_DIRS,
  ];
  for (const dir of search) {
    const candidate = path.join(dir, name);
    try {
      await access(candidate, constants.X_OK);
      return candidate;
    } catch { /* keep looking */ }
  }
  return null;
}

// Cached per bin name — one filesystem hunt per tool per process, not per
// spawn. A bin found nowhere still attempts the bare name: PATH may resolve
// it at spawn time even when access() couldn't (shims, NixOS, etc.).
const toolCache = new Map<string, Promise<string>>();

function resolveTool(bin: string): Promise<string> {
  let cached = toolCache.get(bin);
  if (!cached) {
    cached = findTool(bin).then(found => found ?? bin);
    toolCache.set(bin, cached);
  }
  return cached;
}
