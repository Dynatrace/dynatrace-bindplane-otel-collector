# changelog-generator

A Go tool that fills the upstream changelog section in `CHANGELOG.md` during a release.

`make chlog-update` (via `chloggen`) generates a new version section with placeholder comments.
This tool fetches the upstream `.chloggen/*.yaml` entry files from the upstream "prepare release" PRs,
filters them to components included in this distribution, and replaces those placeholders with real content.

## Usage

```sh
# Upstream release: fill placeholders with content from the upstream PRs
GITHUB_TOKEN=$(gh auth token) ./bin/changelog-generator \
  https://github.com/open-telemetry/opentelemetry-collector/pull/14515 \
  https://github.com/open-telemetry/opentelemetry-collector-contrib/pull/45836

# Multi-version upgrade: pass all upstream PR URLs
GITHUB_TOKEN=$(gh auth token) ./bin/changelog-generator \
  https://github.com/open-telemetry/opentelemetry-collector/pull/14515 \
  https://github.com/open-telemetry/opentelemetry-collector-contrib/pull/45836

# Distro-only release (no upstream bump): removes the upstream placeholder section entirely
GITHUB_TOKEN=$(gh auth token) ./bin/changelog-generator

# Dry-run: print the generated pieces to stdout without modifying any files
GITHUB_TOKEN=$(gh auth token) ./bin/changelog-generator -dry-run \
  https://github.com/open-telemetry/opentelemetry-collector/pull/14515 \
  https://github.com/open-telemetry/opentelemetry-collector-contrib/pull/45836
```

### Flags

| Flag | Default | Description |
|------|---------|-------------|
| `-manifest` | `manifests/dynatrace-bindplane-otel-collector/manifest.yaml` | Path to the build's `manifest.yaml` |
| `-config` | `internal/changelog-generator/config.yaml` | Path to allow/denylist config |
| `-changelog` | `CHANGELOG.md` | Path to the build's changelog |
| `-dry-run` | `false` | Print to stdout without modifying files |

## Building

```sh
cd internal/changelog-generator && go build -o ./../../bin/changelog-generator . && cd ../../
```

## How It Works

1. **`make chlog-update VERSION="vX.Y.Z"`** runs `chloggen`, which consumes distro `.chloggen/*.yaml` entries and
   writes a new version section into `CHANGELOG.md` using `summary.tmpl`. The template includes
   named placeholder comments (`<!-- upstream-version -->`, `<!-- upstream-collector-versions -->`,
   `<!-- upstream-breaking-changes -->`, `<!-- upstream-other-changes -->`) wrapped in
   `<!-- upstream-start -->`/`<!-- upstream-end -->` boundary markers.

2. **This tool** then fills those placeholders:
   - Reads `manifest.yaml` to build the set of included upstream component IDs.
   - For each supplied PR URL, fetches `.chloggen/*.yaml` files from the PR's **base commit** via
     the GitHub Contents API (entries live at the base because the PR deletes them on merge), and
     reads `versions.yaml` from the **head commit** to determine the upstream release version.
   - Filters entries against the component set and the allow/denylist from `config.yaml`.
   - Renders filtered entries into the four placeholder slots and removes the boundary markers.
   - When no PR URLs are provided, removes the entire `<!-- upstream-start -->`…`<!-- upstream-end -->` block.

## Configuration (`config.yaml`)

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
- **To suppress a component** even if it's in `manifest.yaml`: add it to `denylist`.

## Component Name Mapping

Component IDs are derived from `manifest.yaml` gomod paths:

| `manifest.yaml` gomod | Upstream `component` ID |
|---|---|
| `go.opentelemetry.io/collector/receiver/otlpreceiver` | `receiver/otlp` |
| `.../receiver/filelogreceiver` | `receiver/filelog` |
| `.../processor/resource_detectionprocessor` | `processor/resource_detection` |
| `.../extension/storage/filestorage` | `extension/filestorage` |

The type suffix is stripped from the last path segment (e.g. `filelogreceiver` → `filelog`).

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

