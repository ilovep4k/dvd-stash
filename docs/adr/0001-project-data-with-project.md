
## Amendment — 2026-08-05

The "disposable local index" this ADR demotes now lives inside the encrypted
vault rather than in Application Support (ADR 0002), and there is no plaintext
fallback: no vault, no index.

Nothing about the decision above changes, and the reason is worth stating,
because it is what makes ADR 0002 affordable. The index is still disposable and
the truth is still with the film — so a lost vault costs a folder re-read of
about ten seconds, not the hundreds of disc reads this ADR was written to
prevent, and not one hand-marked scene boundary. Had per-film data been moved
into the vault as well, losing it would have meant losing exactly what this ADR
exists to protect.
