# GOKZ Prime Gate

This repository packages the `gokz-prime-gate` SourceMod plugin for servers running [GOKZ](https://github.com/KZGlobalTeam/gokz).

The plugin checks joining players for CS2 Prime. Players without Prime are held in spectator while their GOKZ global points are checked, then allowed if they meet the configured threshold or kicked if they do not. Successful Prime and points passes are cached in a zero-configuration SQLite database. It also supports an optional whitelist mode.

## Features

- holds uncached non-Prime players in spectator while checking GOKZ points
- bypasses the Prime check for admins with the `o` flag
- allows non-Prime players with enough GOKZ global rank points
- caches successful Prime and points passes in `addons/sourcemod/data/sqlite/gokz-prime-gate.sq3`
- optional whitelist mode requiring the `p` flag
- generates `cfg/sourcemod/gokz/gokz-prime-gate.cfg`

## Configuration

`gokz_prime_gate_points_threshold` defaults to `50000` and controls the minimum rank points needed in any mode to bypass the Prime requirement.

`gokz_prime_gate_whitelist_enabled` defaults to `0`. When enabled, joining players must have the `p` flag.

The pass cache is automatic and does not require `databases.cfg`. Cached Prime passes skip future SteamWorks checks. Cached points passes skip future live GOKZ point checks only while the stored points still meet the current threshold.

## Requirements

- CS2 server with SourceMod compatibility for this plugin stack
- SourceMod `1.11`
- SteamWorks extension
- Existing GOKZ installation providing `gokz-core` and `gokz-global`

## Layout

- `addons/sourcemod/scripting/gokz-prime-gate.sp` — plugin source
- `addons/sourcemod/scripting/include/gokz/` — minimal version + GOKZ compile shim
- `addons/sourcemod/translations/gokz-prime-gate.phrases.txt` — kick messages
- `cfg/sourcemod/gokz/` — generated config target directory
- `.github/workflows/main.yml` — compile + package workflow

## Local Compile

One simple local compile flow is:

1. Download SourceMod `1.11`.
2. Copy this repository’s `addons` directory into the SourceMod package.
3. Run `spcomp` from `addons/sourcemod/scripting`:

```sh
./spcomp gokz-prime-gate.sp
```

If you prefer, the GitHub Actions workflow in `.github/workflows/main.yml` can be used as the reference build pipeline.

## Release Tags

Pushes to `main` or `master` automatically create a release tag before compiling:

- if no numeric SemVer tag exists, the first tag is `1.0.0`
- if any pushed commit subject matches Conventional Commit `feat:` or `feat(scope):`, the workflow bumps the minor version, e.g. `1.0.1` → `1.1.0`
- otherwise the workflow bumps the patch version, e.g. `1.0.0` → `1.0.1`
- pull requests compile with the short commit SHA instead of creating tags
- manually pushed tags compile with the tag name as the plugin version
- every non-PR release build publishes a GitHub Release with full and upgrade zip assets for `GOKZ_VERSION`
