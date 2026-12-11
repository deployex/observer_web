# CHANGELOG (v1.3.X)

## 1.3.1 🚀 (unreleased)

### Enhancements
 * [[`PR-130`](https://github.com/deployex/observer_web/pull/130)] Read a crash dump through the JSON API: `POST /crashdump/load` parses one of the dumps `GET /crashdump` lists and needs the `:load_crashdump` access action, `GET /crashdump/info` answers with why and when the node crashed, `GET /crashdump/processes` ranks its processes, and `GET /crashdump/process` returns one of them, with what it held only for `:inspect_state`. `GET /crashdump` now also says which dump is loaded, under `loaded`
 * [[`PR-129`](https://github.com/deployex/observer_web/pull/129)] Add the `:load_crashdump` access action for loading a dump from `crashdump_dirs` on the Crashdump page. `:all` has it and `:read_only` does not, so a read-only user, who could load a host dump before, now sees the list with its `LOAD` buttons disabled, and can still browse a dump someone else loaded. A custom resolver that returns a keyword list has to add `load_crashdump: true` to keep the button

## 1.3.0 🚀 (2026-12-10)

### Bug fixes
 * [[`PR-128`](https://github.com/deployex/observer_web/pull/128)] Stop `:dbg` from the tracer server when a session reaches `max_messages`, so a session started right after it keeps its trace patterns. Stopped from the trace handler, `:dbg` could still be shutting down and the next session saw one event or none until its timeout

### Enhancements
 * [[`PR-125`](https://github.com/deployex/observer_web/pull/125)] Add `POST /trace` to the JSON API: trace one function with the `count`, `duration` or `display` tool in a single blocking request, bounded by `max_messages` and `timeout_seconds`. It needs the `:start_trace` access action, and the `display` tool, which returns call arguments, also needs `:inspect_state`
 * [[`PR-125`](https://github.com/deployex/observer_web/pull/125)] Add `GET /trace` (tracer status, tools and limits) and `GET /trace/functions` (the functions of a loaded module) to the JSON API
 * [[`PR-125`](https://github.com/deployex/observer_web/pull/125)] Enforce the tracer's limits in `ObserverWeb.Tracer.start_trace/2` (10000 messages, 300 seconds) instead of only in the pages' form fields
 * [[`PR-127`](https://github.com/deployex/observer_web/pull/127)] Show the current access level (`:all`, `:read_only`, or a custom resolver's own value) next to the user label in the dashboard's settings dropdown

# 🚀 Previous Releases
 * [1.2.0 🚀 (2026-12-10)](https://github.com/deployex/observer_web/blob/v1.2.0/CHANGELOG.md)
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
