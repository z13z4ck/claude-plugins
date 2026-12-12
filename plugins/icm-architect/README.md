# icm-architect

The [icm-architect](https://github.com/RinDig/icm-architect) skill by RinDig (copyright Jake Van Clief, see the licence), vendored unchanged except for one patch, so every machine that installs from this marketplace gets it. MIT licensed; the upstream licence is kept in `skills/icm-architect/LICENSE`.

```
/plugin install icm-architect@z13z4ck-plugins
```

Then ask for it: "ICM this", "build me a workspace for X", "map this repo". No hooks; Claude loads it when a request matches the skill description ("audit this folder", "what would a change hit" and similar), so it can also be picked up on its own once installed.

## Provenance

- Upstream commit: `8bc2f5610d3843b3ffa31a142effe6b6337fef3c`
- Local patch: `skills/icm-architect/scripts/viz.py` pins SRI hashes (`integrity`, `crossorigin`) on the two jsDelivr scripts the generated `viz.html` loads, so a changed CDN file cannot run beside private map data. This covers the CDN only: upstream still renders note bodies with `marked.parse` into `innerHTML` unsanitised, so a note holding untrusted HTML (from transcripts or web research) can run script in the page.

To update: copy `SKILL.md`, `LICENSE`, `references/`, `assets/` and `scripts/` from a new upstream commit into `skills/icm-architect/`, re-apply the patch (recompute the hashes if the library versions changed), update the commit above and bump `version` in `.claude-plugin/plugin.json`.
