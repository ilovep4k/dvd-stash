# AGENTS.md

Operating rules for any AI agent working in this repo — Claude, Codex, Cursor,
Gemini, Copilot, whatever comes next. `AGENTS.md` is the cross-tool convention;
`CLAUDE.md` is read automatically by Claude Code and holds the ARCHITECTURE.
This file holds the things that will get you into trouble, which is a different
list and a shorter one.

**Read `CLAUDE.md` before writing code.** It is long and load-bearing: it
explains the five pipelines, where data lives and why, and a dozen traps that
each cost a real failure to learn. This file assumes you have.

---

## The five rules that matter most

### 1. Never write across the library

`/Volumes/DVD/DVDISO` holds **328 real projects** — years of hand-marked scene
boundaries, corrected metadata and chosen cover art. It is not test data and
most of it is not reproducible.

**One project at a time, and only when asked.** No batch renames, no sweeps, no
"while I'm here I'll fix the other 40". If a change would touch many projects,
show a dry run with counts and bytes and let a human say yes. `VaultMigration`
and `tools/optimize-artwork.swift` are the models: preview first, verify after,
never delete before the verify holds.

Reading the library is fine and encouraged — measuring against real data is how
most of the rules in `CLAUDE.md` were found.

### 2. Never interrupt work in flight

A disc rip or an encode can be hours in. Before anything heavy — restarting the
app, competing for the disc, a big filesystem pass:

```bash
pgrep -f '[m]akemkvcon|[H]andBrakeCLI|[f]fmpeg'
```

Bracket form on purpose, so the grep does not match itself. Anything back means
stop.

### 3. No real film titles or performer names, anywhere in this repo

Every title and every person in this codebase is **deliberately synthetic**.
They were all removed on purpose — 36 titles and 24 real people across 42
files. Those are third parties who never agreed to appear in a source tree.

If you need an example, invent one. If you must reference a real disc while
investigating, keep it in your reply to the user — never in a file, a comment,
a fixture, a test, or a commit message.

The check is a plain SUBSTRING search, not a word-boundary one. A replacement
that merely EXTENDS the real name — appending a syllable so "Jane Doe" becomes
"Jane Doerr" — still contains it, and a substring search is what somebody
looking would actually run. Three replacements failed exactly this way and had
to be redone.

### 4. Test headlessly, never by driving the screen

The app exposes HTTP control — `docs/environment.md` has the endpoints, the
token, and how to tell whether it is idle.

**Do not use computer-use or screenshots to test.** The user is usually sitting
at this machine, and driving the pointer fights them for it. They test
hands-on in real time and send screenshots as feedback; that traffic goes one
way.

You have **standing authorization to restart the app** without asking — except
while a rip or encode is running. Check first (rule 2). The permission exists
because the DEBUG self-tests are `assert`s, so verifying a build genuinely
requires running it.

Expect rapid mid-turn feature requests while they click around the live app.
That is normal, not a sign something is wrong.

### 5. Work in your own git worktree

This checkout is live — a human, and sometimes another agent, edit it at the
same time. Working directly in it has already caused: uncommitted work
destroyed by a `git reset`, a half-written file breaking the build for
everyone, and a `git add -A` sweeping someone else's in-progress file into an
unrelated commit.

```bash
git worktree add -b <branch> /tmp/dvd-stash-wt-<n> HEAD
```

In the main checkout, never run `git reset`, `git checkout --`, `git stash`, or
`git add -A` — somebody else's uncommitted work is probably sitting in it.

---

## Before you say you are done

All of these, every time:

```bash
./tools/run-selftests.sh                       # 51 tests, no app launch needed
cd DVDtoMP4 && xcodegen generate && xcodebuild -scheme DVDtoMP4 -configuration Debug build
node tools/check-web-page.js                   # after touching LibraryServer's page
python3 organize-dvd-collection/scripts/metadata-scraper.py --self-test /tmp
python3 tools/find-dead-code.py                # nothing new flagged
```

**`xcodegen generate` is REQUIRED whenever you add a Swift file.** Skipping it
produces "cannot find type in scope", which looks exactly like somebody else's
bug. This has wasted real time twice.

### About the self-tests

In a DEBUG build an `assert` is a **SIGTRAP, not a failing test** — it kills the
app. They have crashed it three times.

So they assert **relationships, never display strings**. `label == "Slide Show"`
tested nothing except that nobody had renamed a word, and when somebody did,
the app died on every chapter rip. **Never add an assert on a label.**

Several fixtures pin a relationship between two names rather than a name: a
short name that must stay a strict prefix of one and a substring of another; a
title that must remain a prefix of its numbered sibling; an apostrophe inside a
word. Renaming one half silently guts the test. If you touch a fixture, check
what it was proving.

---

## Repo facts

- **Local only. There is no remote.** Do not add one, do not push, do not run
  `gh`. This changed on 2026-08-05; anything claiming "the GitHub repo is the
  source of truth" is stale. The backlog lives at `docs/backlog/README.md`.
- **`main` is the only branch and the working branch.** History starts at the
  1.0 root commit — there is deliberately nothing before it.
- Commit identity is repo-local and deliberately neutral.
- Commit messages explain **why**, in prose. Read a few before writing one.
- **One commit per feature.** Worth reconstructing intermediate file states when
  one file spans two features — readable history is wanted here, and splitting
  after the fact is normal (`git diff -U2` + `git apply --cached` works;
  `git add -p` is interactive and unavailable).
- No third-party Swift packages — system frameworks and command-line tools only.

## More than one agent may be working here

A human and sometimes another agent edit this checkout at the same time. That
is why the worktree rule above is not optional: working directly in this
directory has already destroyed uncommitted work three separate ways — a
`git reset`, a `git stash` that silently took another session's changes, and a
`git add -A` that swept an unrelated in-progress file into someone else's
commit.

If you find a branch named `claude/item-*` or `claude/issue-*`, it is leftover
agent work. Check whether its content is already on `main` before assuming it
is needed — one such branch predated a repo-wide change and would have undone
it if merged.

## Where the rest is written down

| | |
|---|---|
| `CLAUDE.md` | Architecture. The five pipelines, where data lives, the traps. Read first. |
| `docs/environment.md` | Machines, paths, split Homebrew prefixes, DNS caveat, how to test headlessly, restart rules. |
| `docs/adr/` | Decisions with their reasoning — the vault threat model is `0002`. |
| `docs/tdarr-integration.md` | Why no scene has ever reached Tdarr. Four blockers, all measured. |
| `docs/backlog/README.md` | Open items. |
| `organize-dvd-collection/SKILL.md` | The folder conventions the scripts enforce. |

## Things that will confuse you if nobody says them

- **The app is gated by an encrypted vault.** With `/Volumes/DVD Vault`
  unmounted, every derived path is nil by design and the app cannot load its
  library. You cannot test the running app without it; build and self-test
  instead, and say so. See `docs/adr/0002-encrypted-vault.md`.
- **The library is on a NAS.** A `stat` costs ~4–5 ms there versus ~0.05 ms
  locally. Before adding any getter that touches the library, ask how often a
  view body calls it. This has frozen the app before.
- **Swift will not tell you a view is never rendered** or a flag is written and
  never read. Four bugs in one afternoon were exactly that. That is what
  `tools/find-dead-code.py` is for; its output is candidates, not verdicts.
- **Scraped sites lie in specific ways.** IAFD strips commas rather than
  escaping them, and draws results with DataTables after load. AdultEmpire
  hangs a "watch the interview" link off a performer whose href looks exactly
  like a performer page. Each of these cost a failed lookup to find and is
  written down where it bit.
