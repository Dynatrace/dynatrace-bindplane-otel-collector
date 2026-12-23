# AGENTS.md

This file provides guidance to LLM agents when working with this repository.

## Repository Overview

The Dynatrace Bindplane Distribution of OpenTelemetry Collector (DBDOT Collector) is a distribution of the upstream OpenTelemetry Collector, designed to be managed by Bindplane. This is a Go-based project that implements the Open Agent Management Protocol (OpAMP) and supports both standalone and managed modes.

## Pull Request Content

The most important rule is not to post AI-generated comments on PRs or open PRs with summaries that are AI-generated. Discussions on the pull requests are for Users/Humans only.

When a user asks you to open a pull request, do not write the PR description yourself. Instead,
before creating the PR, prompt the user for the content of each section in the PR template
(Proposed Change, Documentation, Testing, Describe How The Reviewer Can Validate The Changes) and use their answers verbatim. Do not paraphrase, expand, or "improve" what the user writes. If the user declines to fill in a
section, leave that section of the template unmodified rather than generating content for it.

## Commit formatting

We appreciate it if users disclose the use of AI tools when the significant part of a commit is
taken from a tool without changes. When making a commit this should be disclosed through an
Assisted-by: commit message trailer.

Examples:

```
Assisted-by: ChatGPT 5.2
Assisted-by: Claude Opus 4.5
```

Do NOT use a `Co-authored-by:` trailer to disclose AI assistance. Some AI coding tools add this
trailer by default; please disable or strip it before committing.

## Development Commands

### Build Commands
- `make agent` - Build the collector via the OTel Collector Builder, using the manifest of the selected `DISTRO` (default `full`: `manifests/dynatrace-bindplane-otel-collector/manifest.yaml`; `DISTRO=slim`: `manifests/dynatrace-bindplane-otel-collector-slim/manifest.yaml`) as the source of truth for components. The slim build outputs `dist/collector-slim_<os>_<arch>`, generates sources in `./build-slim/` and has its own OpAMP agent name (`com.dynatrace.bindplane.otel.collector-slim`). Overwrites the ocb-generated `main.go` with `extension/opampconnectionextension/cmd/main/main.go` so the managed/standalone runtime is wired in. Requires `builder` (`make install-ocb`; version pinned via `OCB_VERSION` in the Makefile).
- `make verify-manifest` - CI gate: regenerates sources from the manifest of the selected `DISTRO` and compiles them. Fails if the manifest references unresolvable modules or has version drift. Cheap to run on every PR.
- `make verify-go-runtime` - CI gate: compares the Go runtime fingerprint (toolchain, generated main module `go` version, `DefaultGODEBUG`) of the binary built by `make verify-manifest` with `go-runtime-baseline.txt`. When it fails, follow "Changing the Go version" in `docs/development.md`; `make update-go-runtime-baseline` rewrites the baseline.
- `make check-slim-feature-gates` - Checks the slim build's feature gate skip list (`featuregates_slimlist.go`) against the gates the slim components register. Run it after changing the slim component list.
- `make agent-clean` - Wipe the ocb-generated tree of the selected `DISTRO` (`./build/` for `full`, `./build-slim/` for `slim`).
- `make updater` - Build just the updater binary for current OS/architecture
- `make build-binaries` - Build both collector and updater for current OS/architecture (default target)
- `make build-all` - Build for all supported platforms (Linux, Darwin, Windows)
- `make build-linux`, `make build-darwin`, `make build-windows` - Build for specific platforms

### Testing Commands
- `make test` - Run all tests with race detection
- `make test-no-race` - Run all tests without race detection
- `make test-with-cover` - Run tests with coverage reports
- `make test-updater-integration` - Run updater integration tests
- `make bench` - Run benchmarks

### Code Quality Commands
- `make ci-checks` - Run all CI checks (format, license, misspell, lint, gosec, test)
- `make lint` - Run revive linter
- `make fmt` - Format code with goimports
- `make check-fmt` - Check code formatting
- `make gosec` - Run security scanner
- `make misspell` - Check for misspellings in documentation
- `make misspell-fix` - Fix misspellings automatically

### Setup Commands
- `make install-tools` - Install all required development tools
- `make tidy` - Tidy go modules across all submodules
- `make generate` - Run go generate across all modules
- `make add-license` - Add license headers to source files
- `make check-license` - Check license headers

### Changelog Commands
- `make chlog-new` - Create a changelog entry in `.chloggen/` from the template. Every PR needs one unless it has the `Skip Changelog` label or a `chore`/`deps` title. Its `change_logs` field picks the builds: empty for both, `[full]` or `[slim]` (see "Picking `change_logs`" in `docs/releasing.md`)
- `make chlog-validate` - Validate the `.chloggen/` entries
- `make chlog-preview` - Print what `chlog-update` would add to each changelog
- `make chlog-update VERSION=vX.Y.Z [UPSTREAM_PRS="<core PR URL> <contrib PR URL>"]` - Release prep: write the entries into `CHANGELOG.md` and `CHANGELOG-slim.md` and fill their upstream sections (`UPSTREAM_PRS` needs `GITHUB_TOKEN`). Never edit the CHANGELOG files directly

