# AI Bridge Monitor (Flutter web)

This is the primary Flutter web dashboard for AI Bridge. The Bridge serves it at `/monitor` (for example
<http://127.0.0.1:8787/monitor>; `./bridge monitor` opens it). A plain HTML backup Monitor (`web/monitor`) stays
available at `/monitor/html/` on the same API; see "Choosing a Monitor" in the main README.

## How it works

The app uses the Bridge's existing authenticated `/monitor/api` endpoints and its server-sent event streams. It has no
execution, review or authorization engine of its own. Signals publish only the presentation slices that changed;
forms own their controllers, pinned target/version and drafts. Get_it creates the typed Dio client and the event
transport once. Every mutation needs an explicit user action and is never resent automatically. Each POST carries the
Monitor's custom action header and the backend's own confirmation text.

The Bridge serves the release build from `web/monitor_flutter/` under the same rules as its API: loopback and
same-macOS-account checks for local use, sign-in for remote use, same-origin checks on every file and data request,
and a strict Content-Security-Policy (`script-src 'self' 'wasm-unsafe-eval'`, no framing, no form posts).

## Requirements and building

Flutter (stable channel) is required. Put `flutter` on PATH or set `FLUTTER_BIN`.

From the repository root:

```bash
dart run tool/build_monitor.dart
```

This resolves the pinned dependencies, runs `flutter test` and `flutter analyze`, builds a CSP-compatible,
self-contained release (`--csp --no-web-resources-cdn --base-href /monitor/`), and stages it in the git-ignored
`web/monitor_flutter/`. The previous build moves to the ignored `build/` directory. Nothing is started or restarted,
and no authority changes. The generated bootstrap registers no service worker and loads nothing from a CDN.

`web/monitor_flutter/` is not in git, so a fresh clone has no build. `./bridge check`, `serve` and `up` (and `start`,
`run`, `restart`) build it when it is missing or older than `frontend/`, and print a clear warning when Flutter is
not installed. If the build is missing, `/monitor` shows a page explaining how to build it, with a link to the HTML
Monitor.

## Remote owners

On the remote dashboard, an owner signed in with the passphrase gets the controls granted by the backend's overview
`capabilities`:

- Approval Center decisions and approvals.
- New Task (`task_creation`).
- Pause/Stop/Resume Automation (`automation_controls`).
- Stop Execution (`execution_stop`).
- MCP event subscriptions (`subscriptions`).

The backend runs its own checks on each one. Every other workflow or scope control is local-only, and a remote viewer
gets none. Free Development Instructions keep the existing operation scope, and protected exclusions stay mandatory.
The backend rejects stale versions, worktrees and reviews, and duplicate successors.

## Tests

```bash
cd frontend && flutter analyze && flutter test
```

Widget tests cover:

- stale identity, lifetime and connection handling
- one-paste extraction and scope meanings
- desktop, tablet and phone layouts
- exact target submission and historical pinning
- output pagination
- focus, selection, scroll and draft stability over 100 updates
- New Task and the approval of a proposed next assignment

Root Dart tests (`test/flutter_static_routes_test.dart` and others) check how the real server serves the Monitor and
its security headers. The headless-Chrome tests drive the real build and skip when it has not been built. Use the
existing backend test fixtures only; never launch real project tasks as smoke tests.
