# changelog-generator

A Go tool that fills the upstream changelog section of a build's changelog during a release.
Ported from the [Dynatrace OTel Collector](https://github.com/Dynatrace/dynatrace-otel-collector/tree/main/internal/changelog-generator).

Each build has its own changelog (`CHANGELOG.md` for the full build, `CHANGELOG-slim.md` for the slim build).
`chloggen update` writes a new version section with placeholder comments into each of them. This tool fetches
the upstream `.chloggen/*.yaml` entry files from the upstream "prepare release" PRs, filters them to the components
in one build's manifest, and replaces the placeholders in that build's changelog with the result. It runs once per build.

## Usage

Run it through `make chlog-update`, which runs `chloggen update` and then this tool for both builds:

```sh
# Upstream release: fill the upstream sections with the changes from the upstream PRs
GITHUB_TOKEN=$(gh auth token) make chlog-update VERSION=v1.2.0 UPSTREAM_PRS="\
  https://github.com/open-telemetry/opentelemetry-collector/pull/16476 \
  https://github.com/open-telemetry/opentelemetry-collector-contrib/pull/53518"

# Upgrade across several upstream versions: pass the PRs of every version

# Release without an upstream bump (e.g. a patch release): drops the upstream sections
make chlog-update VERSION=v1.2.1
```

To run it by hand, from this directory:

```sh
# Dry-run: print the generated pieces to stdout without modifying any files
GITHUB_TOKEN=$(gh auth token) go run . -dry-run \
  -manifest ../../manifests/dynatrace-bindplane-otel-collector-slim/manifest.yaml \
  -config config.yaml \
  https://github.com/open-telemetry/opentelemetry-collector/pull/16476 \
  https://github.com/open-telemetry/opentelemetry-collector-contrib/pull/53518
```

### Flags

| Flag | Default | Description |
|------|---------|-------------|
| `-manifest` | `manifests/dynatrace-bindplane-otel-collector/manifest.yaml` | Path to the build's `manifest.yaml` |
| `-config` | `internal/changelog-generator/config.yaml` | Path to allow/denylist config |
| `-changelog` | `CHANGELOG.md` | Path to the build's changelog |
| `-dry-run` | `false` | Print to stdout without modifying files |

The defaults are relative to the repository root and point at the full build.

## How It Works

1. **`chloggen update --version vX.Y.Z`** consumes the distribution's `.chloggen/*.yaml` entries and
   writes a new version section into every changelog in `change_logs` of `.chloggen/config.yaml`, using
   `.chloggen/summary.tmpl`. Each entry goes into the changelogs its `change_logs` field lists. The template
   includes named placeholder comments (`<!-- upstream-version -->`, `<!-- upstream-collector-versions -->`,
   `<!-- upstream-breaking-changes -->`, `<!-- upstream-other-changes -->`) wrapped in
   `<!-- upstream-start -->`/`<!-- upstream-end -->` boundary markers.

2. **This tool** then fills those placeholders in one build's changelog:
   - Reads the build's `manifest.yaml` to build the set of included upstream component IDs.
   - For each supplied PR URL, fetches `.chloggen/*.yaml` files from the PR's **base commit** via
     the GitHub GraphQL API (entries live at the base because the PR deletes them on merge), and
     reads `versions.yaml` from the **head commit** to determine the upstream release version.
   - Filters entries against the component set and the allow/denylist from `config.yaml`.
   - Renders filtered entries into the four placeholder slots and removes the boundary markers.
   - When no PR URLs are provided, removes the entire `<!-- upstream-start -->`…`<!-- upstream-end -->` block.

The full build has more upstream components than the slim build, so its upstream section has more entries.

## Configuration (`config.yaml`)

One config is shared by both builds.

```yaml
# Always include entries for these component identifiers (exact or prefix match).
allowlist:
  - "pkg/ottl"
  - "all"   # entries with component "all" affect every component

# Always exclude. Denylist takes precedence over allowlist and manifest components.
# Supports glob suffix (*) for prefix matching.
denylist:
  - "internal/*"
  - "cmd/*"
```

- **To add a shared package**: add it to `allowlist` (e.g. `pkg/newpackage`).
- **To suppress a component** even if it's in a manifest: add it to `denylist`.

## Component Name Mapping

Component IDs are derived from `manifest.yaml` gomod paths:

| `manifest.yaml` gomod | Upstream `component` ID |
|---|---|
| `go.opentelemetry.io/collector/receiver/otlpreceiver` | `receiver/otlp` |
| `.../receiver/filelogreceiver` | `receiver/filelog` |
| `.../processor/resourcedetectionprocessor` | `processor/resource_detection` |
| `.../extension/storage/filestorage` | `extension/filestorage` |

The type suffix is stripped from the last path segment (e.g. `filelogreceiver` → `filelog`), and the
result is matched against the component lists of the upstream `.chloggen/config.yaml` files, ignoring
underscores. Components that are not upstream (e.g. the dynatrace-bindplane-otel-contrib ones) do not
match and are skipped.

## Running Tests

```sh
cd internal/changelog-generator
go test ./...
```

## Troubleshooting

**`GITHUB_TOKEN` not set / 403 errors**
```sh
export GITHUB_TOKEN=$(gh auth token)
```

**"no valid upstream versions found"**
Each PR must have a `versions.yaml` at its head commit with a valid semver. The tool reads the
version from `module-sets.beta.version` (core) or `module-sets.contrib-base.version` (contrib).

**Entry not appearing in output**
Run with `-dry-run` and check the `info:` lines on stderr. If a component is missing, add it to
`allowlist` in `config.yaml`.
