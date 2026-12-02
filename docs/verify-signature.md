# Verifying Artifact Signatures

The artifacts of both builds, `dynatrace-bindplane-otel-collector` (full) and `dynatrace-bindplane-otel-collector-slim`, are signed keyless with [cosign](https://github.com/sigstore/cosign). There is no public key: the release workflow of this repository gets a short-lived certificate for its own identity and signs with it. Every signed artifact has a sigstore bundle next to it (`<artifact>.sigstore.json`) that holds the signature and the certificate, so it can be verified without any other file.

Signed with cosign are the archives, the checksums file, the Windows MSIs and the artifact bundles (`*-artifacts*.tar.gz`). Verifying the checksums file, and then the artifacts against it with `sha256sum -c`, covers everything the checksums file lists.

This needs cosign v2 or later, see the [cosign releases page](https://github.com/sigstore/cosign/releases) for the installation options.

## Verifying a file

```bash
cosign verify-blob \
  --bundle <ARTIFACT>.sigstore.json \
  --certificate-identity https://github.com/Dynatrace/dynatrace-bindplane-otel-collector/.github/workflows/base-release.yml@refs/tags/<TAG> \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  <ARTIFACT>
```

`<TAG>` is the release tag `vX.Y.Z`. Both builds are released from the same tag, so the identity is the same for both. Earlier slim-only releases used `slim/vX.Y.Z-rc.N` tags. The certificate identity is the reusable `base-release` workflow, which the release workflow calls for each build. If verification fails on the identity, the error shows the identity found in the certificate.

To accept any release instead of a single tag, match the identity with `--certificate-identity-regexp`:

| Releases | Regular expression |
|---|---|
| full and slim | `^https://github.com/Dynatrace/dynatrace-bindplane-otel-collector/\.github/workflows/base-release\.yml@refs/tags/v[0-9]+\.[0-9]+\.[0-9]+$` |
| earlier slim-only RC releases | `^https://github.com/Dynatrace/dynatrace-bindplane-otel-collector/\.github/workflows/base-release\.yml@refs/tags/slim/v[0-9]+\.[0-9]+\.[0-9]+-rc\.[0-9]+$` |

### Example

Verify an agent archive of a full release:

```bash
cosign verify-blob \
  --bundle dynatrace-bindplane-otel-collector-v1.2.0-linux-amd64.tar.gz.sigstore.json \
  --certificate-identity https://github.com/Dynatrace/dynatrace-bindplane-otel-collector/.github/workflows/base-release.yml@refs/tags/v1.2.0 \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  dynatrace-bindplane-otel-collector-v1.2.0-linux-amd64.tar.gz
```

### Artifacts from a release-test run

A rehearsal with the `release-test` workflow is signed with the identity of the branch the workflow ran on, not of a tag. Only the artifact bundles (`*-artifacts*.tar.gz`) are signed in a rehearsal. Goreleaser skips signing, because the container images are signed by digest, which needs them to be pushed.

```
https://github.com/Dynatrace/dynatrace-bindplane-otel-collector/.github/workflows/base-release.yml@refs/heads/<BRANCH>
```

For example, for a run on `feat/some-branch`:

```bash
cosign verify-blob \
  --bundle <ARTIFACT>.sigstore.json \
  --certificate-identity https://github.com/Dynatrace/dynatrace-bindplane-otel-collector/.github/workflows/base-release.yml@refs/heads/feat/some-branch \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  <ARTIFACT>
```

## Container images

The container images of both builds are signed by digest as well. Verify a slim image with:

```bash
cosign verify \
  --certificate-identity-regexp '^https://github.com/Dynatrace/dynatrace-bindplane-otel-collector/\.github/workflows/base-release\.yml@refs/tags/v[0-9]+\.[0-9]+\.[0-9]+$' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  ghcr.io/dynatrace/dynatrace-bindplane-otel-collector:<VERSION>-slim
```

And an image of the full build with:

```bash
cosign verify \
  --certificate-identity-regexp '^https://github.com/Dynatrace/dynatrace-bindplane-otel-collector/\.github/workflows/base-release\.yml@refs/tags/v[0-9]+\.[0-9]+\.[0-9]+$' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  ghcr.io/dynatrace/dynatrace-bindplane-otel-collector:<VERSION>
```

## Attestations

The checksums files and the digests of the container images are also attested. The attestation of an artifact can be checked with the GitHub CLI:

```bash
gh attestation verify <ARTIFACT> --repo dynatrace/dynatrace-bindplane-otel-collector
```

## Releases signed with a key

Releases of the full build that were published before the release workflow moved to keyless signing carry a `<artifact>.sig` file instead of a bundle. They were signed with an ECDSA-P256 key. The public key is available in the repository [here](../signature/bp_agent_key.pub).

The signatures are checked with any cosign version:

```bash
cosign verify-blob --key ./signature/bp_agent_key.pub --signature <PATH_TO_SIG> <PATH_TO_ARTIFACT>
```

For example, an agent binary:

```bash
cosign verify-blob --key ./signature/bp_agent_key.pub --signature dynatrace-bindplane-otel-collector-v1.47.1-darwin-amd64.tar.gz.sig dynatrace-bindplane-otel-collector-v1.47.1-darwin-amd64.tar.gz
```
