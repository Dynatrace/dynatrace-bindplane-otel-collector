#!/usr/bin/env python3
"""Register one DBDOT release (full and slim image) with the DTP public release ingestion.

Both images live in one GHCR repository: the full image is tagged "<version>" and the slim
image "<slim_tag>" (default "<version>-slim"). The ingestion gets ONE message with ONE version
and two docker-image artifacts, so the Promotion Service registers one build unit with two
products. Digests and cosign signature references are read from the registry, because the full
and the slim image are built by different workflow runs.

Set DRY_RUN=true to print the payload instead of sending it (needs no AWS credentials).
"""
import base64
import hashlib
import hmac
import json
import os
import re
import urllib.error
import urllib.request
import uuid

REPO = os.environ["GHCR_REPOSITORY"]  # e.g. ghcr.io/dynatrace/dynatrace-bindplane-otel-collector
COMPONENT = os.environ["COMPONENT"]  # e.g. dynatrace-bindplane-otel-collector
SLIM_NAME = os.environ.get("SLIM_ARTIFACT_NAME", COMPONENT + "-slim")
VERSION = os.environ["VERSION"]
SLIM_TAG = os.environ.get("SLIM_TAG") or f"{VERSION}-slim"
DRY_RUN = os.environ.get("DRY_RUN", "").lower() == "true"

if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", VERSION):
    raise SystemExit(f"version {VERSION!r} must be plain semver (X.Y.Z): the Build Unit Service rejects suffixes")

GHCR_PATH = REPO.removeprefix("ghcr.io/")
ACCEPT = ",".join([
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
    "application/vnd.docker.distribution.manifest.v2+json",
])


def _ghcr_token() -> str:
    """Scoped pull token. The GITHUB_TOKEN is optional: the package is public."""
    req = urllib.request.Request(f"https://ghcr.io/token?scope=repository:{GHCR_PATH}:pull&service=ghcr.io")
    github_token = os.environ.get("GITHUB_TOKEN")
    if github_token:
        basic = base64.b64encode(f"token:{github_token}".encode()).decode()
        req.add_header("Authorization", f"Basic {basic}")
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.load(resp)["token"]


TOKEN = _ghcr_token()


def _manifest(ref: str, method: str):
    req = urllib.request.Request(
        f"https://ghcr.io/v2/{GHCR_PATH}/manifests/{ref}",
        method=method,
        headers={"Authorization": f"Bearer {TOKEN}", "Accept": ACCEPT},
    )
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            return resp.headers["Docker-Content-Digest"], resp.read()
    except urllib.error.HTTPError as e:
        raise RuntimeError(f"{REPO}:{ref}: HTTP {e.code}") from e


def _artifact(name: str, tag: str) -> dict:
    digest, _ = _manifest(tag, "HEAD")
    _, body = _manifest(digest, "GET")
    index = json.loads(body)
    # cosign signs the manifest list and every per-arch image. Buildx attestation manifests
    # (platform unknown/unknown) are not signed.
    hexes = {digest.removeprefix("sha256:")}
    for m in index.get("manifests", []):
        if m.get("platform", {}).get("os") != "unknown":
            hexes.add(m["digest"].removeprefix("sha256:"))
    signatures = []
    for hx in sorted(hexes):
        # cosign 3 stores the signature referrers index under the tag sha256-<image-hex>.
        sig_tag = f"sha256-{hx}"
        try:
            idx_digest, _ = _manifest(sig_tag, "HEAD")
        except RuntimeError as e:
            raise RuntimeError(f"no cosign signature for {REPO}:{tag} (missing {sig_tag}): {e}") from e
        signatures.append(f"{REPO}:{sig_tag}@{idx_digest}")
    return {
        "type": "docker-image",
        "name": name,
        "source_ref": f"{REPO}:{tag}",
        "digest": digest,
        "signatures": signatures,
    }


repo = os.environ["GITHUB_REPOSITORY"]
git_tag = f"v{VERSION}"
payload = {
    "schema_version": "1",
    "component": COMPONENT,
    "version": VERSION,
    "github_release_url": f"https://github.com/{repo}/releases/tag/{git_tag}",
    "source_repo": repo,
    "source_commit_sha": os.environ["GITHUB_SHA"],
    "artifacts": [_artifact(COMPONENT, VERSION), _artifact(SLIM_NAME, SLIM_TAG)],
}
body = json.dumps(payload, separators=(",", ":")).encode()

if DRY_RUN:
    print(json.dumps(payload, indent=2))
    raise SystemExit(0)

# Imported here so a dry run needs no dependencies.
import boto3  # noqa: E402
from botocore.auth import SigV4Auth  # noqa: E402
from botocore.awsrequest import AWSRequest  # noqa: E402

# Deterministic per run attempt: retries of one attempt reuse the id (the FIFO queue
# deduplicates on it), a manual re-run gets a fresh one.
delivery_id = str(uuid.uuid5(
    uuid.NAMESPACE_URL,
    f"{repo}/{git_tag}/{os.environ['GITHUB_RUN_ID']}/{os.environ['GITHUB_RUN_ATTEMPT']}",
))
signature = "sha256=" + hmac.new(os.environ["HMAC_SECRET"].encode(), body, hashlib.sha256).hexdigest()
url = os.environ["API_URL"]
region = os.environ["AWS_REGION"]

aws_req = AWSRequest(method="POST", url=url, data=body, headers={
    "Content-Type": "application/json",
    "X-Release-Signature-256": signature,
    "X-Release-Delivery-Id": delivery_id,
})
SigV4Auth(boto3.Session().get_credentials(), "execute-api", region).add_auth(aws_req)

req = urllib.request.Request(url, data=body, method="POST", headers=dict(aws_req.headers))
try:
    with urllib.request.urlopen(req, timeout=30) as resp:
        print(f"Ingestion API response: {resp.status}")
except urllib.error.HTTPError as e:
    raise SystemExit(f"Request failed with {e.code}: {e.read().decode()}")