### Release Commands
- `make release version=vX.X.X` - Create and push release tags (`vX.X.X` releases the full and the slim build into one GitHub release)
- `make release-test` - Test release process locally (`DISTRO=slim` for the slim build)
- `make release-prep` - Prepare release dependencies (follows `DISTRO`)

## Project Architecture

### Core Components

The project is structured as an OpenTelemetry Collector distribution with custom components:

- **manifests/dynatrace-bindplane-otel-collector/manifest.yaml** - Canonical source of truth for components and their versions. Drives the `make agent` build.
- **manifests/dynatrace-bindplane-otel-collector-slim/manifest.yaml** - Source of truth for the slim build's components. Selected with `DISTRO=slim`; component versions are kept in sync with the full manifest by `scripts/update-manifest.sh`, which the `make update-otel`, `make update-contrib` and `make update-modules` targets run on all manifests.
- **extension/opampconnectionextension/cmd/main/main.go** - Template `main.go` copied over ocb's generated `main.go`; calls into `extension/opampconnectionextension/runtime` for managed/standalone dispatch.
- **extension/opampconnectionextension/** - The OpAMP connection extension and its full managed-mode runtime cluster (collector lifecycle, OpAMP client, package state, report manager, measurements). Its own Go module; entry point `runtime.Run(Options)`.
- **pkg/report/** - Report manager for the legacy `report.yaml` snapshot path. Its own Go module; not for direct use. See its README.

### Component Organization

Custom components (receivers, processors, exporters, extensions) live in the external `github.com/dynatrace/dynatrace-bindplane-otel-contrib` repository and are pulled in as dependencies via the manifest. New general-purpose components belong in dynatrace-bindplane-otel-contrib, not here. The only in-tree component directories are `extension/opampconnectionextension` (the Bindplane managed-mode runtime, deliberately published from this repo so other distros can consume it) and `pkg/report` (exists only for the legacy snapshot path; see its README before touching it).

### Key Architectural Patterns

1. **Dual Mode Operation**: The collector can run in standalone mode (using local config) or managed mode (via OpAMP)
2. **Manifest-Driven Assembly**: Components are assembled by ocb from `manifests/dynatrace-bindplane-otel-collector/manifest.yaml`, which generates the factory wiring (`components.go`) in `./build/`; there is no hand-maintained factories package
3. **Module Structure**: Each in-tree module (updater, opampconnectionextension, report) is a separate Go module with its own go.mod
4. **Interface Abstraction**: Core collector functionality is abstracted behind interfaces for testability

### Configuration Management

- **Standalone Mode**: Uses local `config.yaml` file
- **Managed Mode**: Configuration delivered via OpAMP from Bindplane server
- **Environment Variables**: Support for OpAMP configuration via environment variables
- **Rollback Support**: Automatic rollback of configurations on startup failures

### Build System

The project uses a Makefile-based build system with:
- **`make agent` runs ocb** against the manifest of the selected `DISTRO` (default `full`: `manifests/dynatrace-bindplane-otel-collector/manifest.yaml`), overlays `extension/opampconnectionextension/cmd/main/main.go`, and compiles. Build tags: `bindplane embed_library` (see `AGENT_BUILD_TAGS` in the Makefile; `bindplane` enables Bindplane registry wiring in `topologyprocessor` and `throughputmeasurementprocessor`).
- `make verify-manifest` is the CI gate for manifest correctness — regenerate sources + compile. The binary is kept in the build directory as `verify-collector` for `make verify-go-runtime`.
- There's no top-level `go.mod`. ocb generates a per-build `go.mod` inside `./build/` (`./build-slim/` for `DISTRO=slim`).
- Multi-platform cross-compilation support
- Separate binaries for collector and updater
- Goreleaser for automated releases. Each build has its goreleaser config next to its manifest (`manifests/<build>/.goreleaser*.yml`). `release.yml` (plain semver tags) calls the reusable `base-release.yml` once per build for the same tag, both builds publish into one GitHub release, see `docs/releasing.md`
- License scanning and security checks

## Testing Strategy

- Unit tests for all components with race detection
- Integration tests for complex components (updater, receivers)
- Mocking using mockery for interface testing
- Coverage reporting available
- Security scanning with gosec

## Module Management

The project uses a multi-module structure where each custom component is its own Go module. The `make tidy` command operates across all modules. When updating dependencies, use the provided scripts for OTEL version updates.