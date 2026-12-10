# CHANGELOG (v1.1.X)

## 1.1.1 🚀 (2026-12-10)

### ⚠️ Backwards incompatible changes for 1.1.0
 * [[`PR-121`](https://github.com/deployex/observer_web/pull/121)] `:read_only` access no longer shows a process's state, dictionary or LiveView assigns, nor the internal state, dictionary, messages and stack of a dumped process, and no longer allows uploading a crash dump. Resolvers that return a keyword list must add `inspect_state: true` and `upload_crashdump: true` to keep them; `:all` is unchanged

### Bug fixes
 * [[`PR-123`](https://github.com/deployex/observer_web/pull/123)] Stop creating an atom for every monitored process or port and for every node's metric table; the VM never frees atoms
 * [[`PR-120`](https://github.com/deployex/observer_web/pull/120)] Export `observer_dashboard/1,2` and `observer_api/1,2` in `.formatter.exs` (it exported `live_dashboard/1,2`), so `mix format` in apps with `:observer_web` in `import_deps` keeps the router macros without parentheses

### Enhancements
 * [[`PR-121`](https://github.com/deployex/observer_web/pull/121)] Add the `:inspect_state` and `:upload_crashdump` access actions; without `:inspect_state` the state is never requested from the process
 * [[`PR-121`](https://github.com/deployex/observer_web/pull/121)] Register the crash dump upload only when the parser is available and the user may upload
 * [[`PR-121`](https://github.com/deployex/observer_web/pull/121)] Read only memory figures when refreshing a monitored process, instead of its full info and state
 * [[`PR-121`](https://github.com/deployex/observer_web/pull/121)] Add a "Running in production" checklist to the installation guide
 * [[`PR-122`](https://github.com/deployex/observer_web/pull/122)] Add `GET /process` to the JSON API: one process in detail, without its state
 * [[`PR-122`](https://github.com/deployex/observer_web/pull/122)] Add `GET /apps/tree` to the JSON API: an application's supervision tree, bounded by `depth` and `limit`
 * [[`PR-122`](https://github.com/deployex/observer_web/pull/122)] Add `sort_by`, `limit` and `total` to `GET /ets`, and the Observer Web `version` to the JSON API index
 * [[`PR-122`](https://github.com/deployex/observer_web/pull/122)] Explain an empty `GET /logs`, `GET /metrics/data` or `GET /crashdump` result with a `hint` when configuration is the cause
 * [[`PR-119`](https://github.com/deployex/observer_web/pull/119)] Count connected Phoenix LiveView sockets from each channel's process dictionary instead of fetching its whole state with `:sys.get_state/2` on every poll

# 🚀 Previous Releases
 * [1.1.0 🚀 (2026-12-10)](https://github.com/deployex/observer_web/blob/v1.1.0/CHANGELOG.md)
 * [1.0.0 🚀 (2026-11-29)](https://github.com/deployex/observer_web/blob/v1.0.0/CHANGELOG.md)
 * [0.2.10 🚀 (2026-11-13)](https://github.com/deployex/observer_web/blob/v0.2.10/CHANGELOG.md)
 * [0.2.9 🚀 (2026-10-30)](https://github.com/deployex/observer_web/blob/v0.2.9/CHANGELOG.md)
 * [0.2.8 🚀 (2026-07-21)](https://github.com/deployex/observer_web/blob/v0.2.8/CHANGELOG.md)
 * [0.2.7 🚀 (2026-07-14)](https://github.com/deployex/observer_web/blob/v0.2.7/CHANGELOG.md)
 * [0.2.6 🚀 (2026-07-13)](https://github.com/deployex/observer_web/blob/v0.2.6/CHANGELOG.md)
 * [0.2.5 🚀 (2026-07-07)](https://github.com/deployex/observer_web/blob/v0.2.5/CHANGELOG.md)
 * [0.2.4 🚀 (2026-05-15)](https://github.com/deployex/observer_web/blob/v0.2.4/CHANGELOG.md)
 * [0.2.3 🚀 (2026-02-27)](https://github.com/deployex/observer_web/blob/v0.2.3/CHANGELOG.md)
 * [0.2.2 🚀 (2025-11-10)](https://github.com/deployex/observer_web/blob/v0.2.2/CHANGELOG.md)
 * [0.2.1 🚀 (2025-10-27)](https://github.com/deployex/observer_web/blob/v0.2.1/CHANGELOG.md)
 * [0.2.0 (2025-10-27)](https://github.com/deployex/observer_web/blob/v0.2.0/CHANGELOG.md)
 * [0.1.12 (2025-10-12)](https://github.com/deployex/observer_web/blob/v0.1.12/CHANGELOG.md)
 * [0.1.11 (2025-08-29)](https://github.com/deployex/observer_web/blob/v0.1.11/CHANGELOG.md)
 * [0.1.10 (2025-05-26)](https://github.com/deployex/observer_web/blob/v0.1.10/CHANGELOG.md)
 * [0.1.9 (2025-05-07)](https://github.com/deployex/observer_web/blob/v0.1.9/CHANGELOG.md)
 * [0.1.8 (2025-04-03)](https://github.com/deployex/observer_web/blob/v0.1.8/CHANGELOG.md)
 * [0.1.7 (2025-03-21)](https://github.com/deployex/observer_web/blob/v0.1.7/CHANGELOG.md)
 * [0.1.6 (2025-03-21)](https://github.com/deployex/observer_web/blob/v0.1.6/CHANGELOG.md)
 * [0.1.5 (2025-02-26)](https://github.com/deployex/observer_web/blob/v0.1.5/CHANGELOG.md)
 * [0.1.4 (2025-02-11)](https://github.com/deployex/observer_web/blob/v0.1.4/CHANGELOG.md)
 * [0.1.3 (2025-02-08)](https://github.com/deployex/observer_web/blob/v0.1.3/CHANGELOG.md)
 * [0.1.2 (2025-02-08)](https://github.com/deployex/observer_web/blob/v0.1.2/CHANGELOG.md)
 * [0.1.0 (2025-01-06)](https://github.com/deployex/observer_web/blob/v0.1.0/CHANGELOG.md)
