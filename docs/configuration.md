# Configuration and trust

Keep configuration outside repository-controlled files, for example `~/.config/azu-mcp/config.yml`. Use absolute workspace paths. Configuration is explicit: the server never scans your home directory or fetches repositories automatically.

```yaml
state_dir: /absolute/private/path/azu-mcp-state
workspaces:
  store:
    root: /absolute/path/to/store
    trusted: true
    environment: development
    azu: /absolute/path/to/azu
    crystal: crystal
    # Optional; completion needs a tested Crystalline executable.
    crystalline: /absolute/path/to/crystalline
    snapshot: /absolute/private/path/store/snapshot.json
    # Optional; the running development app, for its traces and catalog.
    app:
      url: http://127.0.0.1:4000
    # Reference checkouts when an installed source is unavailable.
    repositories:
      azu: /absolute/path/to/azu
      cql: /absolute/path/to/cql
      joobq-pro: /absolute/path/to/authorized/joobq-pro
```

Untrusted workspaces support manifest inspection and source/documentation tools. Trust enables compiler macros, tests, CLI adapters, and application initializers. Trust is an execution decision, not a sandbox: all run with your OS account's permissions. Use a separate account/container for untrusted applications.

## The running app

`app` says where the workspace's development app answers. An unknown key under it is an error.

| Key | Default | Effect |
| --- | --- | --- |
| `url` | required | `http://`, a loopback host (`127.0.0.1`, `localhost`, `[::1]`) and the app's port. Nothing else is accepted |
| `dashboard` | `/dev-dashboard` | Where the app mounts `Azu::Handler::DevDashboard` |
| `query` | `false` | `azu_data_query` may read rows of the development database |
| `call` | `false` | `azu_endpoint_call` may send `GET` and `HEAD` to the app |
| `writes` | `false` | With `call`, it may also send `POST`, `PUT`, `PATCH` and `DELETE` |
| `headers` | none | Sent with each `azu_endpoint_call`, for example `Authorization: Bearer DEVELOPMENT_TOKEN`. A model never sees them |

With only `url`, the client can read traces and the catalog. Turn the others on only when the model behind your client may see what your development database holds and change it: a query or an answer can contain anything that is in there. They also need `trusted: true` and `environment: development`. A tool that is off is listed and refuses, naming the key a person has to set.

The state directory is private and contains the SQLite knowledge index and reviewed operation records, including generated source. It must not be committed or shared. Configure a separate state directory per OS identity; restrict backups and retention accordingly.

`shard.lock` provides dependency identity. Installed sources take precedence over reference checkouts. Working-tree references are labeled, not represented as a verified release. Missing or excluded sources remain unavailable. No inference of compatibility is made from version numbers alone.

Use `azu-mcp check --config PATH` to validate configuration. `azu mcp setup PATH` prints a client configuration snippet and does not overwrite editor settings. Set `AZU_MCP_BINARY` when the CLI should launch a binary outside PATH.

JoobQ Pro requires an explicit `repositories.joobq-pro` entry even when it is installed under `lib/`. Removing that entry revokes search access immediately; refresh removes its indexed rows. Database files and backups may retain deleted pages until you securely retire the index.
