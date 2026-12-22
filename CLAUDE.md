# Working in this repo

## Tests

- While iterating, run only the suite of the plugin you are changing:
  `bash scripts/check.sh <plugin>`. The full run takes about as long as its
  slowest suite, over a minute.
- Run `bash scripts/check.sh` once at the end. It runs every suite, checks the
  manifests against the plugin directories and runs
  `claude plugin validate --strict`. CI runs the same script, but reports the
  `claude` step as SKIP because the runners do not have `claude`.

## Releases

- A plugin's version lives in `plugins/<name>/.claude-plugin/plugin.json`, not in
  `marketplace.json`, so there is only one place to bump it. The feature-crew and
  threat-crew suites also assert the current version, so update that check in the
  same commit.
- Release tags are annotated and look like `<plugin>--v<version>`, for example
  `threat-crew--v0.1.0`, because the plugins are versioned separately in one repo.

## Things that break without an obvious cause

- Do not add a `hooks` key pointing at `hooks/hooks.json` to a `plugin.json`.
  Claude Code loads that file on its own, and the duplicate disables all of the
  plugin's hooks.
- Hooks have to run in the bash 3.2 that macOS ships. Windows is not supported
  yet, but keep hooks working in Git Bash, because support is planned once it
  has been tested. Bash 3.2 rules out bash 4 features such as associative arrays,
  `mapfile` and `${var,,}`.
- Keep every text file LF, as `.gitattributes` sets. A CRLF checkout on Windows
  makes the hook scripts fail with `$'\r': command not found`.
- The six `plugins/feature-crew/agents/feature-builder*.md` files share one prompt
  body and differ only in their frontmatter. Make a prompt change in all six,
  because the suite fails when the bodies differ.
- `plugins/icm-architect/skills/icm-architect/` is vendored from upstream. Put a
  change in `plugins/icm-architect/patches/` and rebuild with that plugin's
  `update.sh`: it replaces the whole folder, so an edit made there directly would
  be lost.
