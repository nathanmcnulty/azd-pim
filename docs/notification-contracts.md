# PIM notification contracts

## Polling runtime boundary

Use the latest Node.js 26.x LTS patch for local checks and CI. From the repository root, run `npm test --offline --prefix src/pim-notification-poller` after installing the locked packages. The callback fixture uses ephemeral loopback TLS and synthetic inputs.

The optional FC1 deployment still selects Node.js 22. The local [component lock](../azd-components.lock.json) pins `flex-scheduled-poller-host` 0.1.0 at source revision `a79ed9ab9ae2ec10ff3d3c50a011d878c9524592`. Its [vendored host](../infra/vendor/Azd.FlexScheduledPoller/flex-scheduled-poller-host.bicep) fixes the runtime without a caller override. The pinned file SHA-256 is `1440b6e809c4642e3cf9af4cf3f50377a2cadfd9713e7c9e6e2e155a2d1bc70b`.

The optional publisher copies the poller's `package.json` and `package-lock.json` into the remote-build ZIP. Their `26.x` engine range excludes the currently pinned host. **Hold deployment and release of this candidate** until a reviewed Node.js 26 host is adopted through the supported component sync and the combined consumer is qualified. Verify remote build, worker startup, identity, notification delivery, state and rollback separately. A local test run cannot establish the deployed version or delivery.

## Notification schemas

`azd-pim` consumes the version 1 notification envelope and delivery-result contracts from `azd-reference`. The exact schema revision and SHA-256 hashes are pinned in `azd-components.lock.json`; these files are portable wire contracts, not a shared renderer, dispatcher, or infrastructure module.

## Polling normalization

The polling Function normalizes each successful PIM activation directory-audit record before routing it:

- `eventType`: `entra.pim.roleActivated`
- `source`: `microsoftGraph.directoryAudit`
- `eventId`: the stable directory-audit event ID
- `correlationId`: the Graph correlation ID, falling back to `eventId`
- `severity`: `high`
- `environment`: azd environment name, tenant ID, subscription ID, and resource group
- `data`: bounded actor, role, and result-reason values needed by the PIM Teams card

The envelope is operational data and can contain administrator PII. It remains inside the Function's normalization and transport path and is never logged wholesale. The Teams renderer remains solution-owned, and the `teams.workflowWebhook` adapter continues to authorize by possession of its protected webhook URL.

## Route results

Each evaluated polling route produces one version 1 result with logical route `admin-primary`, audience `admin`, and transport `teams.workflowWebhook`. The Function logs it with the `AZD_NOTIFICATION_DELIVERY_RESULT` prefix and also returns it to the Functions host for testability. Timer execution does not depend on the return value.

The idempotency key is lowercase SHA-256 over UTF-8 text:

```text
tenantId + "\n" + eventType + "\n" + eventId + "\n" + route.id
```

| Polling observation | V1 result | What the evidence establishes |
| --- | --- | --- |
| Teams Workflow returns 2xx | `succeeded`, attempt 1, with HTTP status | The callback endpoint accepted the POST. This result is logged before the Blob write. |
| The exact stable event ID is present in the poller's watermark | `alreadyDelivered`, attempt 0 | The poller suppressed a repeat. A baseline entry can produce the same result as a previously accepted and persisted event. The watermark stores IDs and timestamps, with no record of how an ID entered it. |
| First run selects the event for baselining | `skipped`, `initialBaseline`, attempt 0 | The poller selected the event for suppression and made no POST. It logs the result before adding the event ID to the pending watermark and attempting the conditional Blob write. Verify that the write persisted the exact event ID in that environment before treating the event as checkpointed. |
| Webhook setting is missing or blank | `failed`, `destinationUnavailable`, `TeamsDestinationMissing`, attempt 0 | There was no configured destination and no POST. |
| Webhook returns HTTP 404 or 410 | `failed`, `destinationUnavailable`, `TeamsHttp404` or `TeamsHttp410`, attempt 1 | The attempted callback reported an unavailable endpoint. Invalid URLs and authentication or authorization failures have separate categories. |
| No acknowledgement is received | `failed`, `unknown` or `timeout`, attempt 1 | The outcome is ambiguous. The endpoint may have accepted the POST. |
| Blob write returns HTTP 412 after acknowledgement | Earlier `succeeded` remains in the log, followed by a watermark update error | The conditional write failed. Read the current watermark to determine whether the exact event is now tracked. The conflict alone establishes neither prior completion nor a concurrent delivery reservation. |

