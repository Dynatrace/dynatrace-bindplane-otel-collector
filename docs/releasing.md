# Releasing
Releases are managed through GitHub releases. This repository releases two builds from the same `vX.Y.Z` tag into one GitHub release. The guide below describes the release as a whole, [Slim build](#slim-build) describes what the slim build adds:

| Build | Manifest |
|---|---|
| full | `manifests/dynatrace-bindplane-otel-collector/manifest.yaml` |
| slim | `manifests/dynatrace-bindplane-otel-collector-slim/manifest.yaml` |

The `release` workflow runs on the tag. It creates the GitHub release as a draft, then calls the reusable `base-release` workflow once per build. The release notes are cut from the changelogs at the tag when the draft is created: a `Full build` section from the version's section of `CHANGELOG.md` and a `Slim build` section from `CHANGELOG-slim.md`. The two runs build in parallel and both add their artifacts to that release. Each build has its own goreleaser configuration next to its manifest.

> [!NOTE]
> Earlier slim-only releases used `slim/vX.Y.Z-rc.N` tags. goreleaser ignores those tags.

# Changelog

Each build has its own auto-generated changelog: `CHANGELOG.md` for the full build and `CHANGELOG-slim.md` for the slim build. Pull requests add their changelog entries as `.chloggen/*.yaml` files (see [Adding a changelog entry](../CONTRIBUTING.md#adding-a-changelog-entry)), and release prep writes the entries into the changelogs with `make chlog-update` ([step 3](#3-release-prep)). Each changelog also gets an upstream section with the upstream Collector changes for the components in that build's manifest, when the release updates the OTel version.

# Patch releases

A patch release ships fixes on the OTel version DBDOT is already on. It does not change the OTel version.

Every component in the manifest must be built on the same OTel version. If one component is built on a newer OTel, the build pulls every other component up to it. That is an OTel update, not a patch, and this guide does not cover it.

Steps 1 to 3 are each their own PR, merged to `main` before the next one.

## Check it's a patch

A patch can include fixes merged to `main`, security fixes, and new component versions that are built on DBDOT's current OTel. The Honeycomb exporter is the exception: bump it only in a minor release.

DBDOT's OTel version is `OCB_VERSION` in the Makefile.

Most lines are the OTel unstable version (`v0.x`). A few core modules are on the stable version (`v1.x`). The rest are dbdot-contrib, the `jmxreceiver` pin, and Honeycomb's exporter.

To see which OTel a dbdot-contrib release uses, read one of its `go.mod` files at that tag.

If the versions don't match DBDOT's, stop. Use an older dbdot-contrib release that matches, or else a minor release is required.

## 1. Bump component versions

Skip this if nothing in the manifest needs to change.

For dbdot-contrib:

```sh
make update-contrib DBDOT_CONTRIB_VERSION=v1.2.0
```

This updates the `go.mod` files, the full and slim manifests and the doc links. For anything else, edit the manifest line (in both manifests), its doc entry and any `replaces:` pin by hand.

Then check nothing moved OTel:

```sh
make verify-manifest
cd build && go list -m -f '{{.Path}} {{.Version}}' all | grep -E '^(go.opentelemetry.io/collector/|github.com/open-telemetry/opentelemetry-collector-contrib/)' | awk '{print $2}' | sort | uniq -c
```

This lists the OTel version Go picked for every module in the build. You should see the manifest's `v0.x` and `v1.x` with big counts. A few older ones are fine: the `jmxreceiver` pin, `k8sattributesprocessor` on its own `v1` line, and a couple of old transitive modules. Anything newer than the manifest's version means a component was built on a newer OTel. Back it out.

If users should see the bump in the changelog, give the PR a `fix: ...` title and a `.chloggen` entry that describes the change, with `change_logs` set to the builds whose manifest has the component. Otherwise title it `deps: ...`, which needs no entry.

## 2. Resolve security alerts

Every open alert on the [security page](https://github.com/Dynatrace/dynatrace-bindplane-otel-collector/security) must be resolved before the release. Merge only the Renovate PRs that fix an alert. Leave the rest for the next minor release to keep the patch small. If no Renovate PR covers an alert, fix it in its own PR. Renovate has OTel, contrib and inter-module updates turned off, so alerts in those never get a Renovate PR: bump them with `make update-otel` / `make update-modules`.

## 3. Release prep

The in-tree modules depend on each other by version. Set them to the version you're about to release:

```sh
NEXT=v1.110.1
make update-modules NEW_VERSION=$NEXT
```

This also updates the in-tree module line in the full and slim manifests.

Then write the changelogs:

```sh
make chlog-update VERSION=$NEXT
```

This writes the `.chloggen` entries into a new `## vX.Y.Z` section of `CHANGELOG.md` and `CHANGELOG-slim.md`, each entry into the changelogs its `change_logs` lists, and deletes the entry files. Every release needs this: the `release` workflow fails if either changelog has no section for the tag. A patch release has no upstream section.

A release that updates the OTel version also passes the upstream "Prepare release" PRs (e.g. `[chore] Prepare release v1.72.0/v0.166.0`) of [opentelemetry-collector](https://github.com/open-telemetry/opentelemetry-collector/pulls?q=is%3Apr+%22Prepare+release%22) and [opentelemetry-collector-contrib](https://github.com/open-telemetry/opentelemetry-collector-contrib/pulls?q=is%3Apr+%22Prepare+release%22), for every OTel version it moves across. Reading them needs a GitHub token:

```sh
GITHUB_TOKEN=$(gh auth token) make chlog-update VERSION=$NEXT \
  UPSTREAM_PRS="https://github.com/open-telemetry/opentelemetry-collector/pull/16476 https://github.com/open-telemetry/opentelemetry-collector-contrib/pull/53518"
```

Read both new sections. They become the release notes as they are, and the draft release is not edited, so make every change to the notes here, in the release prep PR:

- Fix any entry that needs it.
- If the release bumps a component, link to that component's release notes, in the bump's entry or in a line of its own. Add the link to both changelogs if both manifests have the component.

PR title: `chore: vX.Y.Z release prep`. Merge it.

## 4. Tag and release

1. On an up-to-date `main`:

   ```sh
   make release version=vX.Y.Z
   ```

   This tags and pushes `vX.Y.Z`, plus `<module dir>/vX.Y.Z` for every in-tree module. Only `vX.Y.Z` triggers the `release` workflow.

2. The `release` workflow runs on the tag and creates the draft GitHub release with the release notes from `CHANGELOG.md` and `CHANGELOG-slim.md`. It fails before anything is built if either changelog has no `## vX.Y.Z` section. For the full build it builds the signed Windows MSI, then goreleaser builds every platform, attaches the packages, and uploads them to Google Cloud Storage. It also builds the container images for amd64, arm64 and ppc64le and pushes them with a multi-arch manifest to GHCR (`ghcr.io/dynatrace/dynatrace-bindplane-otel-collector`, tags `<version>`, `<version>-<arch>` and `latest`), signs them by digest and attests the digests. Everything is signed keyless with cosign (a `*.sigstore.json` bundle next to each signed file), so no signing key has to be configured, see [Verifying Artifact Signatures](./verify-signature.md). The slim build runs at the same time and adds its artifacts to the same release, see [Slim build](#slim-build).

   If a job fails, use "Re-run failed jobs" on the workflow run. Every job can run again: `create-release` rewrites the notes of the draft release from the changelogs, and the build jobs replace the assets an earlier attempt uploaded. A re-run of `create-release` replaces notes edited by hand in the draft, which is why the notes are written in the changelogs. It leaves the notes of a published release alone.

3. Check that the draft's release notes match the `## vX.Y.Z` sections of the changelogs. Don't edit them: the changelogs are their source. If they need a fix after tagging, edit the draft only once the workflow is green, and make the same fix in the changelogs on `main`, so they keep matching the release.

## 5. Verify and mark latest

Install the new version on a machine, connect it to Bindplane, and push a configuration to it. Confirm the collector starts, shows as connected, and the configuration runs.

Then edit the draft GitHub release, set it as the latest release, and publish it.

## Checklist

- [ ] Every component bump is on DBDOT's current OTel
- [ ] Component bump PR merged (if any)
- [ ] Security alerts resolved
- [ ] `chore: vX.Y.Z release prep` merged, with the `## vX.Y.Z` sections of `CHANGELOG.md` and `CHANGELOG-slim.md`
- [ ] `make release version=vX.Y.Z` run from up-to-date `main`
- [ ] `release` workflow green (full and slim)
- [ ] Changelog sections checked in the release prep PR, component release notes linked
- [ ] Draft release notes match the changelogs
- [ ] Installed, connected to Bindplane, tested with a configuration
- [ ] Pre-release flag cleared, release published and marked as latest

## Testing a release locally

1. Run `make install-tools`
2. Run `make release-test`, or `make release-test DISTRO=slim` for the slim build. Both snapshots skip the container images and SBOMs by default because they need docker buildx and cyclonedx-gomod. Run `make release-test RELEASE_TEST_SKIP=` (add `DISTRO=slim` for slim) to include them.

To rehearse a release in GitHub Actions, run the `release-test` workflow and select the `distro`. It calls the same reusable `base-release` workflow as the release workflows with `dry-run` set, so goreleaser skips publishing and nothing is released. The artifact bundles are uploaded as the `artifact-bundles-<product>` workflow artifact instead. Both builds build their container images in the rehearsal without pushing them, and goreleaser skips signing, because the images are signed by digest, which needs them to be pushed. Only the artifact bundles are signed, see [Artifacts from a release-test run](./verify-signature.md#artifacts-from-a-release-test-run).

# Slim build

Before tagging, check that the slim manifest is up to date. Its component versions follow the full manifest: `make update-otel`, `make update-contrib` and `make update-modules` bump both manifests. Only components you change by hand in the full manifest need the same change in the slim one.

The `release` workflow releases the slim build from the same tag as the full build and, without user intervention:
  - Builds the slim binaries (collector for linux, darwin, windows/amd64 and windows/arm64, updater for linux and darwin only since it needs the MSI on Windows) with the slim OpAMP agent identity (`com.dynatrace.bindplane.otel.collector-slim`)
  - Creates the archives (`dynatrace-bindplane-otel-collector-slim-*`), the `deb` and `rpm` packages. The `deb` and `rpm` packages are signed with the GPG key.
  - Creates a CycloneDX SBOM per collector binary (`cyclonedx-gomod`), like the Dynatrace OTel Collector
  - Creates the checksums file and signs it and the archives keyless with cosign (`*.sigstore.json` bundles)
  - Builds and pushes the container images for amd64, arm64 and ppc64le with a multi-arch manifest to GHCR (`ghcr.io/dynatrace/dynatrace-bindplane-otel-collector`, the same repository as the full build), signs them keyless and writes `digests.txt`. The slim images are told apart by the `-slim` tag suffix: `<version>-slim` for the multi-arch manifest, `<version>-slim-<arch>` for the per-architecture images and `latest-slim` as the latest tag of the slim build. Docker Hub and AWS ECR are not published to yet.
  - Attests the checksums and the image digests
  - Adds its artifacts and artifact bundles to the GitHub release of the tag (`dynatrace-bindplane-otel-collector-slim-1.2.3-*`). The `Slim build` section of the release notes comes from `CHANGELOG-slim.md`.

There is no Windows MSI for the slim build, and the slim build never moves the `latest` image tag of the full build, it has its own `latest-slim` tag. The slim artifacts are uploaded to the full build's bucket (`dbdot-release`), in the same `v<version>` directory as the full build (the file names carry `-slim`). The install scripts and the GPG keys are uploaded by the full build only, including to `gs://dbdot-release/latest`, since they serve both builds.

Verifying the signatures is described in [Verifying Artifact Signatures](./verify-signature.md).
