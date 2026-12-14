# Rules for coding agents

This repository is part of the nixlab lab. The rules of the lab apply here in full: [AGENTS.md of tioan/nixlab](https://github.com/tioan/nixlab/blob/main/AGENTS.md) (private repo; the conventions are in its `docs/site/en/project/conventions.md`). Read them first. The list of repos and their areas is `agents/repos.json` there.

What holds only in this repository:

- **Attribution:** commits and PRs made by Kiro carry the title prefix `Kiro: ` and a `kiro-*` branch; no other AI attribution.
- **Issues and handover:** issues of this repo are on the project "nixlab backlog" (fields Agent and Schritt). A PR names its issue with `refs #<n>` and has the sections `## Claude steps`, `## Tested` and `## Not tested`. Work that belongs to nixlab itself is `refs tioan/nixlab#<n>`.
- **Checks and releases:** the README of this repository names how it is built, tested and released. The agent gate (`scripts/kiro-dispatch/gate`) belongs to nixlab and is not available here; say under `## Not tested` what you could not run.
- **Upstream:** contact with other projects goes out through Claude Code only.
