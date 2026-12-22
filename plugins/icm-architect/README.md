# icm-architect

<p align="center">
  <img src="../../assets/icm-architect.svg" alt="You ask (ICM this, map this repo, audit this folder); the icm-architect skill builds or restructures a workspace from three primitives (sequence, shelf, catalog), with a check at every step, producing plain folders and markdown: AGENTS.md, CONTEXT.md, a shared factory, numbered stages and an optional repo map, which pass when an agent with no memory can orient from the files alone" width="100%">
</p>

The [icm-architect](https://github.com/RinDig/icm-architect) skill by RinDig (copyright Jake Van Clief, see the licence), vendored at a pinned upstream commit with the fixes listed below, so every machine that installs from this marketplace gets it. MIT licensed; the upstream licence is kept in `skills/icm-architect/LICENSE`.

```
/plugin install icm-architect@z13z4ck-plugins
```

Then ask for it: "ICM this", "build me a workspace for X", "map this repo". No hooks; Claude loads it when a request matches the skill description ("audit this folder", "what would a change hit" and similar), so it can also be picked up on its own once installed.

Windows is not supported yet: `update.sh` fails there, and the skill has not been tested in a live session.

## Provenance

- Upstream commit: `8bc2f5610d3843b3ffa31a142effe6b6337fef3c` (unchanged upstream since 2026-10-24). `patches/UPSTREAM` records it with the blob id of every vendored file.
- `skills/icm-architect/` is that commit's `SKILL.md`, `LICENSE`, `references/`, `assets/` and `scripts/` with `patches/0001`...`0015` applied in order. Every change to the skill lives in one of those patches; the test suite checks that undoing them gives back upstream file for file.
- Nothing has been sent upstream: the open pull requests below were read there and applied here.

### Adopted upstream pull requests

Each one was read in full before anything was applied; the parts taken make no network calls, run no other programs and write nothing outside the workspace. Each has a check in `tests/run-tests.sh`, except #47's other-drive fallback, which needs Windows; #41's check only shows that skipped folders stay skipped (its gain is speed).

| PR | Title | Author | What we took | Patch |
|---|---|---|---|---|
| [#20](https://github.com/RinDig/icm-architect/pull/20) | fix: scripts pass invented non-Latin quotes, miss links, crash on Python 3.9 | kutzki | Frontmatter reader handles empty values, `>`/`\|` blocks and `-` lists (an empty `status:` took the next line); `links.py` checks titled links and `[ref]:` definitions, skips links in inline code, checks every `consumes:`/`produces:` item; `quotes.py` joins transcript text below its timestamp, keep-out catches Hebrew and Arabic prefixes and ignores vowel marks; Python 3.9 file writes (`index.py` and `viz.py` crashed on macOS's `python3`); `viz.py` escapes `<` in the page data, so a heading can no longer close the script block. Not taken: its quote normalisation (accents ignored), `access_tier` body withholding, DOMPurify, the title rename | 0002 |
| [#33](https://github.com/RinDig/icm-architect/pull/33) | Fix false positives for Chinese and other Unicode quotes | tsetwf-cloud | `quotes.py` keeps letters and marks of every script, so an invented non-Latin quote fails, and a quote with nothing left to check fails. We add NFC and casefold | 0003 |
| [#30](https://github.com/RinDig/icm-architect/pull/30) | Validate link-checker CLI arguments | feidududemeituanlaoshu | `links.py` and `viz.py` take arguments through argparse: a missing ROOT, a file as ROOT, an unknown flag or a flag without its value exits 2 instead of passing with nothing checked or crashing | 0004 |
| [#47](https://github.com/RinDig/icm-architect/pull/47) | Fix script validation, gitignore filtering, Spanish quotes, and offline viz.py | ccbonillo | `quotes.py` fails when ROOT is not a folder; `viz.py` falls back to a `file://` URI instead of crashing when `-o` is on another Windows drive (the page then shows that path as text). Not taken: the offline viewer, `.gitignore` filtering, Spanish negations, `templates/` skipping, the `SKILL.md` step 6 change | 0005 |
| [#40](https://github.com/RinDig/icm-architect/pull/40) | Check relative links in Markdown headings | Edson-Edwin | `links.py` checks links in headings | 0006 |
| [#35](https://github.com/RinDig/icm-architect/pull/35) | Keep example links inside longer Markdown fences | Bortlesboat | `links.py` tracks fence length, so an example inside a longer fence is not checked | 0007 |
| [#41](https://github.com/RinDig/icm-architect/pull/41) | Prune ignored directories before scanning Markdown links | 18515350435 | `links.py` prunes dot, built-in and `--skip` folders while it walks (a large `node_modules/` no longer dominates the run) | 0008 |
| [#42](https://github.com/RinDig/icm-architect/pull/42) | Keep node IDs unique when merging workspace graphs | 18515350435 | `viz.py` keeps both notes, and the link between them, when merged graphs share folder names | 0009 |
| [#44](https://github.com/RinDig/icm-architect/pull/44) | Preserve PDF page references in generated viewer links | Edson-Edwin | `viz.py` keeps a `#page=3` fragment when it rebases an asset link | 0010 |
| [#24](https://github.com/RinDig/icm-architect/pull/24) | core.md: the first line of check.md is the verdict alone | twinkybot | One sentence in `references/core.md` | 0011 |
| [#31](https://github.com/RinDig/icm-architect/pull/31) | Restructure: make the backup check a stop at step 1, not a clause in step 6 | viwe-monai | `SKILL.md` Restructure mode stops at step 1 until the tree is tracked or backed up, and step 5 names the restore point | 0012 |

### Skipped upstream pull requests

- #48: duplicates #30, #40 and #20; its rule that a quote may not start or end with `...` rejects real quotes; its CI and CONTRIBUTING files belong to the upstream repo.
- #22: `--skip FOLDER` already covers build output, and leaving out every gitignored file would also drop live files (stage outputs, private notes) from the check and the graph.
- #39: a CI workflow for the upstream repo; its smoke tests (index, links, viz pipeline; broken link; quote accepted and rejected) are in our suite.
- #46: a marketplace manifest; this repo is the marketplace. Its copies of the skill are byte-identical to upstream.
- #28: a search index that calls `claude -p` to summarise notes; a feature, not a fix, and a model call inside a vendor-neutral skill.
- #17: a static-scanner report and a new SKILL.md section; the viewer risks it describes are fixed here instead.
- #25, #26, #32, #34: new method material (a `maturity:` field, a copies reference, a Write Scope section with runner concepts, file lifecycle policies), not fixes.
- #43, #45: new features (a status script; paged indexes that delete stale pages).
- #36: renames the skill to `icm-architet`, which breaks it.
- #20 and #47, the parts not taken: see the table.

### Local fixes

- `0001-local-sri-cdn-scripts.patch`: SRI hashes (`integrity`, `crossorigin`) on the two jsDelivr scripts the generated `viz.html` loads (cytoscape 3.28.1, marked 12.0.0), so a changed CDN file cannot run beside the map data.
- `0013-local-viz-safe-notes.patch`: `viz.html` treats every note as untrusted, since notes can hold text from transcripts or web research. Raw HTML in a note shows as text (inline tags are lexed as text, so marked 12 never enters its raw state, where text goes out unescaped); links keep only `http(s)`, `mailto` and relative targets, checked on the exact string the browser will read; only relative images load, and a remote one becomes a link, so opening a note sends nothing to a host the note names; the Resource link gets the same check (a file named `javascript:alert(1).md` next to `viz.html` used to run on click); if the safety block did not run (marked failed to load), bodies show as plain text; lookups by note id cannot reach `Object.prototype` (a note named `__proto__` shows an empty body); external links open with `noopener noreferrer`.
- `0014-local-fixes-to-adopted-code.patch`: gaps in code taken from the PRs. `links.py` reads `[ref]: path` with at most a title, and a target that looks like a path, as a reference definition, so a line like `[Sam]: Yes.` stays prose (the cost: `[lic]: LICENSE`, with no slash or extension, goes unchecked, and `[Jo]: v1.2` still reads as a definition); the frontmatter reader takes `-` list items at column 0; backlinks in `viz.html` show the readable id; `quotes.py` strips marks once per file.
- `0015-local-skip-network-paths.patch`: `links.py` and `viz.py` never look up a `//host` or `\\host` target (percent-encoded too), since on Windows the lookup contacts that host and can send the user's credentials. Such links are left unchecked, like web links. With this, generating `viz.html` makes no network calls; viewing it fetches only the two pinned scripts.

`viz.html` holds every note body, `access_tier` or not: share it only where the notes themselves may go.

## Test

```bash
bash plugins/icm-architect/tests/run-tests.sh
```

Builds small workspaces in a temp dir and checks `links.py`, `index.py`, `quotes.py` and `viz.py`, one check per adopted fix, plus the escaping and link rules in the generated `viz.html`, and `update.sh` against a local stand-in for upstream (a clean rebuild, a patch that no longer applies, a build that fails the tests, uncommitted edits). Needs bash, git and Python 3.9 or later. With curl and openssl it also checks that the CDN files still match the pinned SRI hashes, and with node it renders hostile notes through the hash-checked marked; offline, or without those tools, those checks print SKIP.

## Update

```bash
bash plugins/icm-architect/update.sh <40-character upstream commit>
```

Clones upstream, checks out the commit, applies `patches/NNNN-*.patch` in order, runs the test suite on the result, and only then replaces `skills/icm-architect/` and rewrites `patches/UPSTREAM`. A patch that no longer applies stops it, naming the patch, with nothing changed; so does a failing test, or uncommitted edits in `skills/icm-architect/`. To refresh a patch, apply the ones before it to a clone of the new upstream and `git add -A`, redo its change, and write `git diff > patches/NNNN-....patch` (keep its header lines). Then set the commit above and bump `version` in `.claude-plugin/plugin.json`. If upstream moves cytoscape or marked to a new version, recompute the SRI hashes in 0001; 0013 is written for marked 12's renderer API and needs a look on a new major.
