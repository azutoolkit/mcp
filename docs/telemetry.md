# Live telemetry

Use the coordinated CLI's snapshot export to share the same application data with the HUD and MCP:

```sh
mkdir -m 700 /absolute/private/path/store
azu dev --snapshot /absolute/private/path/store/snapshot.json
```

Set that path as the workspace's `snapshot`. Plain mode is also supported:

```sh
azu dev --ui plain --snapshot /absolute/private/path/store/snapshot.json
```

The CLI retains ownership of the application's private Unix socket and atomically publishes the latest snapshot. MCP reads the file; it does not register another CQL subscriber. Existing `Azu::CQL.attach` instrumentation remains authoritative.

Responses distinguish `available`, `empty`, `disabled`, `unavailable`, and `stale`. Older applications may not export every section. Metrics retain their original windows: recent requests are not a complete access log. A missing session provider is unavailable, and cookie sessions do not become a fabricated active-session count.

The server filters fields, bounds collections, removes sensitive payloads, and normalizes SQL literals. Production snapshots should already be sanitized by the existing read-only monitoring publisher. This server does not enable the development dashboard in production.

Optional cache, mailer, session and component integrations must publish their existing telemetry. The snapshot exposes no sending of email, no revoking of sessions and no SQL execution. Redis connectivity must never be interpreted as worker health.

Authentication frames are coalesced with the application snapshot, retain their own capture time, and are cleared when the app process changes. A source that stops reporting becomes stale even while other application metrics continue arriving. Generated `.env` file contents are hidden from model-facing generator previews; exact bytes remain in the private plan for terminal review and hash-checked application.

## Asking the app instead

A workspace with an [`app`](configuration.md#the-running-app) also has tools that ask the running app over loopback HTTP. Traces and the catalog are read-only and hold no statement values, cache keys, addresses of called services, headers or bodies. The path of a request is shown as the dashboard shows it, with secrets in its query replaced.

Two tools can do more, and are off until your configuration turns them on: `azu_data_query` runs one reading statement on the development database, and `azu_endpoint_call` sends a request to the app. Neither works in a production workspace, and no tool runs a statement that writes.
