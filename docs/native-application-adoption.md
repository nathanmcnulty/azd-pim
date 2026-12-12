# Offline application ownership contract

`scripts/Adopt-Application.Native.ps1` is an in-process PowerShell 7.6 contract for a future verified host. No GUI selector, transport or lifecycle hook is enabled. The script does not authenticate the caller. A caller-supplied boolean or script block alone cannot prove native authority. Cross-process transport remains unqualified.

The host must pin the entrypoint and both modules, bind the project and environment, and hold exclusive access to the safe local project through readback. Separate hash checks and file rename cannot provide atomic compare-and-swap against another writer. Operation identity, Graph generation, saved application selectors and prior deployment evidence stay private to the host.

## Inputs

- `Decision` is an IDictionary. Exactly these fields are accepted. All are strings except the Boolean `approved`, which must be true.
  - `tenantId`, `subscriptionId`, `workflowPrincipalId`, `objectId` and `clientId` are lowercase, nonzero, hyphenated UUIDs.
  - `operatorAccount` is a lowercase UPN. `workflowResourceId` is the lowercase Logic workflow ARM ID under that subscription. `hostname` is a bare lowercase DNS name.
  - `environment` is an existing local environment name of 1–64 letters, digits, underscores or hyphens starting with a letter or digit.
  - `expiresAt` is UTC RFC 3339 with a trailing Z and up to seven fractional digits. `expectedStateSha256` is the lowercase SHA-256 hex digest of the exact prior file bytes or the string `absent`.
- `ReadEvidence` receives the immutable snapshot. It returns one object from trusted read-only sources with `tenantId`, `subscriptionId`, `operatorAccount`, independently verified `hostname`, ARM `workflow.id` and `workflow.identity.principalId`, and the Graph `application` projection of `id`, `appId`, `signInAudience`, `identifierUris` and `api.requestedAccessTokenVersion`. Only synthetic readers are tested. Display name remains a separate standalone deployment check.
- `Recheck` receives that same snapshot including the expected state digest. The host must atomically consume the current decision once, validating the exact snapshot, saved inputs, identity, deployment evidence and private operation binding. Only a single Boolean true permits staging. A refused or expired decision cannot be retried as an approved one.

## Persistence and receipt

The sole destination is the existing environment directory's `.azure/<environment>/azd-pim-state.json`. An absent checkpoint starts a tenant-bound 1.1 state. Existing state must have the same tenant, schema and core sections, with no application record. Legacy ownership is never promoted. The entrypoint records `optionalResources.sessionRevocation.application` with `ownershipSource` set to `explicitAdoption`. It never runs Post-Provision, imports azd values, repairs applications, creates service principals, applies policies, grants permissions or configures workflows.

Expiry and prior bytes are rechecked before staging and immediately before same-directory rename. Exact readback gates the single receipt containing `applicationObjectId`, `applicationClientId`, `ownershipSource` and `stateSha256`. A failed readback after rename means the outcome is uncertain. Reconcile local state before any new decision. No rollback or live deployment is implied.
