#!/usr/bin/env bash
set -euo pipefail
export GIT_NO_REPLACE_OBJECTS=1

source="azd-pim-$RELEASE_VERSION-source.zip"
deployment="azd-pim-$RELEASE_VERSION-deployment.zip"
assets=("$source" "$deployment" azd-pim.spdx.json release-metadata.json azd-solution-update.json)
shopt -s dotglob nullglob
entries=(dist/*)
[[ ${#entries[@]} -eq $((${#assets[@]} + 1)) ]]
for asset in "${assets[@]}" SHA256SUMS; do
  [[ -f "dist/$asset" && ! -L "dist/$asset" && -s "dist/$asset" ]]
done

# Recompute the entire manifest from the exact allowed names before trusting it.
(cd dist && sha256sum "${assets[@]}" | LC_ALL=C sort -k2) |
  diff - <(LC_ALL=C sort -k2 dist/SHA256SUMS)

jq -e --arg version "$RELEASE_VERSION" --arg sha "$GITHUB_SHA" --arg ref "$GITHUB_REF" \
  --arg tag "$EXPECTED_TAG_SHA" '
    .version == $version and .commit == $sha and .sourceRef == $ref and .tagObject == $tag
  ' dist/release-metadata.json >/dev/null

jq -e --arg version "${RELEASE_VERSION#v}" '
  .schemaVersion == 1 and .version == $version and (.transitions | type == "array")
' dist/azd-solution-update.json >/dev/null

expected="$(mktemp -d)"
trap 'rm -rf "$expected"' EXIT
pwsh -NoProfile -File scripts/New-ReleaseArtifacts.ps1 -Version "$RELEASE_VERSION" \
  -Commit "$GITHUB_SHA" -OutputDirectory "$expected" >/dev/null
cmp "$expected/$source" "dist/$source"
cmp "$expected/$deployment" "dist/$deployment"

workflow="$GITHUB_REPOSITORY/.github/workflows/release-attestation.yml"
for asset in "${assets[@]}" SHA256SUMS; do
  gh attestation verify "dist/$asset" --repo "$GITHUB_REPOSITORY" \
    --cert-identity "https://github.com/$workflow@$GITHUB_REF" \
    --source-ref "$GITHUB_REF" --source-digest "$GITHUB_SHA" \
    --signer-digest "$GITHUB_WORKFLOW_SHA" --deny-self-hosted-runners
done
