# @dvdstash/ui — the React port

The canonical web page (`packages/core/web/index.html`, extracted from the
Mac app) is the SPEC: every surface it renders, the React app re-renders
against the same routes, verified by @dvdstash/contracts. Port order:

1. Library sidebar (search, sort, collections, DVDs/Performers toggle)
2. Detail pane (pill row, Starring, Scenes cards with the two-way star)
3. Scene Ripper (chips, auto-detect, rip) — /titles + /chapters + /plan
4. Images flow (same-height tiles, 16:9/24px clamps — the Mac's rule)
5. Files browser, lightbox, favourites grid, queue/notices/log

Until parity, the core serves the canonical page — the product is whole
the entire time. Scaffold with Vite + React + TypeScript when this phase
starts in earnest; keep zero UI logic that belongs to the server (the
viewer is a dumb remote).
