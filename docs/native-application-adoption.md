# Offline application ownership contract

`scripts/Adopt-Application.Native.ps1` is an in-process PowerShell 7.6 contract for a future verified host. No GUI selector, transport or lifecycle hook is enabled. The script does not authenticate the caller. A caller-supplied boolean or script block alone cannot prove native authority. Cross-process transport remains unqualified.

The host must load pinned copies of `Adopt-Application.Native.ps1`, `AzdPim.Common.psm1`, `AzdPim.Optional.psm1` and `AzdPim.Checkpoint.cs` together in an isolated trusted process. The producer assets can reside outside the project. The GUI owns outer exclusion on the existing private `.azure` directory from confirmation through result validation. PIM obtains a nonblocking exclusive `flock` on the canonical project root directory before reading state or evidence and retains it through reconciliation and readback. Do not acquire the same root lock twice. All competing writers must cooperate. Neither advisory lock excludes an arbitrary same-user process. Operation identity, Graph generation, saved application selectors and prior deployment evidence stay private to the host.

## Inputs

- `Decision` is an IDictionary. Exactly these fields are accepted. All are strings except the Boolean `approved`, which must be true to proceed.
  - `projectRoot` is the trusted host’s absolute canonical local project path. Never derive it from the renderer, azd import or a project file.
  - `tenantId`, `subscriptionId`, `workflowPrincipalId`, `objectId` and `clientId` are lowercase, nonzero, hyphenated UUIDs.
  - `operatorAccount` is a lowercase UPN. `workflowResourceId` is the lowercase Logic workflow ARM ID under that subscription. `hostname` is a bare lowercase DNS name.
  - `environment` is an existing local environment name of 1–64 letters, digits, underscores or hyphens starting with a letter or digit.
  - `expiresAt` is UTC RFC 3339 with a trailing Z and up to seven fractional digits. `expectedStateSha256` is the lowercase SHA-256 hex digest of the exact prior file bytes or the string `absent`.
- `ReadEvidence` receives the immutable snapshot. It returns one object from trusted read-only sources with `tenantId`, `subscriptionId`, `operatorAccount`, independently verified `hostname`, ARM `workflow.id` and `workflow.identity.principalId`, and the Graph `application` projection of `id`, `appId`, `signInAudience`, `identifierUris` and `api.requestedAccessTokenVersion`. Only synthetic readers are tested. Display name is a separate deployment prerequisite.
- `Recheck` receives that same snapshot including the expected state digest. The host must atomically consume the current decision once, validating the exact snapshot, saved inputs, identity, deployment evidence and private operation binding. Only a single Boolean true permits staging. A refused or expired decision cannot be retried as an approved one.

## Persistence and receipt

The sole destination is the existing environment directory's `.azure/<environment>/azd-pim-state.json`. An absent checkpoint starts a tenant-bound 1.1 state. Existing state must have the same tenant, schema and core sections, with no application record. Legacy ownership is never promoted. The entrypoint records `optionalResources.sessionRevocation.application` with `ownershipSource` set to `explicitAdoption`. It never runs Post-Provision, imports azd values, repairs applications, creates service principals, applies policies, grants permissions or configures workflows.

The offline implementation supports Linux x64 with local filesystem locking, statx and renameat2. It opens each component without following links. Ancestors must belong to root or the current user and disallow group and other writes. The project must belong to the current user. The existing `.azure` and environment directories must be user-owned with mode 0700. Existing checkpoints must be user-owned regular files with one link and mode 0600. Overrides and unqualified platforms fail closed. The Windows fixture in `tests/AzdPim.Adoption.Tests.ps1` checks refusal before evidence or writes. It does not qualify Windows ACL handling.

The producer verifies the prior digest and expiry before staging. It creates an exclusive sibling at mode 0600, checks its owner, type, link count and mode before writing, flushes, and verifies the staged inode and digest before atomic rename. Creation requires a still-absent destination. It flushes the parent directory and verifies the destination inode, permissions and digest under the lock.

## Standalone writes and migration

On Linux x64, ordinary saves to `.azure/<environment>/azd-pim-state.json` use the same project lock and private replacement protocol. The destination determines this, including when `AZD_PIM_STATE_PATH` resolves to that path. The writer locks before inspecting the current bytes, including first save and pre-adoption migration, and releases after confirming the new file. Busy locks and failed checks stop the save. There is no retry through the ordinary temporary-file path.

For an unadopted standalone environment, the writer can create missing environment directories and migrate a user-owned, single-link legacy file with group or other read bits to mode 0600. This does not grant adoption. An explicit record requires native directory and file protections. An ordinary save must retain the same tenant, application IDs, identifier URI and explicit ownership source. A stale standalone save cannot remove the recorded adoption. Unmanaged custom paths and ordinary saves on other platforms remain supported. Those paths reject explicit ownership.

A single case variant of the top-level timestamp, such as `UpdatedAt`, becomes `updatedAt` during adoption. The value equals the application's `recordedAt`. Existing ambiguous keys fail before evidence collection. The writer parses the completed JSON bytes with the ordinary PowerShell state reader before staging. Only an exact readback can produce a receipt.

## Private result

The result always has `outcome`. Only success includes `receipt`. Never automatically replay a decision.

| Outcome | Meaning |
| --- | --- |
| `declined` | Explicit Boolean refusal before staging. |
| `failedBeforeCommit` | Validation, locking, authority, staging or digest failure before a rename attempt. |
| `commitUncertain` | Replacement was attempted and confirmation failed. PIM makes a read-only reconciliation attempt under lock. Require independent reconciliation before another decision. |
| `ownershipRecorded` | Exact readback succeeded. The only receipt fields are `applicationObjectId`, `applicationClientId`, `ownershipSource` and `stateSha256`. |

## Separate approved lifecycle route

The native deployment wrapper snapshots the existing tenant, subscription, operator, workflow, principal, hostname and application selectors plus `AZD_GUI_APPROVED_PROJECT_ROOT`, `AZD_GUI_APPROVED_ENVIRONMENT` and `AZD_GUI_APPROVED_STATE_SHA256` before importing azd. The host must provide a separately verified checkpoint digest and authorize deployment independently. Environment variables alone cannot establish authority. The working directory and hook project must equal the approved root. The imported environment must match exactly. State path overrides, missing state, unverified digests, foreign tenants and legacy ownership are rejected. This route uses the same private lock and checkpoint writer.

Before planning or writing, an exact Graph GET also checks the deployment display name `azd-pim <environment> - Session Revocation` and the five ownership properties. Ownership alone does not establish deployment eligibility. The ordinary `azure.yaml` hook still calls `Post-Provision.ps1` directly. No activation or live transport is included.
