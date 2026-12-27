# Releasing azd-pim

Select a protected version tag on the current tip of protected `main`. Lightweight and annotated tags are accepted. The workflow compares the remote and local tag ref and verifies that it resolves to the exact checked-out commit. Keep the version-tag ruleset blocking updates and deletion.

The workflow runs the same repository checks and builds deterministic source and deployment ZIP archives, an SPDX JSON SBOM for the polling Function, release metadata, and SHA-256 checksums. Tagged candidates also carry the attested `azd-solution-update.json` manifest for the GUI. A future version-tag push builds and attests these assets. A manual run on protected `main` with `publish` disabled provides a read-only preview. Preview assets carry no attestations and cannot reach the publisher.

The deployment ZIP contains the azd template, scripts, infrastructure, contracts, permission inventory, documentation, and optional Function source. It excludes workflows and the repository-level test suite. The source ZIP is the deterministic Git archive of the tagged commit. The publisher rechecks the exact tag ref and commit, checks the same-run artifact ID, recomputes checksums, compares both ZIPs with fresh archives of the tagged commit, and verifies provenance for every file before publishing.

## Release checklist

1. Confirm the release commit is the current tip of `main` and has passed all required hosted checks.
2. Run `./scripts/Test-Repository.ps1` offline and inspect a local candidate built with `./scripts/New-ReleaseArtifacts.ps1 -Version v1.0.1-rc.1`.
3. Review the deployment boundary, component locks, and support policy. Use a prerelease while live validation is outstanding. Prereleases are excluded from GitHub's latest-release selection.
4. Create a new version tag pointing to the tested commit. For a stable GUI update, align the template version in `azure.yaml` with the tag version before testing the commit. Confirm the protected version namespace and use a new version if the intended one is already taken.
5. After the tag-triggered build succeeds, review its commit and assets. Manually run **Release azd-pim** on that exact tag with the matching version and `publish` enabled. Set `notes` and `impact` for the GUI update. The default `review` requires manual review of the transition, and source changes to the known permission and configuration files still set those flags.
6. Verify the published assets, including the solution update manifest, checksums, SBOM, provenance, and tag before announcing the release.

The release workflow uses GitHub and local validation. The PIM-002 commercial-lab qualification and the separate native issue #21 hold retain their existing approval boundaries.

## Historical v1.0.0

The published `refs/tags/v1.0.0` is the original unsigned annotated object `b4d80d75cb05a1f62e574e462465cf6cdffbf52a`, pointing to `8b6d957a51d2f7df64b2d940d89bd2bf24bc049c`. Its original release and assets remain available. Preserve the ref, tag object, and release as published.

## Provenance verification

Obtain the version and commit from the verified release tag. Check each downloaded file against `SHA256SUMS` where applicable and against its GitHub provenance. For example, with `$version`, `$commit`, and `$artifact` set:

```powershell
gh attestation verify $artifact `
  --repo nathanmcnulty/azd-pim `
  --signer-workflow nathanmcnulty/azd-pim/.github/workflows/release-attestation.yml `
  --source-ref "refs/tags/$version" `
  --source-digest $commit `
  --signer-digest $commit `
  --deny-self-hosted-runners
```
