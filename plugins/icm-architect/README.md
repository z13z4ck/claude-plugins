# icm-architect

The [icm-architect](https://github.com/RinDig/icm-architect) skill by RinDig, vendored unchanged except for one patch, so every machine that installs from this marketplace gets it. MIT licensed; the upstream licence is kept in `skills/icm-architect/LICENSE`.

```
/plugin install icm-architect@z13z4ck-plugins
```

Then ask for it: "ICM this", "build me a workspace for X", "map this repo". It is opt-in: no hooks, and feature-crew workers do not use it unless a brief asks.

## Provenance

- Upstream commit: `8bc2f5610d3843b3ffa31a142effe6b6337fef3c`
- Local patch: `skills/icm-architect/scripts/viz.py` pins SRI hashes (`integrity`, `crossorigin`) on the two jsDelivr scripts the generated `viz.html` loads, so a changed CDN file cannot run beside private map data.

To update: copy `SKILL.md`, `LICENSE`, `references/`, `assets/` and `scripts/` from a new upstream commit into `skills/icm-architect/`, re-apply the patch (recompute the hashes if the library versions changed), update the commit above and bump `version` in `.claude-plugin/plugin.json`.