For exact prior completion at the polling boundary, correlate a 2xx result with a successful watermark write for the same event and environment. Use the stable audit event ID and route key to correlate records. For recipient-visible proof, have an authorized observer confirm the matching card in the intended Teams conversation using its audit event ID and correlation ID. Keep that observation separate from the provider acknowledgement and record only redacted evidence in operator reports.

The result never contains envelope `data`, administrator names, recipient or destination identifiers, webhook URLs, authorization headers, tokens, rendered cards, provider bodies, or raw exceptions. Provider and transport failures are converted to safe codes before logging or throwing. A Teams acknowledgement followed by a watermark-write failure can still result in another callback attempt; the stable event ID and route idempotency key make that at-least-once boundary visible.

## Sentinel boundary

Sentinel mode observes the same Graph directory-audit operation and already carries stable `ActivationEventId` and `CorrelationId` dimensions. It therefore maps conceptually to the same `entra.pim.roleActivated` event and `teams.workflowWebhook` transport.

Its actual adapter boundary is different: Azure Monitor sends the Common Alert Schema to a Consumption Logic App, which renders and posts the Teams card. The current workflow has no access-controlled durable sink for administrator-facing route results, so it does not manufacture a polling-style result or log the alert payload as an envelope. A real activation, alert instance, Logic App run, and Teams delivery remain the Sentinel end-to-end proof. A future Sentinel result adapter should adopt the same schemas only when it has a safe result sink and can calculate the canonical key from the individual activation event.

## Callback acknowledgement policy

The polling adapter accepts only an absolute HTTPS destination without user information, fragments or embedded whitespace/control characters. It makes one POST per evaluated event, handles redirects manually, and bounds waiting for response headers to ten seconds. This fixed deadline leaves room inside the default five-minute polling cadence; it is not a recipient-delivery deadline. Provider bodies are discarded and never used as failure evidence.

No HTTP response produces `TeamsTransportError` (`unknown`) or `TeamsAcknowledgementTimeout` (`timeout`). These and HTTP 408, 429 and 5xx are marked retryable. The adapter makes no immediate retry and follows no redirect. Callback failures stop before advancing the event or query watermark. A later timer invocation can pick up the same event within the bounded query window if its ID remains absent, even when an earlier result carried `retryable: false`. The retry flag describes the failure. The query window and exact watermark membership govern automatic replay.

Before a manual replay, coordinate with the scheduled poller and inspect the exact event's current watermark entry, correlated callback and workflow evidence, and the intended Teams conversation. Preserve the watermark and avoid deleting it or enabling initial-lookback sends to force a retry. If acceptance remains ambiguous or a 412 follows an acknowledgement, reconcile the available evidence before initiating another send. A repeated POST can produce a second card even when it has the same logged route key. For an unavailable destination, confirm the intended webhook configuration before resuming or replaying.

Offline fixtures cover the pinned v1 acceptance vector, replay suppression after a persisted acknowledgement and after a baseline, missing and unavailable destinations, and the conditional-write conflict. Local TLS fixtures exercise accept-then-drop, stalled headers, redirects, HTTP 408/429/500 and later stable-key replay. Recipient-visible qualification remains PIM-002.

## Optional resource boundary

The `sentinel` option uses Azure Monitor scheduled-query rules against an existing workspace; it does not create Microsoft Sentinel analytics rules. KQL, event dimensions and Teams card rendering remain solution-owned. The compiled root gates polling, alert and revocation modules independently: default plan mode, or enforced mode with notification mode `none` and revocation disabled, selects no nested resource or role assignment. Tests inspect the actual compiled templates, including the enabled alternatives. These compile-time observations do not prove effective tenant permission state.

`azd-permissions.json` records a source-hashed partial inventory of the existing optional poller requirements and explicit baseline gaps. No role, scope, default, component pin, watermark schema or permission-grant implementation changes with this hardening; permission metadata and catalog display fields are not grant approvals.
