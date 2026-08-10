// The contract: what every backend implementation of the DVD Stash routes
// must serve. Checks are RELATIONSHIPS and required shapes, never display
// strings — the same self-test philosophy the Swift app lives by.
//
// The two long-standing wire rules, kept on purpose:
// - `cast` stays an array of STRINGS; new facts arrive as SIBLING keys
//   (the iOS viewer decodes field by field and can't update in lockstep).
// - `/scene-details` is addressed by FILE, so it has no `hasDisc`.

type Check = (payload: any) => string | null;

function required(keys: string[]): Check {
  return payload => {
    for (const key of keys) {
      if (payload == null || !(key in payload)) return `missing key "${key}"`;
    }
    return null;
  };
}

/** Per-route checks. A backend passes when every check returns null. */
export const contract: Record<string, Check[]> = {
  '/library': [
    required(['projects']),
    payload => {
      for (const p of payload.projects ?? []) {
        for (const key of ['key', 'title', 'folder', 'cast', 'scenes']) {
          if (!(key in p)) return `project missing "${key}"`;
        }
        if (!Array.isArray(p.cast) || p.cast.some((c: unknown) => typeof c !== 'string')) {
          return 'cast must stay an array of strings — new facts are SIBLING keys';
        }
        for (const s of p.scenes ?? []) {
          for (const key of ['name', 'path', 'favourite', 'favouriteVia']) {
            if (!(key in s)) return `scene missing "${key}"`;
          }
          if (typeof s.favouriteVia !== 'string') {
            return 'favouriteVia is a string sibling (empty = not credited), answered by the SERVER';
          }
        }
      }
      return null;
    },
  ],
  '/titles': [
    required(['kinds', 'discs']),
    payload => {
      if (!Array.isArray(payload.kinds) || payload.kinds.length === 0) {
        return 'kinds must travel in the payload — a client without them can only draw labels';
      }
      for (const k of payload.kinds) {
        if (typeof k.value !== 'string' || typeof k.label !== 'string') {
          return 'each kind carries value + label';
        }
      }
      for (const d of payload.discs ?? []) {
        for (const t of d.titles ?? []) {
          for (const key of ['index', 'duration', 'chapters', 'kind', 'kindLabel']) {
            if (!(key in t)) return `title missing "${key}"`;
          }
        }
      }
      return null;
    },
  ],
  '/images': [
    required(['folders']),
    payload => {
      for (const f of payload.folders ?? []) {
        if (typeof f.name !== 'string' || typeof f.sub !== 'string') {
          return 'folder carries name + sub';
        }
        for (const e of f.entries ?? []) {
          if (typeof e.name !== 'string') return 'entry carries name';
          if (e.dir !== true && typeof e.path !== 'string') {
            return 'file entries carry path (dirs carry sub)';
          }
        }
      }
      return null;
    },
  ],
  '/plan': [required(['title', 'scenes'])],
  '/files': [
    required(['entries']),
    payload => {
      for (const e of payload.entries ?? []) {
        if (e.dir === true && typeof e.sub !== 'string') return 'dir entries carry sub';
        if (e.dir !== true && typeof e.path !== 'string') return 'file entries carry path';
      }
      return null;
    },
  ],
  '/chapters': [
    required(['scanned', 'title', 'thumbsReady', 'chapters', 'groups']),
    payload => {
      for (const c of payload.chapters ?? []) {
        for (const key of ['index', 'start', 'hasThumb']) {
          if (!(key in c)) return `chapter missing "${key}"`;
        }
      }
      return null;
    },
  ],
  '/scene-details': [
    required(['name', 'project', 'projectKey', 'favourite', 'hasMP4', 'hasMaster']),
    payload => 'hasDisc' in payload
      ? '/scene-details is addressed by FILE — a scene it can be asked about has been cut, so hasDisc must not exist'
      : null,
  ],
  '/performers': [
    required(['performers']),
    payload => {
      for (const p of payload.performers ?? []) {
        if (typeof p.name !== 'string') return 'performer carries name';
      }
      return null;
    },
  ],
  '/favorites': [
    required(['items', 'page', 'pageCount', 'total']),
    payload => {
      for (const item of payload.items ?? []) {
        if (!('starred' in item) || !('via' in item)) {
          return 'a favourite says WHY it is one: starred (hearted) or via (credited)';
        }
      }
      return null;
    },
  ],
  '/queue': [required(['jobs', 'backlog'])],
  '/notices': [required(['notices'])],
  '/log': [required(['entries'])],
};

export interface ContractFailure { route: string; problem: string }

/** Run every check against a payload-per-route map (fixtures or a live server's responses). */
export function check(payloads: Record<string, unknown>): ContractFailure[] {
  const failures: ContractFailure[] = [];
  for (const [route, checks] of Object.entries(contract)) {
    const payload = payloads[route];
    if (payload === undefined) {
      failures.push({ route, problem: 'route not served' });
      continue;
    }
    for (const c of checks) {
      const problem = c(payload);
      if (problem) failures.push({ route, problem });
    }
  }
  return failures;
}

/** Fetch every contracted route from a live server and check it. */
export async function checkServer(baseURL: string,
                                  query: Record<string, string> = {}): Promise<ContractFailure[]> {
  const payloads: Record<string, unknown> = {};
  const qs = new URLSearchParams(query).toString();
  for (const route of Object.keys(contract)) {
    const response = await fetch(`${baseURL}${route}${qs ? `?${qs}` : ''}`);
    if (!response.ok) {
      payloads[route] = undefined;
      continue;
    }
    payloads[route] = await response.json();
  }
  return check(payloads);
}
