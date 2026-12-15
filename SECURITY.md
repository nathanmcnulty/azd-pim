# Security policy

## Reporting a vulnerability

## Reporting a vulnerability

Report suspected vulnerabilities through GitHub's private
[Report a vulnerability](https://github.com/nathanmcnulty/azd-pim/security/advisories/new)
flow for this repository. Do not open a public issue containing
credentials, access tokens, tenant or subscription identifiers, webhook URLs,
callback signatures, Function keys, device or user data, or Microsoft Graph
payloads. Include the affected component, deployment phase, reproducible
behavior, expected security boundary, and a suggested mitigation when
available. Redact identifiers and secrets from logs before attaching them.

## Response targets

Use the private advisory to request a status update and coordinate response timing. Flag active exposure in the initial report.

## Safe disclosure

Treat an exposed Teams Workflow callback URL, Function key, or other
authentication material as compromised: rotate or revoke it before submitting
the report. This project uses managed identities where possible and is designed
not to retain client secrets, delegated user tokens, raw Graph audit records, or
full PIM configuration in its reports.

## Supported versions

Security fixes are maintained on the default `main` branch only. Release tags,
including `v1.0.0`, are outside the current security maintenance policy.

## Response targets

This project has one maintainer, who aims to acknowledge private reports and
follow up with an initial assessment or next steps as availability allows.
Response and remediation times vary.

## Safe disclosure

Keep vulnerability details private until impact has been assessed and a fix,
mitigation, or coordinated disclosure decision is available. Do not publish
credentials, access tokens, tenant-specific values, callback signatures,
Function keys, device or user data, or sensitive Graph payloads in public
issues, pull requests, examples, or release bundles.
