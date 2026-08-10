# DVD Stash — NAS / Docker deployment

The core is one container: library server + web UI + pipelines. It reads
the SAME library the Mac app reads — projects, `metadata.md`, scan
records, rip choices all live with the films, so the two can share a
library or hand it over entirely.

## Synology (Container Manager)

1. Copy this repo (or just `deploy/` + the built image) to the NAS.
2. `docker compose -f deploy/docker-compose.yml up -d --build`
   — or build elsewhere and `docker save | ssh nas docker load`.
3. Edit the compose volume to your library share and set `STASH_TOKEN`.
4. Open `http://<nas>:8790/?token=<yours>` — the full web UI.

## What runs where

| Feature | In the container |
|---|---|
| Browse, search, scenes, images, files, favourites | ✔ |
| Video streaming (Range requests) | ✔ |
| Scan discs (HandBrakeCLI) | ✔ |
| Encode masters → MP4 (HandBrakeCLI + preset) | ✔ |
| Chapter-group rip | needs `makemkvcon` mounted (EULA — see Dockerfile) |
| Metadata scraping | ✔ (plugins install from your scrapers repo) |

`STASH_READONLY=1` turns every mutating route off — a safe view-only
instance for the phone.

> Note: the image build is not yet CI-verified (no Docker daemon on the
> dev Mac). The compose file is the intended contract; first build on the
> NAS may surface a package-name nit.
