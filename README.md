# AI Bridge

AI Bridge is a local [MCP](https://modelcontextprotocol.io) server that lets a ChatGPT conversation run Claude Code
tasks on your own Mac. ChatGPT plans and reviews the work. Claude Code does the work headless (`claude -p`) in a
project you have approved, under your own login. The bridge records verified evidence: the exact diff, the test
runs, permission denials and the updated `STATUS.md`. Each review is then based on what actually happened, not just
on what the agent reports.

```
ChatGPT (web) ──HTTPS──▶ tunnel ──▶ 127.0.0.1:8787/mcp ──▶ claude -p … (project dir)
                 OAuth 2.1 + PKCE      bridge (Dart)          stream-json → evidence
```

## Features

- **Task execution.** One task per project at a time. Tasks are cancellable, with time limits and exact-repeat
  protection.
- **Verified evidence.** Every task records:
  - its git diff
  - test, analyze and build runs, with their outcomes
  - errors, sorted into classes
  - Claude Code's own claims, kept separate from the bridge-verified facts
- **Independent review loop.** ChatGPT records `reviewed` or `needs_correction`, and corrections are chained to the
  run they fix.
- **Automation you control.** Pause, stop and resume are available everywhere.
  - Proposed next assignments are published in full before launch.
  - Optional bounded batches, and optional persistent autonomy.
- **Owner approvals.** Protected operations (deploys, publishing, migrations, credentials) always need an explicit,
  recorded owner authorization.
- **Monitor dashboard.** A live dashboard for runs, evidence, approvals and a request queue, in two versions you
  choose between: the Flutter Monitor at `/monitor` and the HTML Monitor at `/monitor/html/` (see "Choosing a
  Monitor").
- **Remote access.** OAuth for ChatGPT, plus one of:
  - a Cloudflare quick or named tunnel
  - your own VPS relay
  - OpenAI's Secure MCP Tunnel
- **Background services.** launchd agents keep the bridge, the tunnel and an optional ChatGPT handoff agent running.

## Requirements

- macOS, with the Xcode Command Line Tools (the launcher compiles small Swift helpers)
- [Dart](https://dart.dev/get-dart) 3.9 or later, and Git
- [Claude Code](https://docs.anthropic.com/en/docs/claude-code), signed in with `claude auth login`
- [Flutter](https://docs.flutter.dev/get-started/install) (stable channel), on `PATH` or named by `FLUTTER_BIN`, for
  the Flutter Monitor. Its build (`web/monitor_flutter`) is not in git: `./bridge check`, `serve` and `up` build it
  when it is missing or older than `frontend/`. Without Flutter they print a warning and the HTML Monitor still works
- Optional: `cloudflared` for a tunnel

## Choosing a Monitor

The Flutter Monitor is the primary dashboard (`./bridge monitor` opens it). A plain HTML backup Monitor is also
served on the same API, sign-in and security checks for environments without a Flutter build:

| Monitor | Address | Built from | Notes |
|---|---|---|---|
| Flutter Monitor (primary) | <http://127.0.0.1:8787/monitor> | `frontend/` (built into `web/monitor_flutter`) | Opened by `./bridge monitor`; phone, tablet and desktop layouts |
| HTML Monitor (backup) | <http://127.0.0.1:8787/monitor/html/> | `web/monitor` (plain HTML and JavaScript, no build) | Zero-build fallback dashboard on the same API |

Remotely (through the relay), both ask you to sign in at `/monitor/login`.

## Quick start

```bash
git clone <repository-url> ~/projects/ai-bridge
cd ~/projects/ai-bridge
cp config/bridge.example.json config/bridge.json
```

Then edit `config/bridge.json` (see [Configuration](#configuration)) and register at least one of your own Git
repositories under `projects`. At a minimum set each project's `id`, `name`, `path` and `branch`. If something
else already uses port 8787, choose another `port` and use the same port in the tunnel's `--url`.

Claude Code runs in a sandbox that can read only the project folder and the directories listed in
`claude.filesystem_read_paths`. Add your toolchain directories there (for example your Flutter SDK, such as
`"/Users/you/flutter"`), otherwise Claude Code cannot run your analyzer or tests.

Each project needs a `STATUS.md` at its root (or the file named by `status_file`): a few lines saying where the project
stands. ChatGPT reads it first.

Next:

```bash
brew install cloudflared   # only when using the Cloudflare tunnel
./bridge check             # validates the config and your projects
./bridge verify-auth       # checks the Claude Code login without starting a task
./bridge set-passphrase    # the passphrase you enter when approving ChatGPT's OAuth connection
./bridge serve             # runs the bridge and tunnel in this terminal (Ctrl+C stops it); good for a first try
./bridge monitor           # opens the dashboard (http://127.0.0.1:<port>/monitor)
```

When it works, use `./bridge up` instead of `serve`: it installs launchd services that keep the bridge running in the
background (`./bridge down` stops them).

**Important with a quick tunnel:** ChatGPT cannot edit a plugin's URL, so a changed URL means re-adding the plugin.
Stopping `serve` (Ctrl+C) also stops the tunnel and the next start gets a new URL. With `./bridge up`, use
`./bridge restart` (or `./bridge down --keep-tunnel`): the tunnel and its URL survive bridge restarts, though not a
reboot. For a URL that never changes, set up a named Cloudflare tunnel or your own relay (see the guide).

### Connect ChatGPT

1. Run `./bridge status` and copy the **ChatGPT MCP server URL** (`https://…/mcp`). Opening this URL in a browser
   shows `{"error":"unauthorized"}`. That is expected: only an OAuth-connected client such as ChatGPT may use it.
2. In ChatGPT, open **Settings → Plugins**, choose **+ → Add custom MCP server**, paste the URL and select **OAuth**.
3. Approve the connection on the bridge's page with your passphrase.
4. In a conversation, `@`-mention the plugin, for example: "read the project status of my-app".

A `trycloudflare.com` quick-tunnel URL changes whenever the tunnel restarts. For daily use, set up a stable URL:
either a named Cloudflare tunnel or your own relay. See the [guide](docs/GUIDE.md).

## Configuration

Everything specific to you lives in `config/bridge.json`. It is gitignored; the committed template is
[`config/bridge.example.json`](config/bridge.example.json). The most important settings:

| Key | Meaning |
|---|---|
| `port` | Local port of the MCP server (default `8787`) |
| `state_dir` | Durable state: executions, evidence, OAuth tokens, logs (default `~/.ai-bridge`) |
| `public_url` | Your stable HTTPS URL, when you have one |
| `auth.mode` | `oauth` (default). Never use `none` on an exposed endpoint |
| `tunnel` | `quick` or `named` Cloudflare tunnel settings |
| `max_concurrent_tasks` | Tasks allowed to run at once across all projects |
| `claude` | Defaults for Claude Code: `permission_mode`, `max_duration_minutes`, environment to remove, extra readable paths |
| `projects[]` | One entry per approved repository (see below) |
| `services.label_prefix` | launchd label prefix (default `com.ai-bridge`) |
| `workspace_root` | Parent directory of your registered projects |

Each project entry:

| Key | Meaning |
|---|---|
| `id`, `name` | Stable identifier used by ChatGPT and the CLI, and its display name |
| `path`, `branch` / `allowed_branches` | The repository and the branch(es) tasks may run on |
| `status_file` | The project's status document (default `STATUS.md`) |
| `instruction_files`, `context_files` | Files ChatGPT reads as project instructions and context |
| `claude` | Per-project overrides: `model`, `effort`, `max_duration_minutes`, `extra_disallowed_tools` |
| `testing_notes`, `test_command_patterns`, `verify_commands` | How the project is tested, and the commands the bridge itself runs after a task |
| `governance` | `standard` (all review gates) or `simple` (minimal gates) |
| `initial_automation_state` | For example `stopped`, so a new project stays inactive until you enable it |

The full configuration reference is in [docs/GUIDE.md](docs/GUIDE.md#configuration-reference-configbridgejson).

## Everyday commands

```bash
./bridge status                                  # services, URL, running tasks
./bridge automation pause --project my-app       # pause | stop | resume | status
./bridge autonomy enable --project my-app        # optional persistent autonomous development
./bridge help                                    # every command
```

## Security model, in short

- The bridge listens on `127.0.0.1`. Remote access goes only through your tunnel or relay, and requires OAuth 2.1 with
  PKCE approved with your passphrase. Five wrong passphrases (from anyone) lock approval for 15 minutes;
  `./bridge unlock` on the Mac ends the lockout early.
- Claude Code runs only in registered projects and only on allowed branches, with a deny list for destructive
  commands (`git push`, deploys, publishing and so on). The deny list is extendable per project.
- Credentials and API keys in the bridge's environment never reach Claude Code (subscription-only authentication).
- Protected operations are never run because ChatGPT or an agent says so. Each needs a recorded owner authorization
  bound to its exact scope.

See [docs/GUIDE.md](docs/GUIDE.md) for the complete security model.

## Documentation

- [docs/GUIDE.md](docs/GUIDE.md): the complete guide, covering every tool, the review and handoff workflow,
  automation and autonomy, the Monitor, tunnels and relays, background services, configuration and troubleshooting
- [AGENTS.md](AGENTS.md): rules for AI agents (and humans) changing this repository

## Development

```bash
dart pub get
dart analyze
dart run tool/build_monitor.dart                 # Monitor tests, analysis and release build into web/monitor_flutter
(cd frontend && flutter analyze && flutter test) # Flutter Monitor tests only
dart test                                        # server and headless-browser tests (needs Chrome and a Monitor build)
```

The Flutter Monitor's source is `frontend/` (see [frontend/README.md](frontend/README.md)); the Bridge serves its
build in `web/monitor_flutter` at `/monitor`. After changing `frontend/`, rebuild it (or let `./bridge check` do it).
The backup HTML Monitor in `web/monitor` is served as-is at `/monitor/html/`; its browser tests run in `dart test`.
