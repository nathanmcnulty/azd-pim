# Releasing azd-pim

Release source is a GitHub-verified signed annotated version tag on the reviewed current `main` commit. The active version-tag ruleset must block updates and deletion. Verify the ruleset and authorized signer before any release.

The workflow runs the same repository checks and builds deterministic source and deployment ZIP archives, an SPDX JSON SBOM for the polling Function, release metadata, and SHA-256 checksums. A future version-tag push builds and attests these assets. A manual run on protected `main` with `publish` disabled provides a read-only preview. Preview assets carry no attestations and cannot reach the publisher.

The deployment ZIP contains the azd template, scripts, infrastructure, contracts, documentation, and optional Function source. It excludes workflows and tests. The source ZIP is the deterministic Git archive of the tagged commit. The publisher rechecks the exact tag object after approval, checks the same-run artifact ID, recomputes checksums, compares both ZIPs with fresh archives of the tagged commit, and verifies provenance for every file before publishing.

## Poller qualification

The validation and release jobs select the latest Node.js 26.x patch. Record the Node.js and npm versions used for validation. The [poller host dependency](notification-contracts.md#polling-runtime-boundary) must match the packaged engine before release. The current pinned FC1 runtime is incompatible with this candidate. Keep release on hold pending component sync and combined qualification.

## Release checklist

1. Confirm the release commit is the current tip of `main` and has passed all required hosted checks.
2. Run `./scripts/Test-Repository.ps1` offline and inspect a local candidate built with `./scripts/New-ReleaseArtifacts.ps1 -Version v1.0.1-rc.1`.
3. Review the deployment boundary, component locks, and support policy. Use a prerelease while live validation is outstanding. Prereleases are excluded from GitHub's latest-release selection.
4. Have the authorized signer create a new signed annotated version tag for the reviewed commit and verify that GitHub recognizes the signature. Confirm the protected version namespace and use a new version if the intended one is already taken.
5. After the tag-triggered build succeeds, manually run **Release azd-pim** on that exact tag with the matching version and `publish` enabled. Approve the `release` environment only after confirming the intended commit, tag object and assets. The environment must separately admit the selected tag.
6. Verify the published assets, checksums, SBOM, provenance, and tag before announcing the release.

The release workflow uses GitHub and local validation. The PIM-002 commercial-lab qualification and the separate native issue #21 hold retain their existing approval boundaries.

## Historical v1.0.0

The published `refs/tags/v1.0.0` is the original unsigned annotated object `b4d80d75cb05a1f62e574e462465cf6cdffbf52a`, pointing to `8b6d957a51d2f7df64b2d940d89bd2bf24bc049c`. Its original release and assets remain available. Preserve the ref, tag object, and release as published. The signed-tag workflow applies to future releases.

## Provenance verification

Obtain the version and commit from the verified signed tag. Check each downloaded file against `SHA256SUMS` where applicable and against its GitHub provenance. For example, with `$version`, `$commit`, and `$artifact` set:

```powershell
gh attestation verify $artifact `
  --repo nathanmcnulty/azd-pim `
  --signer-workflow nathanmcnulty/azd-pim/.github/workflows/release-attestation.yml `
  --source-ref "refs/tags/$version" `
  --source-digest $commit `
  --signer-digest $commit `
  --deny-self-hosted-runners
```
