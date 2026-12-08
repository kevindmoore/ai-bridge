# AI Bridge

A local MCP server that lets your existing ChatGPT web conversation read a
project's `STATUS.md`, start a Claude Code task in an approved project on this
Mac, and retrieve the verified result. ChatGPT remains the orchestrator.
Claude Code runs headless (`claude -p`) on your machine with your own login.

```
ChatGPT (web) ──HTTPS──▶ tunnel ──▶ 127.0.0.1:8787/mcp ──▶ claude -p … (project dir)
                 OAuth 2.1 + PKCE      bridge (Dart)          stream-json → evidence
```

## What ChatGPT gets

| Tool | Kind | What it does |
|---|---|---|
| `get_project_status` | read-only | Full STATUS.md (paged only above 60k chars, with a notice), latest entry headline, and lines about issues, evidence and next actions |
| `get_project_context` | read-only | Instruction files (an outline when large; `section=` reads one section), git branch, commits and uncommitted summary, testing notes, safety settings |
| `run_claude_task` | write | Starts Claude Code with the assignment and returns an `execution_id` at once. One task per project; exact repeats are rejected. Optional `follows_execution_id` chains cycles and prevents duplicate continuations |
| `get_task_result` | read-only | Progress while running. When finished: Claude's final response (marked unverified), plus bridge-verified evidence: exit status, the git diff of exactly what the task changed, whether STATUS.md changed and its new text, test commands seen in the transcript, bridge-run verify commands, permission denials, stderr |
| `stop_claude_task` | write | SIGTERM to the whole process tree, then SIGKILL. Logs and partial evidence are kept |
| `get_execution_summary` | read-only | Compact overview: state, times, auth method, exit code, changed files, verified test outcomes, classified error counts, STATUS.md headline, known issues, review status and runs awaiting review. Verified facts and Claude's claims are in separate sections |
| `get_execution_events` | read-only | Structured events with stable ids (`ev_<seq>`), filtered by type, severity and time, paged with `after_seq`; `event_id` returns one event's full redacted output |
| `get_code_changes` | read-only | The task's own changes from the bridge snapshots: file list (groups, line counts), paged diffs, and a changed file before or after the task by line range or symbol |
| `get_test_evidence` | read-only | Every test/analyze/format/build run with exit status, verified outcome and basis, counts, duration, JSON report, baseline comparison and provenance. `event_id` returns failing tests with errors and stack traces |
| `get_error_report` | read-only | Every problem, classified with its evidence (see below) |
| `get_project_file` | read-only | A bounded view of one project file (line range, symbol or text search) or a directory listing |
| `get_review_evidence` | read-only | Evidence for the ten standard review questions; never a verdict |
| `get_pending_handoff` | read-only | The handoff check: `wait`, `review`, `start_next_cycle`, `propose_next`, `needs_user` or `none`, with instructions. Built for a ChatGPT scheduled task in the conversation |
| `get_automation_status` | read-only | Enabled, paused or stopped (by whom); the running execution, batch, and the next planned assignment with its complete prompt |
| `get_current_prompt` | read-only | The complete, untruncated prompt of an execution with its objective, acceptance criteria and batch cycle |
| `propose_next_assignment` | write (metadata only) | Publishes the next assignment before launch so you can read it and pause or stop first |
| `pause_automation` | write | Nothing new starts; a running task may finish |
| `stop_automation` | write (destructive) | Nothing new starts, the running task is cancelled (work and evidence kept), a batch ends |
| `resume_automation` | write (destructive) | Re-enables work after you ask (your words are quoted); starts nothing |
| `set_review_status` | write (metadata only) | Records ChatGPT's decision: `reviewed`, `needs_correction` (or back to `not_reviewed`), a note, and whether acceptance was met and architecture concerns exist |

Annotations: the read tools set `readOnlyHint: true`. `run_claude_task` and
`stop_claude_task` set `readOnlyHint: false` and `destructiveHint: true`, so
ChatGPT asks you to confirm them. `set_review_status` changes only the
bridge's own review record (`destructiveHint: false`).

## How a task runs

The bridge runs:
`claude -p --output-format stream-json --verbose --permission-mode auto
--permission-prompts none --settings '{"permissions":{"deny":[…]}}'
--append-system-prompt … [--resume <session>]`.
The prompt arrives on stdin, never in argv. The process is detached in its own
process group with output going to files, so a bridge restart neither kills
it nor loses it. The restarted bridge re-adopts it.

- **Safety.** Claude Code's *auto* mode allows normal project work: edits,
  builds, tests and local git. It blocks production deploys, irreversible
  deletion, credential and infrastructure changes. Anything that would need a
  human prompt is denied, not left hanging (`--permission-prompts none`). An
  explicit deny list adds `git push`, `git reset --hard`, `git clean`,
  `rm -rf`, `sudo`, `supabase db push/reset/functions deploy/secrets`,
  `firebase deploy` and `terraform apply/destroy`, plus
  `tool/publish` in your own project. Claude reports denied actions, so
  ChatGPT can tell you what needs your authorization. `bypassPermissions` is
  refused by the config loader.
- **Session continuity.** Each project remembers its last Claude session.
  `session: "continue"` (the default) resumes it; `"new"` starts fresh. If a
  session can no longer be resumed, the bridge starts fresh once and says so.
- **Evidence.** Before launch, the bridge snapshots the whole working tree
  (tracked and untracked, honouring .gitignore) into its *own* git object
  store. It snapshots again afterwards. The diff therefore covers only this
  task's changes, even in a repository with hundreds of pre-existing
  uncommitted changes. The project's `.git` is never written.
- **Billing: claude.ai subscription only.** The bridge fails closed. It
  never runs Claude Code on Anthropic API (pay-as-you-go) credentials:
  - The child process environment drops `ANTHROPIC_API_KEY`,
    `ANTHROPIC_AUTH_TOKEN`, every other `ANTHROPIC_*` variable,
    `CLAUDE_CODE_USE_BEDROCK/VERTEX/FOUNDRY`, `CLAUDE_CODE_SKIP_*_AUTH` and
    `AWS_BEARER_TOKEN_BEDROCK`. Your own shell and your stored credentials are
    not changed.
  - Before every launch, the bridge runs `claude auth status --json` in that
    same child environment. It launches only when the result says logged in,
    `authMethod` `claude.ai`, the first-party provider, no API key source,
    and a named subscription (for example `max`). If the result is API-based,
    logged out, ambiguous or the check fails, the task is refused and nothing
    is run or billed.
  - At run time, the bridge stops the task if Claude Code's own start event
    reports an API key source.
  - Nothing falls back to API billing when subscription limits are reached.
    The task simply fails with Claude Code's limit message.
  - `./bridge verify-auth` runs only this check, per project, without
    launching anything.
- **Limits.** One active task per project, `max_concurrent_tasks` overall, a
  per-project time limit (default 90 minutes), and an
  optional `max_budget_usd`. There are no automatic follow-up runs: one tool
  call is one `claude -p` run.

## Reviewing Claude Code's work from ChatGPT

ChatGPT remains the architect and reviewer. The bridge supplies evidence;
it never approves work and never runs a second model.

**What the bridge verifies itself, and what it only repeats.**
- *Verified by the bridge:*
  - the execution state, timing, exit code and process lifecycle;
  - how Claude Code authenticated (its pre-launch check and the API key
    source Claude Code reported at start);
  - exactly which files the task changed, from its own before/after
    working-tree snapshots;
  - whether STATUS.md changed;
  - every tool call, shell command and permission denial, from the
    persisted event stream;
  - test, analyze, format and build outcomes, from the tool's own output:
    summary lines, analyzer verdicts, `--reporter json` reports in approved
    locations, or the exit status of a plain invocation;
  - the results of `verify_commands` it runs itself.
- *Repeated, never verified:* Claude Code's final report, STATUS.md prose,
  and the assignment text. These appear only under "claims".
- *Not available:* a command's output while it runs (Claude Code reports
  output when the command finishes).

A test passes only on that kind of evidence. A pipeline that exited 0, or
`grep`/`tail` over a log, is reported as `unknown`. One shell pattern is
accepted: `TOOL > file; echo "exit $?"`. The echoed status is that tool's
own exit status, but only when the command right before the `echo` is a
plain invocation of the tool. For `A && TOOL`, only an echoed 0 counts.

**Error classes** (`get_error_report`):
- `active_unresolved`: a verified failure, or an execution-level problem
  (auth, timeout, interruption, failed run) with no later verified fix.
- `corrected_and_verified`: a later run the bridge observed supersedes it.
  - Tests: a verified pass covering the same test files.
  - Other failures: the identical command later exited 0.
- `expected_safety_restriction`: a permission denial.
- `known_baseline`: every failing test name is in the configured baseline
  file, compared from a complete list of names.
- `unverified`: failed, but nothing shows whether it mattered or was fixed
  (for example `grep` exiting 1).

Nothing is "resolved" because Claude Code says so.

**Typical review in ChatGPT.** You come back to the conversation and say
"Review My App". ChatGPT then:
1. calls `get_execution_summary`;
2. calls `get_review_evidence`;
3. drills into `get_error_report`, `get_test_evidence`, `get_code_changes`,
   `get_project_file` or `get_execution_events` as needed;
4. records its decision with `set_review_status`.

Every read is noted on the execution, without content, so the dashboard
shows when it was last reviewed.

**Completion monitoring.**
- When an execution reaches a final state, the bridge writes
  `executions/<id>/completion.json` exactly once. The record holds the final
  state, finish time, verification status, error counts, evidence
  references, ChatGPT's review status and the notification state.
- Detection is event-driven (the execution manager's lifecycle events). On
  startup, executions that finished while the bridge was down are
  reconciled.
- A notification is sent at most once. It is marked "sending" before the
  attempt, so a crash can never cause a duplicate.
- Runs that finished before this feature existed are marked `not_tracked`
  rather than "awaiting review".

## Automated handoff (ChatGPT ↔ Claude Code)

**What is automatic and what is not.**

| Step | How |
|---|---|
| Claude Code finishes | Detected by the bridge from lifecycle events, once (also after restarts and Mac sleep) |
| You are told | macOS notification plus dashboard banner, once per execution |
| ChatGPT comes back to review | **Automatic only with a ChatGPT scheduled task in your conversation** (below); otherwise you click the notification and press Enter |
| ChatGPT reviews | ChatGPT calls the read-only review tools and records its decision with `set_review_status` |
| Next cycle starts | ChatGPT calls `run_claude_task`. ChatGPT asks you to confirm this write action unless you chose "remember" for the tool in that conversation; an approved batch sets the limits |
| Deploy, publish, credential or destructive git steps | Never automatic: denied by policy and flagged as needing you |

**Why a scheduled task.** An MCP server cannot post into a ChatGPT
conversation; the server only answers calls. OpenAI documents two ways for a
conversation to act on its own:
- A **scheduled task created inside an existing chat** returns to that chat
  on a schedule, with minute-based intervals for follow-up loops, and can use
  the connected tools available to that chat
  (learn.chatgpt.com/docs/automations, read 2026-10-22). Whether a run can
  call a *developer-mode* connector is not stated; the bridge proves it when
  it happens (see "Verify" below). The help center lists per-plan task
  limits; Pro allows 15 active tasks.
- **MCP Events** let a server push events into a subscribed chat. They
  require MCP 2.0, a plugin, and ChatGPT *Work* chats, so they do not apply
  to this bridge's regular ChatGPT web conversation. Gmail, Slack and GitHub
  pull-request triggers exist, but none can target this bridge.

There is no official API to resume a consumer ChatGPT conversation, and the
bridge uses no browser automation. The scheduled task is therefore the
supported automatic path. Each run is an ordinary ChatGPT turn on your plan;
there are no API charges.

**Recommended setup (one time).**
1. Set `"notifications": {"macos": true, "chatgpt_url": "https://chatgpt.com/c/<your conversation id>"}`
   in `config/bridge.json`, then `./bridge restart`. Clicking a notification
   then opens that conversation and puts a ready review prompt on the
   clipboard (needs `terminal-notifier`; without it, the notification is
   plain).
2. In that ChatGPT conversation, ask ChatGPT to schedule a task in this chat
   every 15–30 minutes with these instructions:
   > Call get_pending_handoff for my-app with source "scheduled_task".
   > If the action is "wait" or "none", reply in one line. If it is
   > "paused" or "stopped", start nothing and say so in one line. If it is
   > "review", review the execution from the bridge's verified evidence,
   > judge it against the acceptance criteria and the architecture rules,
   > record the decision with set_review_status, and post a progress
   > update: the execution just completed, its verified results, the
   > remaining errors, the complete next assignment (untruncated, with
   > objective and acceptance criteria), and whether the next cycle was
   > launched, blocked, paused or stopped. If it is "start_next_cycle" and
   > the review found no blocker, show the complete next assignment here,
   > record it with propose_next_assignment, then start it with
   > run_claude_task (follows_execution_id as given, objective,
   > acceptance_criteria, shown_to_user=true). If it is "needs_user", tell
   > me what is needed. Never deploy or publish.
3. Verify: after the first scheduled run, `./bridge handoff` (or the
   dashboard's Results tab, "Scheduled ChatGPT check") shows when a
   scheduled task last called the bridge. If it never appears, scheduled
   runs cannot reach the connector; use the notification click instead.

A write action inside a scheduled run may pause until you approve it in
ChatGPT. Reviews are read-only plus `set_review_status`.

**`get_pending_handoff`** answers "what should ChatGPT do now?" from
completion records, review status and the batch. It is cheap and read-only.
It returns one action:
- `wait`: Claude Code is still working.
- `review`: a finished execution has no recorded review.
- `start_next_cycle`: an approved batch allows the next cycle; the answer
  includes the `follows_execution_id` to use.
- `propose_next`: reviewed, no batch; ask the user before starting.
- `needs_user`: a batch stop condition was hit.
- `none`: nothing is waiting and nothing is running.

**No duplicates.**
- Completion records are written exactly once. Notifications are sent at
  most once: marked "sending" first, never resent after a crash.
- `run_claude_task` accepts `follows_execution_id`, and the bridge starts at
  most one execution per predecessor. A retried or repeated "start the next
  cycle" (two scheduled runs, or a run plus you) is refused with the id of
  the execution that already started.
- One task per project and the 30-minute exact-repeat check still apply.

**Restarts, sleep and the tunnel.**
- Pending reviews live in `completion.json` and survive restarts.
- Executions that finish while the bridge is down are recorded on start.
- While a task runs, the bridge holds `caffeinate -i` for its process, so
  the Mac does not idle-sleep (turn off with
  `"keep_awake_while_running": false`). A closed lid on battery still
  sleeps; detection resumes on wake.
- If the tunnel is down when a task finishes, the notification says ChatGPT
  cannot reach the bridge yet; the review waits until it is back.

**Completion monitoring details.**
- Detection is event-driven, with a reconciliation pass on startup.
- Runs that finished before this feature existed are `not_tracked` rather
  than "awaiting review".
- `get_task_result` on a finished execution also counts as a review request.
- `set_review_status` requires finalized evidence.

**Multi-cycle batches (opt-in, local approval only).**
- `./bridge batch start --project my-app --cycles 3 [--cycle-minutes 90]`
  approves N cycles: your finite scope. A batch is created only on this
  Mac, never through MCP.
- `./bridge batch status` shows its state and why the next cycle is blocked.
- `./bridge batch end --project <id>` ends it; a stopped or completed batch
  keeps refusing until then.

Inside a batch, each next cycle must follow the latest cycle (the bridge
fills in `follows_execution_id`). It starts only when:
- ChatGPT recorded a review of the previous cycle;
- ChatGPT recorded no architecture concerns;
- no deployment, publication, credential or irreversible-git step was
  denied;
- fewer than the requested cycles have run (then the batch is complete).

Unresolved errors, new regressions or unmet acceptance never stop a batch:
`get_pending_handoff` answers `start_correction_cycle` and the next cycle
corrects them. There is no total time limit; `--total-minutes` and
`--continue-on-unresolved` were removed by the owner (2026-10-27).

Reading the handoff never changes the batch; a launch attempt records the
stop. Successful process exit never counts as approval. Without a batch,
`run_claude_task` behaves exactly as before.

**Errors: new or carried over.** Each unresolved error in
`get_error_report` has an `origin`. It is `carried_over` when the project's
previous execution had the same unresolved problem (same test scope,
command or category), otherwise `new`. Permission denials carry a
`denial_kind` (`production_or_publication`, `credentials`,
`irreversible_git`, `deletion`, `privileged`, `other`) and `needs_user`.

**Troubleshooting the handoff.**
- **No notification.**
  - Check `notifications.macos` and run `./bridge notify-test`.
  - Check macOS notification settings for terminal-notifier and Script
    Editor.
  - `completion.json` shows `notification.state` and any error.
- **The notification opens the dashboard, not ChatGPT.** Set
  `notifications.chatgpt_url` and restart.
- **Scheduled task never checks in.** `./bridge handoff` shows the last
  scheduled check. Without one, either the task cannot use the connector or
  the tunnel URL changed (`./bridge status`).
- **"already started as exec_…".** The duplicate guard worked; review that
  execution instead.
- **"Refused by the approved batch".** `./bridge batch status` says why. Fix
  it, or end the batch.
- **ChatGPT shows only the original five tools.** The bridge serves every
  tool (`tools/list` returns them all; the server version changes with the
  tool set), but ChatGPT keeps the tool list it fetched when the plugin was
  created or last refreshed.
  - Refresh the plugin in ChatGPT's settings (Apps/Connectors → the plugin
    → Refresh), then start a new conversation.
  - `./bridge logs` shows `MCP tools/list → N tools` whenever ChatGPT really
    fetches the list. If that line never appears after a refresh, ChatGPT
    did not re-fetch it.
  - Recreating the plugin is the fallback; it gets a new OAuth client and
    the same URL.

## ChatGPT browser handoff (optional, off by default)

When an execution finishes and its evidence is finalized, the **handoff
agent** posts one short message to your regular ChatGPT conversation in
your own Chrome, using macOS Accessibility. The message gives the
execution and event ids, says to fetch the evidence with
`get_completion_event`, to review and record the decision with
`set_review_status`, and to continue only within the batch and safety
limits.

The agent then reads, from the bridge's records only, whether ChatGPT
acknowledged, reviewed, continued (and with which execution) or was
blocked. It never reads ChatGPT's replies, never clicks ChatGPT's
confirmations and never starts Claude Code: continuation happens only
through ChatGPT's own `run_claude_task` call, under every existing control.

- **Configure:**
  `"chatgpt_handoff": {"conversation_url": "https://chatgpt.com/c/<id>"}`.
  Optional: `"cloud_check_minutes": 60`, your scheduled task's interval
  (see "Cloud fallback"). `response_timeout_minutes` is no longer used.
- **Enable once:** `./bridge chatgpt-handoff enable`. It persists across
  bridge, agent and Mac restarts, and every later completion gets one
  handoff until you disable it.
- **Disable:** `./bridge chatgpt-handoff disable`. Disable, Pause and Stop
  take effect immediately, even during a delivery: the helper re-checks
  them right before typing and right before pressing Send.
- **Separate authorization:** handoff authorization only permits the review
  request. Claude Code launches still go through `run_claude_task` and
  every existing gate.
- **Run:** `./bridge chatgpt-handoff agent` in a terminal app that has
  Accessibility permission (iTerm2). The agent is event-driven and reacts to
  the bridge's completion events.
- **Inspect:** `./bridge chatgpt-handoff status`, or the dashboard's top
  line and review panel.
- **Test:** `./bridge chatgpt-handoff test-event` sends a TEST handoff
  ("review only; do not start any task") about the latest finished
  execution.
- **Recover:**
  - `./bridge chatgpt-handoff retry <event_id>` tries a handoff that was
    never submitted right away.
  - An `uncertain` handoff (the agent stopped while sending) is never
    resent automatically. Check the conversation, then run
    `./bridge chatgpt-handoff reconcile <event_id> sent|not-sent`.
- **No limits** (see [AGENTS.md](../AGENTS.md#no-arbitrary-timeouts-or-limits)):
  - A handoff that did not go through, for example because of a busy
    composer, a page that is not ready or no network, is retried with
    backoff (1, 3, 10, 30, then every 60 min) for as long as needed. A
    missing permission is retried too and flagged for you.
  - A delivered handoff is tracked until it is reviewed or continued.
    Time never closes it.
  - A pause or stop holds a handoff. When you resume, it goes out once.

Safety:
- one handoff per execution, and only for completions after `enable`;
- after downtime, completions ChatGPT already handled are not sent;
- delivery retries only while nothing was submitted, and an interrupted
  delivery is never resent;
- a non-empty composer, a dialog, being signed out, or a missing tab,
  browser or permission fails safely.

OpenAI's Terms of Use forbid programmatic extraction of output, which is why
replies are never read. Running the agent unattended is your decision.

**While you are away (screen saver, display sleep, locked screen).**
macOS puts the session behind its lock screen as soon as the screen saver
starts or the displays sleep, even when no password is required yet. While
it is there, no app's content is visible to Accessibility, so a handoff
cannot be typed into Chrome.

The agent checks this before touching Chrome. A handoff then **waits**
(state `waiting`, reason shown in `./bridge status`):
- it is rechecked every minute and does not count as a failed attempt;
- it is delivered once, as soon as you are back and the session is
  unlocked;
- it never expires, however long you are away (Chrome closed is
  handled the same way).

Optional, off by default: `"chatgpt_handoff": {"wake_displays_for_handoff":
true}`.
- When **only** the displays are asleep, the agent wakes them with a
  standard user-activity assertion, delivers, and puts them back to
  sleep.
- This shows your unlocked desktop for a few seconds while you are away.
- It never works around a password, a screen saver or a screen you
  locked; those always wait for you.
- `./bridge chatgpt-handoff rehearse [--wake]` runs the whole delivery
  path except typing and Send, and reports the session state.

### The Bridge's own ChatGPT window

Handoffs never use your tabs. The agent delivers into its own Chrome window,
named **AI Bridge**, in your normal profile, so your sign-in is
used and no login is stored.
- **Reuse:** it is made the first time it is needed (or after you close
  it), then reused. Chrome's session restore keeps its name across Chrome
  restarts.
- **Your tabs:** you can keep working in any ChatGPT conversation. Your
  tabs are never navigated, selected or typed into, even one showing the
  configured conversation.
- **During a handoff:** the Bridge window comes forward for a few seconds.
  macOS Accessibility only sees visible pages, and the typing fallback
  needs Chrome in front. Then your front app, your front Chrome window and
  its tab are put back. The result is recorded ("Focus restored" on the
  dashboard).
- **Conversation URL:** `./bridge chatgpt-handoff url <url>` changes the
  conversation. Only the Bridge window is pointed at the new one.
- **If you navigate the Bridge window elsewhere,** it becomes yours: it is
  unnamed, left alone, and a new Bridge window is made.
- **Before Send,** every readiness check runs against that window:
  - it is the Bridge window, showing exactly the configured URL;
  - ChatGPT is signed in, with an empty composer;
  - no reply is running and no dialog is open;
  - the completion is not yet reviewed or continued;
  - the handoff still holds its claim.
  If any check fails, the handoff waits and retries; nothing is lost.
- **Only the current state is reported:** before anything is delivered,
  and on every scan, queued reports are reconciled with the project. A
  report whose execution was already continued, superseded by a newer
  execution, or already posted by the cloud run in its Work chat becomes
  `superseded` (kept, never sent), unless an owner decision on it is still
  open. After downtime you get at most the current report or the current
  approval request, never a backlog. The dashboard counts suppressed
  history ("Historical notifications suppressed").
- **Text already in the composer:**
  - The agent records the SHA-256 digest of every message before it enters
    it (`chatgpt_handoff/own_texts.json`), with what a failed attempt left
    and the messages regenerated from earlier handoff records.
  - The helper compares only the composer's whole text by digest and never
    outputs it. An exact match is the Bridge's own text. If it is this
    message, it is sent as it is, unless its marker is already in the
    conversation; then the handoff becomes `uncertain`, for you to
    reconcile. If it is an older Bridge message, it is removed and replaced.
  - Anything else is your draft. It is never sent, changed or cleared. Only
    the local copy waits for it: the cloud review, any approval request and
    the Work-chat report do not. The dashboard shows "Local copy to your
    project conversation: Blocked" with the reason.

### Cloud fallback: a ChatGPT scheduled task (optional, unverified)

While the Mac cannot take a Chrome handoff (locked, screen saver,
displays asleep, Chrome closed), the completion stays **awaiting review**
and is visible through `get_pending_handoff`. A regular ChatGPT scheduled
task in the orchestrating conversation can check about hourly and review
it from the cloud.

OpenAI's documentation does not confirm that scheduled tasks can use a
custom MCP plugin or its write tools, so this path counts as working only
once the bridge has actually received its calls.

- `./bridge chatgpt-handoff task-instruction --project my-app`
  prints the paste-ready task text. The bridge never creates the task.
  - `--diagnostic` prints a strictly read-only first test: one
    `get_automation_status` call, no claim and no write.
- **Self-test project:** `bridge-selftest` is an isolated scratch repo in
  `build/selftest/project` that uses the test fixture `fake_claude.sh`, so
  no real Claude Code work is involved.
  - It exercises the whole completion handoff live:
    `printf '… MODE=edit please.' | ./bridge submit --project bridge-selftest`.
  - It is excluded from GitHub events (`github_events.exclude_projects`).
- `./bridge chatgpt-handoff calls [--since <ISO time>]` lists the
  authenticated MCP calls the bridge actually received, with caller
  evidence:
  - the route (VPS relay or local);
  - the user agent;
  - a 12-character hash of OpenAI's `x-openai-session` header (never the
    value);
  - the header names.
  The audit lives in `logs/mcp_calls.jsonl`.
- `./bridge chatgpt-handoff cloud on` records that you created it. The
  status reads `configured_unverified` until a check arrives, then
  `available`.
- `./bridge chatgpt-handoff cloud` shows the observed status:
  - `not_configured`, `configured_unverified`, `available` or `blocked`;
  - checks received;
  - the last review the scheduled task recorded.

**One review at a time, with no expiry.** A `review` answer from
`get_pending_handoff` claims that execution's review for the caller's path
and returns a `review_token`. The token is the claim's **generation**.
- **Claims never expire.** A claim ends when one of these happens:
  - a decision is recorded;
  - its holder gives it up (a local delivery that was not submitted);
  - the other path takes it over.
- **Takeover only after no progress.** The other path may take a claim
  over only after it saw the holder make no review progress between two
  of its own checks. Progress means evidence fetched or a renewal.
  - The scheduled task checks once per run.
  - The agent spaces its two checks one `cloud_check_minutes` apart.
  - A takeover never assumes the holder stopped. It is safe because it
    moves the generation on.
- **Fenced decisions.**
  - `set_review_status` with an outdated `review_token` is rejected and
    nothing is recorded.
  - A decision without a token is accepted as a manual decision. It also
    moves the generation on.
  - So an interrupted or taken-over reviewer can never overwrite a later
    decision.
- **A later run of the same path continues** with the same token, and
  the first decision recorded wins.
- **While the cloud holds a claim**, the agent does not send the Chrome
  message. When the review is recorded, the handoff is held as handled.
- **While a local delivery or the conversation holds a claim**, the
  scheduled task is told to wait.
- **Only a decision recorded with `set_review_status` counts as a
  review.** A claim or an acknowledgement never does.
- **Storage.** Claims live in `chatgpt_handoff/claims/<execution>.json`,
  with their complete history. They are changed under OS file locks,
  which the kernel releases if a process dies.

## MCP Events: `execution.completed` (ChatGPT Work)

The bridge speaks MCP 2.0 (protocol `2026-07-28`) on the same
authenticated `/mcp` endpoint, alongside the legacy `initialize`
protocol, which is unchanged. Modern requests get `server/discover`
(advertising `events`), `resultType` on every result, and header
validation (`Mcp-Method`, `Mcp-Name`; error `-32020`). See
<https://developers.openai.com/plugins/build/mcp-events>.

- **Event.** `execution.completed`, filtered by `project_id`. Its data is
  identifiers only: event id (`evt-<execution>`), project, execution,
  completion time, final state, and an evidence reference
  (`get_completion_event`). It never carries logs, source, prompts or
  credentials.
- **Subscribe.** `events/subscribe` from a ChatGPT Work chat.
  - **Owner.** The OAuth principal (a hash of the client id) owns the
    subscription.
  - **Secret.** The signing secret must be `whsec_` plus base64 of 24–64
    bytes.
  - **Callback.** HTTPS only, no credentials. The host must resolve to
    public addresses only; the bridge connects to the checked address,
    verifies TLS for the hostname, and never follows redirects.
  - **Activation.** Before anything is stored, the bridge sends a signed,
    single-use challenge and requires it echoed (constant-time compare);
    otherwise `-32015` with `data.reason`.
  - **Identity.** The id is deterministic, so a repeat or a refresh is
    idempotent.
  - **Lifetime.** `ttlMs` as requested (minimum 1 h), 7 days by default,
    `null` for none.
  - **Storage.** Kept in `state/mcp_events/subscriptions.json` (mode 600).
    Secrets never appear in logs or on the dashboard.
- **Deliver.** When a completion record is written (evidence final), one
  POST per subscription.
  - **Signing.** Standard Webhooks `webhook-id` (= event id),
    `webhook-timestamp` and `webhook-signature`, plus
    `X-MCP-Subscription-Id`.
  - **Retries.** Durable, in `state/mcp_events/deliveries/`, resumed after
    a restart. The same event id is kept with a fresh signature, waiting
    30 s, 1, 2, 5, 15, 30, 60 and 120 min, at most 8 attempts.
  - **Not retried.** A `410` (the subscription is then ended) or a `413`.
  - **Meaning of 2xx.** A 2xx proves receipt only.
- **Review.** The event-triggered ChatGPT run calls `get_pending_handoff`
  with `source: "mcp_event"`. It receives the fenced review claim and a
  `review_token` whenever the Mac's Chrome handoff cannot deliver (Mac
  locked or asleep, Chrome closed, a draft, a failing send); it is told
  to wait while the Mac is delivering. A repeated event never makes a
  second claim, review or successor (`follows_execution_id`).
- **Dashboard.** The "Completion delivery" card shows the subscription
  state, the webhook delivery, the claim, the review and the next cycle,
  separately.

**Owner setup (in ChatGPT; the bridge cannot do it):**
1. ChatGPT → Settings → Plugins → AI Bridge → **Rescan** (or
   reconnect). `execution.completed` should appear next to the tools.
2. Start a **Work** chat (web, or desktop with Cloud), enable the plugin
   and say, for example:
   > Subscribe to AI Bridge execution.completed for project
   > bridge-selftest. When an event arrives: call get_pending_handoff with
   > that project and source "mcp_event" and follow its action. Review only
   > with the review_token it returns, judging bridge-verified evidence
   > (get_completion_event, get_review_evidence, get_test_evidence,
   > get_error_report, get_code_changes), never Claude Code's own claims;
   > record the decision with set_review_status; launch a successor only
   > when it says start_next_cycle or start_correction_cycle (show the full
   > prompt first); then post the outcome here.
3. Check the dashboard: the subscription shows **Active** once the
   callback was verified.

**One subscription per project.** A subscription is bound to one
`project_id`; there is no shared or wildcard subscription. Registering a
project in `config/bridge.json` therefore does not subscribe it: repeat the
steps above with its id (for example `my-app`) after the connector was
rescanned (the project list in `events/list` and in every tool schema is
read when the server starts, and ChatGPT re-reads it only on Rescan).
Subscriptions expire (7 days by default) and ChatGPT refreshes them; the
dashboard shows the expiry. MCP Events does not replay a backlog. One
reconciliation exists: when a subscription becomes active (created, or
renewed after it ended) and at every Bridge start, the project's **latest**
finished execution is offered to it, under its original event id, if it is
still unreviewed, has no successor, is not owner-cancelled and ChatGPT has not
posted its report. A subscription already included is never sent it twice.
Nothing is reviewed, accepted or started by it. Otherwise a run that finished
before its project was subscribed stays reviewable through
`get_pending_handoff` and the Mac handoff. (`channel: none` on a completion
event only means that no GitHub channel is configured; it says nothing about
MCP Events. The MCP delivery record lists the subscriptions the event
targeted; an empty list means none existed.) The delivery
retry sequence above is bounded because the MCP Events specification
requires bounded attempts (an external limit); a delivery that exhausted it
shows as failed with its last error, and the review remains available.

**Recover an exhausted transport failure.** The local owner can request one
new bounded round without restarting a task or creating a subscription:

```bash
./bridge events retry --project my-app --event evt-exec_YYYYMMDD_HHMMSS_abcdef --subscription sub_...
```

Use the original identifiers from Advanced Diagnostics / the private event
record. This requires the same Mac user and direct loopback Monitor action
checks; the remote Monitor cannot request it. Only exhausted network, 408,
425, 429 or 5xx failures on an active, unexpired subscription qualify.
A 410/413 or recorded receipt cannot be retried this way. The event must still
be current and actionable: no newer task, successor, owner cancellation or
completed owner report; completion reviews already recorded are refused.
Renew an expired subscription through the original Work chat first, preserving
its identity. Attempts remain in durable state, including lifetime count and
owner retry round. Pending retries survive restart. The CLI bounds each connection/response attempt
to 10 seconds; an unconfirmed response requires inspecting the durable delivery
state before another request. A repeated click while
pending cannot add another round, and a 2xx still proves only receipt. Standard
webhook delivery can repeat after an interrupted request; stable event IDs,
fenced review claims and one-successor checks provide idempotence. This is
separate from uncertain browser handoffs, which must be reconciled explicitly.

**What "Event integration" (Advanced Diagnostics) can and cannot prove.**
It lists, per project and only from observed records: whether a verified
subscription exists, the last event published, the last webhook receipt
(HTTP 2xx from ChatGPT's endpoint, receipt only), the last time ChatGPT read
an event (`get_completion_event`), the last recorded review, whether
continuation is ready or blocked and why, and the last delivery error. It
cannot see whether ChatGPT's own run later reviewed or notified you; that is
shown only when the review is recorded.

## GitHub completion events (optional, for ChatGPT Work)

ChatGPT event-triggered tasks (ChatGPT Work, web and mobile) can start on
GitHub pull-request activity. The bridge can turn every finished execution
into such activity in a **dedicated, private automation repository**, so a
task in ChatGPT Work can review the result and, within your batch and
controls, start the next cycle. Completion detection is unchanged and
event-driven; nothing polls.

**How it works.**
1. When an execution reaches its final state and its evidence is
   finalized, the bridge creates one completion event with a stable id,
   `evt-<execution id>`, and delivers it at once.
2. The event's GitHub content holds identifiers, outcome and counts only:
   project, execution, outcome, exit code, finish time, changed-file and
   test counts, unresolved errors, permission denials, whether STATUS.md
   changed, whether you are needed, and the automation state. It never
   carries file names, paths, logs, prompts, source or credentials.
3. ChatGPT reads the details through MCP: `get_completion_event` with the
   event id. That returns the handoff contract:
   - completion state and exit code;
   - verified changed files;
   - tests actually executed and their results;
   - errors and classified permission denials;
   - STATUS.md update;
   - required human intervention;
   - the next allowed action.

   The fetch marks the event acknowledged. A second fetch returns
   `duplicate: true`, and `follows_execution_id` still prevents a second
   launch.
4. Delivery states are kept per event in `state/completion_events/` and
   never change the execution:
   - **pending**;
   - **published**;
   - **acknowledged** (a ChatGPT task fetched it). This is not a review
     and not a notification to you; the dashboard's "Completion delivery"
     card shows those separately;
   - **failed** (permanent error, or 8 attempts).

   Transient failures are retried with backoff (30 s up to 4 h). Before
   creating anything, each step checks for what an earlier attempt already
   created, and a per-event lock prevents two concurrent deliveries. A
   restart or retry therefore never duplicates a pull request.

**Modes.** The modes exist because which GitHub activity triggers a ChatGPT
Work task must be verified experimentally:
- `pr_opened` (default): one branch and pull request per event, containing
  `events/<id>.json`;
- `pr_comment`: a comment on a standing pull request (`pr_number`);
- `pr_commit`: a commit to a standing pull request's branch.

**Setup (one time).**
1. Create a new private repository used only for this, for example
   `<you>/ai-bridge-events`, with one initial commit on `main`. The
   bridge refuses a repository that is any project's own git remote and,
   unless `allow_public_repo` is set, a public one. It uses your `gh` login
   and stores no token.
2. Add to `config/bridge.json`:
   `"github_events": {"enabled": true, "repo": "<you>/ai-bridge-events", "mode": "pr_opened"}`.
   Then run:
   ```bash
   ./bridge restart
   ```
   ```bash
   ./bridge github check
   ```
3. In ChatGPT Work, create an event-triggered task on GitHub pull-request
   activity in that repository, with instructions like:
   > A AI Bridge completion event arrived. Take the event id from
   > the pull request (`evt-…`) and call get_completion_event with it. If
   > event.duplicate is true or next.next_execution_id is set, stop. If
   > next.action is wait, stop. If it is review, call get_pending_handoff
   > with the project and source "github_event": when it returns action
   > review with a review_token, review the verified evidence now and
   > record the decision with set_review_status, passing that
   > review_token and putting your summary in the note; when it says
   > wait, stop. Respect paused/stopped; show the complete next prompt
   > before any run_claude_task. Never deploy or publish.

   Reading the event never takes the review. The task takes it only
   through that `get_pending_handoff` call, and only while the Mac's
   Chrome handoff cannot deliver (Mac locked or asleep, Chrome closed, a
   composer draft, a failing send). A claim it holds without progress is
   taken back by the Mac as soon as the Mac can deliver; its review token
   is then stale and refused, so there is never a second review.
4. Verify which activity triggers the task:
   ```bash
   ./bridge github test-event
   ```
   This publishes a test event (marked test) for the latest execution.
   ```bash
   ./bridge github status
   ```
   It shows whether ChatGPT fetched it ("fetched by ChatGPT …"). If not,
   switch `mode` and try again.

The bridge cannot see whether ChatGPT Work is configured; an
acknowledgement is the only proof that the trigger works. ChatGPT Work must
also have this bridge's connector; its tasks are subject to your plan's
limits and to the same pause/stop controls.

**Commands.**
- `./bridge github check`: repository, privacy and push access.
- `./bridge github status`: recent events, state, pull request URL and
  acknowledgement.
- `./bridge github retry <event_id>`: re-deliver a failed event.
- `./bridge github test-event [--project id]`.

## You stay in control: prompts, pause, stop, resume

**Every assignment is visible.**
- The bridge records each complete prompt with the execution, together with
  the objective, the acceptance criteria and the batch cycle ChatGPT stated.
- The dashboard's Assignment tab shows the complete prompt (expandable, with
  Copy prompt) and the next planned assignment.
- In ChatGPT: "Show me the current Claude prompt" (`get_current_prompt`),
  "Show me the next planned assignment" (`get_automation_status`).
- ChatGPT is instructed, by the server instructions and the
  `run_claude_task` description, to show the complete prompt, objective,
  acceptance criteria, cycle number and whether it starts automatically,
  before every launch.
- Inside a batch, a launch is refused unless it carries `objective`,
  `acceptance_criteria` and `shown_to_user=true`.

**Limitation:** the bridge cannot read or post ChatGPT messages, so it
cannot prove that ChatGPT displayed a prompt. The dashboard record is what
the bridge guarantees. ChatGPT's own confirmation for `run_claude_task`
shows the call's arguments, including the assignment, when it asks.

**Controls.** Each one is available on the dashboard (top bar, with a
confirmation dialog), in ChatGPT ("Pause / Stop / Resume My App
automation"), and in the CLI (`./bridge automation pause|stop|resume|status
--project my-app`).

| | Pause | Stop | Resume |
|---|---|---|---|
| New Claude Code tasks | none start (any source, scheduled or not) | none start | allowed again |
| Running task | finishes normally | cancelled with the bridge's safe cancellation (process tree terminated) | — |
| Work, logs, evidence, pending reviews | kept | kept, including partial changes | kept |
| Approved batch | stays, cannot advance | ends (stopped) | stays ended; approve a new one with `./bridge batch start` |
| Until | you resume | you resume (or start a new batch and resume) | — |

**How the guarantees hold.**
- The state is persisted in `state/automation/<project>.json` (atomic
  writes) and survives restarts. An unreadable file counts as stopped.
- The execution manager checks it synchronously:
  - when a task is accepted;
  - again right after the last preparation step, before the process is
    spawned. A Stop during preparation means Claude Code never starts.
  - If a Stop lands while the process is being spawned, the task is
    cancelled at once.
- Stop takes priority over scheduled checks: `get_pending_handoff` answers
  `stopped` or `paused` and nothing can launch. Repeated Stops are safe.
- Resume:
  - starts nothing; it reports pending executions, reviews and unresolved
    errors;
  - over MCP it needs your quoted words, and ChatGPT asks you to confirm;
  - `"automation": {"resume_requires_local": true}` restricts it to the Mac.
- An assignment cancelled by Stop is never restarted automatically. The
  same prompt is refused, even after a resume, unless it is deliberately
  resubmitted with `allow_repeat=true`.

**Recovery after a cancellation.** An execution you cancelled
(`stop_claude_task` or Stop) stays `cancelled`, and its review stays as
recorded. Under persistent autonomy nothing follows it until you
explicitly authorize recovery; resuming automation does not do that.
- Over MCP: `authorize_cancelled_execution_recovery` with the execution id
  and your own words. On the Mac: `./bridge automation recover --project
  <id> --execution <cancelled id> --request "<your words>"`.
- It authorizes one successor of that execution only, and starts nothing.
  The independent review, user decisions, protected operations, pause and
  stop still apply, and so does the cancelled assignment's scope.
- It is stored in `state/recovery/<project>.json` (locked, atomic) and
  survives restarts. Repeating it changes nothing, and it cannot be
  recorded for an execution that was not cancelled, is not the latest
  finished one, or was already continued.
- Every tool reads one shared continuation decision (`continuation`):
  `get_pending_handoff`, `get_automation_status`, `get_execution_summary`,
  `resume_automation`, `propose_next_assignment` (`launch_eligible`),
  `run_claude_task` and the dashboard's "Next cycle" stage. It reports the
  execution outcome, review outcome, automation control, authorization
  and continuation state separately, with the exact reason when blocked.
- A repeated `run_claude_task` with the same assignment and
  `follows_execution_id` returns the existing successor
  (`already_started`); a different assignment is refused.

**Runaway limits.**
- Batches set the cycle count (1–10), minutes per cycle and total minutes.
- One active task per project.
- A batch is never created automatically and never restarts after it ends
  or expires.
- Nothing continues after Pause or Stop.
- No background work exists outside visible executions.

## Claude supervisor and channels

Each project has one supervisor: the ChatGPT chat (today's handoff, MCP events and webhook delivery) or a Claude Code session that receives completion events within seconds through a Claude Code **channel**. The owner can reach that session from the Claude app on a phone (Remote Control).

```bash
./bridge supervisor status                      # supervisor, channel listener, session, last event per project
./bridge supervisor <project> claude            # Claude supervises; ChatGPT delivery off
./bridge supervisor <project> chatgpt           # restores the ChatGPT handoff exactly
./bridge supervise <project>                    # start (or attach to) the supervisor session in tmux
./bridge supervise <project> --stop
./bridge supervisor test-event <project> [--wait]   # a harmless event; the supervisor acknowledges it
```

- **The setting.** `"supervisor": "chatgpt" | "claude"` in a project entry. Without it, `supervisor status` shows a derived value (in `chatgpt_handoff.projects` is chatgpt, otherwise claude), but **only an explicit `"supervisor": "claude"` turns Claude delivery on and ChatGPT delivery off**, so an upgrade never takes a project away from its current supervisor. A claude project may not be in `chatgpt_handoff.projects` (the config loader refuses it). The listener port is `supervisor_channel_port`, default 8790 plus the project's position in `projects`.
- **Switching** writes the config atomically, validated by the Bridge's own loader, after a backup `config/bridge.json.bak-supervisor-<timestamp>`; an invalid result is refused and nothing changes. It removes the project from `chatgpt_handoff.projects` (the handoff agent watches the config, so that is live) and remembers its place for the way back. A Bridge running this build re-reads the setting at every completion: with `claude`, no ChatGPT MCP-event or GitHub delivery is queued for that project, and the completion event goes to the channel. Switching to `claude` also adds `http://localhost:` to `auth.allowed_redirect_prefixes` when the config lists prefixes (Claude Code's MCP OAuth redirects to `http://localhost:<port>/callback`; credentials in a redirect and plain-http redirects to non-loopback hosts are refused); only that needs `./bridge restart`, and the command says so.
- **Channel server** (`bin/claude_channel.dart`, built to `build/claude_channel`): an MCP server on stdio that Claude Code spawns. It declares `experimental: {"claude/channel": {}}`, gives the session its instructions, pushes each event as `notifications/claude/channel` (they arrive as `<channel source="bridge-events" …>`) and offers one tool, `ack_event(event_id)`. It listens on `127.0.0.1` only (`POST /event`, `GET /health`); every request needs the header `X-Bridge-Channel-Secret` matching `~/.ai-bridge/supervisor/<project>/channel.secret` (mode 0600), otherwise 403. Receipts go to `receipts.jsonl` in the same folder. When it connects it pushes one catch-up event listing finished executions that are still `not_reviewed`.
- **Delivery.** On each completion of a claude project the Bridge posts `{event_id, execution_id, project, state, finished_at, review_status, summary_line}` to the channel with a local transport that accepts only `http://127.0.0.1:<port>/event`. A down channel is retried with backoff (the last interval repeats; nothing is abandoned), the state is kept in `supervisor_deliveries/` and on the completion event (`supervisor_channel`), and a missing session never blocks or fails a run.
- **The session.** `./bridge supervise <project>` writes `~/.ai-bridge/supervisor/<project>/` (`CLAUDE.md` standing instructions, `.mcp.json` with the `bridge` HTTP server and the `bridge-events` channel, `.claude/settings.json` allowing the Bridge tools and read-only tools and denying edits to the project) and starts, in a tmux session `bridge-supervisor-<project>`, `claude --remote-control "Bridge supervisor <project>" --dangerously-load-development-channels server:bridge-events --add-dir <project path>` (API-key variables unset). tmux must be installed (`brew install tmux`). The first start is attended: `tmux attach -t bridge-supervisor-<project>`, accept the one-time development-channel prompt, authenticate the Bridge MCP with `/mcp`, detach with Ctrl-b d. Channels need a claude.ai login.
- **Per-run scratch folders.** Every execution gets `executions/<id>/tmp/`; `TMPDIR`, `TMP` and `TEMP` point at it and the assignment names it. When the execution is final the Bridge deletes that folder, only after checking that its resolved path is exactly `<execution folder>/tmp` (a symlink or any other path is refused).

Owner runbook: `./bridge restart` (once, so the server runs this build) → `./bridge supervisor <project> claude` → `./bridge supervise <project>` and attach once → `./bridge supervisor test-event <project> --wait` → open the session from the phone → tell the claude.ai chat supervisor to hand over → to go back, `./bridge supervisor <project> chatgpt` and `./bridge supervise <project> --stop`.

## Simple governance

A project entry may set `"governance": "simple"` (the default, when absent, is `"standard"`: every gate described in
this README applies). It is additive: standard projects behave exactly as before.

**Launching a simple project.** `run_claude_task` / `run_agent_task` with an `assignment` (`proposal_id` optional)
start a task when, and only when:

- automation for the project is not paused or stopped;
- the project has no active task, and `max_concurrent_tasks` allows another;
- the subscription-only authentication check passes;
- Claude Code's deny list applies (unchanged), and the 30-minute identical-repeat check passes (`allow_repeat`
  overrides it).

Nothing else is consulted: no required review before the next launch, no durable-proposal or hypothesis rule,
`follows_execution_id` is optional (recorded when given),
no protected-operation or owner authorization, no owner-decision block, no batch requirement, no evidence,
quality-gate or disagreement hold, and no branch policy. `get_pending_handoff` only reports `running`,
`finished_unreviewed` (informational) or `idle`, with `blocking: false`. Evidence capture, `get_task_result`, the
review tools (`set_review_status` still records reviews), `stop_claude_task` and pause/stop/resume work as for every
project. The agent gets a short system prompt instead of the long one: do the assignment completely; never push,
deploy, delete outside the workspace or change credentials; report what ran, the results and anything left undone.
`get_project_summary` and the Monitor's project JSON show `governance`.

## Retiring decisions and projects

- **No longer needed.** Every open decision in the Monitor has a "No longer needed" action with an optional one-line
  reason. It goes through the same confirmation, version and identity checks as Approve and Reject, records the owner's
  action in the decision's history, moves the decision to the history as "closed by the owner" and keeps the record.
  It authorizes nothing and starts nothing. It is not offered for a decision that an authorized plan is carrying out.
- **Close all open decisions** (project page): one confirmation lists exactly the decisions that will be closed
  (`GET /monitor/api/approvals/<project>/close-all` returns the list, its version and the confirmation text; the `POST`
  must send both back). A list that changed meanwhile closes nothing. Source-review steps are never closed in bulk.
  On the Mac, `./bridge decisions close-all --project <id>` only lists what would close and prints the version;
  `--confirm <version> [--reason "…"]` then closes exactly that list, and `./bridge decisions close --project <id> --id
  <decision> [--confirm <version>] [--reason "…"]` does the same for one decision. Both use the same checks and are
  recorded as "the owner on the Mac".
- **Stored state follows an authorization.** When the owner authorizes a decision, its stored record
  (`decisions/<project>.json`) now says `authorized_by_owner` with a `state_reason`, so nothing reports it as pending;
  the authorization record stays the authority and revoking it reopens the decision. For decisions authorized before
  this change, `./bridge decisions backfill-state --project <id> [--dry-run]` updates only `state`, `state_reason` and
  `state_backfilled_at`, never authorization records or history, and is idempotent.
- **May be out of date.** An open decision shows a note when a later accepted run that continues the same work (it
  follows the run that raised the decision, directly or through later runs) exists in the project. A suggestion only:
  the decision stays open until the owner decides.
- **Retired projects.** `"retired": true` on a project entry hides it from the Monitor project list, the owner
  approvals and every automation scan, and ChatGPT tools refuse it as an unknown project. Nothing is deleted: its
  data stays on disk and removing the flag (or `false`) restores it. Takes effect when the Bridge restarts. A retired
  project may keep the worktree an active project now uses (the "share a worktree" check applies only between active
  projects); restoring it is then refused until that worktree is free. Close its open decisions first
  (`./bridge decisions close-all --project <id>`): they are not reported once it is retired, but they stay in its
  store.

## Persistent autonomous development (optional, off by default)

This lets ChatGPT keep doing routine engineering work without asking you
again after every task. Once it is on, ChatGPT may start **exactly one**
follow-up task after each execution it has reviewed and accepted. This
continues until you turn it off; there is no 3-cycle batch to renew.

You can only switch it on locally:

```bash
./bridge autonomy enable --project my-app [--max-task-minutes 90]
./bridge autonomy status
./bridge autonomy disable --project my-app
```

- **No quotas:** there is no daily cycle cap, usage budget or cooldown
  (removed by the owner on 2026-10-27; `--cooldown-minutes`,
  `--max-cycles-per-day` and `--max-usd-per-day` are refused, and old
  values in the file are ignored). Development continues until its
  objective is met, a real failure needs you, or an owner decision is
  required. `--max-task-minutes` bounds one execution; a run that hits it
  continues with a correction.
- **Where it is stored:** `state/autonomy/<project>.json`.
  - The setting survives restarts.
  - The bridge reads it on every launch, so a change takes effect
    immediately.
  - If the file cannot be read, autonomy counts as off.
- **Separate from the ChatGPT handoff:** the handoff only posts the review
  request. You can turn either one on or off on its own.
- **Protected operations are never authorized:**
  - authoritative source-fact decisions;
  - publishing;
  - production migrations;
  - credentials;
  - irreversible Git;
  - deleting protected material;
  - bypassing architecture or grounding rules;
  - API billing.

  Every autonomous run's system prompt tells Claude Code to stop and report
  instead of doing these. The permission rules still deny them, and any
  such denial blocks the next cycle.
- **When a launch is refused:** the bridge records the reason, which you
  can see on the dashboard and in `get_automation_status`. It refuses an
  autonomous launch when:
  - the previous execution is not reviewed (or, for an ordinary
    successor, not accepted);
  - the previous execution failed or was cancelled;
  - the review raised architecture concerns;
  - the evidence was not finalized;
  - new unresolved errors or new regressions appeared;
  - a denial needs you;
  - automation is paused or stopped;
  - the launch would be a second successor, or would not follow the latest
    execution.
- **Corrective cycles:** when ChatGPT reviews work as `needs_correction`
  (failing tests, regressions, unmet criteria), `get_pending_handoff`
  answers `start_correction_cycle`. ChatGPT may then start one corrective
  successor with `continuation_kind="correction"` and a
  `correction_reason`.
  - The rejected review stays as recorded and becomes final.
  - The corrective run inherits the unresolved problems and the tests to
    rerun.
  - There is no limit on corrective attempts. Each one is reviewed
    independently, and each needs ChatGPT's own `needs_correction`
    decision.
  - Attempts without measurable progress are shown as diagnostic history,
    with an instruction to change the approach.
  - A corrective assignment identical to one that made no progress is
    refused.
  - A protected-operation denial blocks the next cycle unless the new
    assignment excludes that operation (`protected_operations_excluded`).
    The denied commands are then passed to Claude Code as never-retry.
  - A review with `architecture_concerns` always stops for you.
- **Owner decisions are operation-scoped:** a review with
  `user_decision_required` raises a decision that blocks only the work
  that depends on it, never the project.
  - Each launch declares, for every pending decision, `depends_on_decisions`
    (it waits) or `independent_of_decisions` (it proceeds, and the
    decision's operation is excluded from Claude Code's run). A decision
    recorded with `decision_blocks` blocks work performing those
    operations without a declaration.
  - The decision stays pending until you resolve it
    (`resolve_user_decision`); unrelated work never resolves it.
- **Protected operations need your authorization once:** significant UI or
  navigation changes, architecture, schema migrations, production
  deployment or publishing, authoritative source facts and rule interpretations,
  destructive operations, and the production AI provider or model.
  - An assignment declares them in `protected_operations`. When you approve
    it in ChatGPT ("I approve the Source Review UI fix."), ChatGPT records
    it with `authorize_assignment`, bound to its authenticated connection
    and by default to the planned assignment, which then launches with no
    further approval.
  - A correction of that work names the authorization
    (`owner_authorization_id`) and needs no second approval. A next step,
    another `protected_target` or another category needs a new approval. A
    changed approval of the same plan supersedes the earlier one.
  - A pending protected-operation decision (such as a production
    deployment) is approved by recording your words with
    `resolve_user_decision` or `authorize_assignment` (`decision_id`). That
    permits exactly the decision's stated operation.
  - ChatGPT keeps the tool list from its last connector refresh;
    `./bridge status` names tools it cannot see yet (refresh the connector in
    ChatGPT's settings).
  - Revoke with `revoke_owner_authorization`. On the Mac:
    `./bridge decisions authorize|revoke-authorization|authorizations`.
- **Owner Approval Center** (2026-10-30): every owner decision in one
  place, in the dashboard (**Approvals**, with a badge while any are
  pending; `/monitor#approvals`, phone-sized too) and in ChatGPT
  (`list_owner_decisions`, `get_owner_decision`, `submit_owner_decision`).
  Both read and change the same decision records.
  - Groups: Needs My Decision, Resolved / History. Each
    shows its title, rationale, the execution that raised it, its options
    (and the recommended one when the review marked it), consequences, the
    work that depends on it, whether unrelated work continues, and whether
    the Work-chat report named it. IDs are under Details.
  - Actions: Approve / Reject / Defer, or one button per stated alternative
    ("Choose 1", "Choose 2") for a judgment with alternatives. Each needs
    a confirmation that states exactly what it records, and an optional
    comment. Defer keeps it pending and authorizes nothing.
  - Every action names the version it was shown at: a decision changed or
    handled elsewhere meanwhile is refused (409) and shown as it is now. A
    retried submission (same request id) is recorded once.
  - It is bound to an authenticated identity: this Mac's user (the local
    dashboard), the relay session signed in with the owner passphrase (see
    "Remote access from a phone" for what else it may change), or ChatGPT's OAuth
    connection. With `resume_requires_local`, protected operations are
    approved only on the Mac.
  - Approving a protected operation records an owner authorization of
    exactly its stated operation (the same record as
    `authorize_assignment` with `decision_id`); it is shown as authorized,
    never as done. A decision an authorized plan resolves has no Approve
    button: it is resolved when the Bridge verifies the plan's run.
  - The review that raises a decision returns `owner_notification` for the
    run's Work-chat report, and every `get_pending_handoff` lists the
    unresolved decisions with the Approval Center link. The Bridge records
    that the report was posted; it cannot observe a push notification.
  - ChatGPT sees the three new tools after its connector is refreshed;
    until then the dashboard and `resolve_user_decision` work as before.
- **Bounded batches** (`./bridge batch start`) still work. While a batch is
  active, its own rules apply instead.
- **While autonomy is on,** every `run_claude_task` for that project must
  be an accepted successor. To run unrelated work, disable autonomy first.
- **ChatGPT's own confirmations** for write tools are never bypassed. They
  depend on your ChatGPT settings.

The dashboard strip shows:
- whether the handoff is on;
- whether autonomous development is on;
- the current execution;
- the last review;
- the next planned assignment;
- the last continuation decision;
- any blocked reason;
- the number of automatic cycles completed.

## Change-aware testing (`bridge_test`)

Claude Code spent much of its time re-running suites. With
`"change_aware_testing": true` on a project, the bridge gives Claude Code a
planner and runner, `build/bridge_test` (compiled by `./bridge`), and tells
it how to use them.

**`bridge_test plan`**
- Diffs the execution's launch snapshot against the working tree. Only this
  task's changes count; older uncommitted work is excluded.
- Maps the changed files to the tests that can see them:
  - through import closures;
  - through Dart scripts a test runs by path;
  - through data paths a test names literally;
  - through whole directories a test scans by name.
- Prints the targeted `analyze`/`format` commands for the changed files.
- A change whose impact cannot be traced (pubspec, analysis options, assets,
  untraced data) calls for the whole suite.
- `plan --all` plans the whole suite for a milestone.

**`bridge_test run --plan | <files> | --full`**
- Runs `flutter test`/`dart test` with a JSON report kept in the bridge's
  execution directory.
- Prints a compact summary plus the failing tests. The dashboard verifies
  the run from that summary.
- Records an input fingerprint for each test before and after the run.

**Reuse.** A test is reused instead of run only when the ledger holds a
verified pass for the identical input fingerprint. The fingerprint covers:
- the test's Dart import closure;
- the data it names;
- `pubspec.yaml`/`.lock` and analysis/test config;
- the Flutter/Dart SDK.

Only the bridge writes the ledger (`state/test_ledger/<project>.json`),
after the execution finishes. It records a run only if its inputs did not
change during the run and still match the finished files, recomputed by the
bridge. Failures are recorded as failures and never offered for reuse.

At completion the bridge re-checks every reuse claim and reports it as:
- `reused_verified`: the earlier pass still applies to identical inputs;
- `reuse_invalid`: the inputs changed after the plan.

`get_test_evidence` and the completion record list fresh runs and reused
results separately. Reused results are never shown as executed in the task.

**Limits.**
- Tests that open files through computed paths are never reused, unless the
  project declares the directories they read in `test_reuse_inputs` (for
  example large acceptance data and fixtures). That declaration is the owner's
  statement that computed paths stay inside them.
- Directories are fingerprinted by file path, size and modification time,
  not content (acceptance data can be tens of gigabytes). Single files over 20 MB are
  handled the same way.
- Only Dart/Flutter tests are planned; other test commands run as before.

## Setup on macOS (one time)

Prerequisites: macOS, Dart 3.9+, Git, Xcode Command Line Tools (the
launcher compiles small Swift helpers), Flutter (stable channel, on `PATH` or
set via `FLUTTER_BIN`, to build the primary Flutter Monitor; without it the
backup HTML Monitor still works at `/monitor/html/`), and Claude Code
authenticated with `claude auth login`. Native project-scope settings below
require Claude Code 2.1.257 or later. No local model is required
by the Bridge. Projects using local models must install their own models and
explicitly grant their narrow model directory when enabling filesystem scope.
Homebrew and `cloudflared` are needed only for the example's Cloudflare tunnel;
a fixed HTTPS relay is another supported option.

```bash
git clone <repository-url> ~/projects/ai-bridge
cd ~/projects/ai-bridge
cp config/bridge.example.json config/bridge.json
```

Edit the local configuration before starting. Keep one `projects` entry for
your first existing Git repository: set its unique `id`, absolute `path`,
and actual `branch`. Remove the second demonstration entry until that
worktree exists. Set `workspace_root` to the existing parent directory of
your registered projects. Each project needs its own non-overlapping worktree.
The example uses placeholder projects and hosts; it contains no owner account
or personal project registration. `initial_automation_state: "stopped"` is
available for projects that should initially remain inactive. Automatic
continuation authority is off until the owner explicitly enables it.

```bash
brew install cloudflared   # only when using the example tunnel
./bridge check
./bridge verify-auth
./bridge set-passphrase
./bridge up
./bridge monitor
```

The launcher installs Dart dependencies and builds local executables. Login
and passphrase entry are interactive setup steps; never paste credentials into
assignments. `set-passphrase` stores a PBKDF2 hash in the private state directory.
`verify-auth` checks the configured Claude login without launching an assignment.
Choose **New Task…** in the Monitor, paste one full Markdown assignment with
Objective and Acceptance Criteria headings, review the extracted details and
suggested action, and confirm. Required details and existing authorization,
branch and successor checks still apply. Only registered project ids can be
selected remotely; clients cannot supply worktree paths or verification commands.
Connect ChatGPT using the plugin setup below; Work event subscriptions are a
separate owner setup step under “MCP Events”. Do not enable `auth.mode: none`
on an exposed endpoint.

### Filesystem scope and macOS privacy

A working directory is **not** a sandbox. By default existing installations
retain their installed Claude sandbox policy. Bridge adds personal-folder
`Read` denies and instructions to avoid home-directory scans and global
Spotlight searches. These tool rules and instructions alone cannot constrain
arbitrary shell programs or prevent every macOS privacy prompt. Do not grant
Full Disk Access to make an unrelated-folder prompt disappear.

The sanitized example opts into Claude's native project-scope settings:

```json
"claude": {
  "filesystem_read_paths": []
}
```

An explicit list enables the native shell sandbox with fail-if-unavailable,
no unsandboxed retry, outside-working-directory file-tool read blocking, home
read denial and project read access. Add existing absolute directories here
only for approved dependencies or models, for example
`"filesystem_read_paths": ["~/models/my-model", "~/projects/shared-library"]`.
They are added as readable working directories with shell write and file-tool
Edit denials. Broad home/root grants, traversal, wildcard paths and grants
covering protected personal directories or git's credential store (such as
`~/.config` or `~/.config/git`) are rejected. Git's own configuration files
are readable (read-only) so `git status` works: `~/.gitconfig` and `config`,
`ignore` and `attributes` under `~/.config/git` (or `$XDG_CONFIG_HOME/git`),
each only if it exists, plus its resolved symlink target. Git's plaintext
credential stores (`~/.git-credentials`, `~/.config/git/credentials`) are
always denied, to both the shell sandbox and the Read tool. Existing configurations
that omit the key are not silently migrated: first inventory required SDK,
model, simulator and sibling dependency paths. Scope failures should be reported
with the exact required path and purpose; configure the narrow dependency
rather than retrying another access route. To retain the existing policy,
omit the key. Network access still follows the installed Claude sandbox policy;
configure approved dependency hosts there when needed.

This is defense in depth, **not process-wide isolation**. Claude's native Bash
sandbox covers shell children, while hooks, MCP servers, Claude runtime storage
and Bridge-owned configured verification commands run outside that shell
boundary. Inherited user/managed settings and excluded commands can affect it.
Audit those settings before relying on a security boundary; use managed policy
or a separate OS account/VM for untrusted projects. The Bridge does not display
an isolation badge or promise containment for these components. See the
[official Claude sandbox documentation](https://code.claude.com/docs/en/sandboxing)
and [read-scope settings](https://code.claude.com/docs/en/settings-reference#permissions-blockreadsoutsideworkingdirectories).
macOS privacy authorization belongs to the responsible executable and launch
context; previously granted app permissions may be inherited by subprocesses.

## Permanent URL through your own VPS (`relay`)

The recommended fixed URL is one your own server serves, with no Cloudflare
account or DNS move:

```
ChatGPT → https://ai-bridge.example.com/mcp → Caddy (HTTPS) on the VPS
        → VPS 127.0.0.1:18787 → SSH reverse tunnel (outbound from the Mac)
        → Mac 127.0.0.1:8788 → the bridge
```

- **The connection.** The Mac opens one outbound SSH connection: OpenSSH,
  key only, with the VPS host key pinned. No router port is opened.
- **VPS side.** The VPS end listens on loopback only. Caddy proxies only
  the bridge's public paths there: `/mcp`, the OAuth endpoints and
  `/healthz`. Everything else gets 404, including the dashboard (unless
  you opt in to the signed-in remote dashboard; see "Remote access from a
  phone").
- **The relay account** on the VPS can do one thing: hold that single
  reverse forward. It has no shell, TTY, password or other forwarding.
- **The Mac side** is a separate, remote-only listener. It answers only
  proxied requests for the hostname, so nothing arriving over the relay
  is ever treated as local, even from a process on the VPS.
- **OAuth** is unchanged.
- **Supervision.** The bridge server supervises the SSH client:
  - **Restarts** re-adopt it, so the connection isn't even rebuilt.
  - **Drops** (sleep/wake, Wi-Fi, VPS reboot): it reconnects with backoff
    of 5 s up to 120 s.
  - **Unfixable failures** (key rejected, host key changed, key file
    unusable) stop it with no retry loop.
  - **Probe:** every minute it fetches `https://<hostname>/healthz`. That
    must come back from *this* bridge through the relay, and a path that
    goes stale gets a fresh SSH connection.

```bash
./bridge relay setup --hostname ai-bridge.example.com --ssh-host <vps-ip>
```

`relay setup` creates a dedicated key, pins the VPS host key from
`~/.ssh/known_hosts`, renders `vps_setup.sh`, `vps_rollback.sh`, the
Caddy site and the sshd drop-in under `~/.ai-bridge/relay/`,
and prints the steps. It changes nothing on the VPS or in DNS.

The VPS script is idempotent and validates before applying (`sshd -t`,
`caddy validate`), reverting on failure. It adds one locked account, one
sshd drop-in for that account only, and one Caddy site, imported by a
single line in the Caddyfile.

Then:
- add one DNS `A` record for the hostname pointing at the VPS;
- `./bridge relay use ssh_vps`;
- `./bridge relay verify`.

To roll back: `./bridge relay use none`, and `vps_rollback.sh` on the
VPS. The Cloudflare `tunnel` settings are independent and stay available
as a rollback (`./bridge tunnel use quick|none`).

## Permanent URL: Cloudflare named tunnel

A quick tunnel's `trycloudflare.com` URL changes every time the tunnel
restarts, including after `./bridge down` or a reboot. ChatGPT cannot
change a plugin's URL, so each new address needs a new plugin. A
**named tunnel** keeps one hostname for good, for example
`https://ai-bridge.example.com/mcp`.

```json
"tunnel": {
  "mode": "named",
  "named": {
    "hostname": "ai-bridge.example.com",
    "tunnel": "<tunnel name or UUID>",
    "credentials_file": "~/.cloudflared/<tunnel-uuid>.json"
  }
}
```

**How it runs**
- The bridge server runs cloudflared itself, managed by `./bridge up`,
  `restart` and `down`; there is no extra process to manage. It uses a
  generated, private ingress config that routes only that hostname to
  `127.0.0.1:8787`; everything else gets 404.
- No inbound router port is opened. cloudflared reconnects by itself
  after network outages.
- If the cloudflared process exits, the bridge restarts it with backoff
  (5 s up to 120 s). After 5 exits in 10 minutes it stops trying and
  reports a failure.
- A broken named configuration (missing credentials, bad hostname) is
  reported and **never replaced by a temporary tunnel**.
- The credentials file stays outside the repository and private; the
  bridge only checks that it exists.
- `quick` mode and the older `{"command": [...]}` form still work as
  before.

**Requirement:** the hostname's domain must be a zone in your Cloudflare
account, meaning its DNS is served by Cloudflare's name servers.

**Commands**
- `./bridge tunnel setup --hostname <h>` checks this and prints the exact
  steps. Add `--run` (in a terminal) to run the Cloudflare steps after a
  yes for each one.
- `./bridge tunnel verify` runs the named tunnel temporarily, while ChatGPT
  keeps the current URL, and checks through the public hostname:
  - HTTPS and bridge health;
  - OAuth discovery;
  - MCP refusing unauthenticated and forged requests;
  - the dashboard staying local.
- `./bridge tunnel use named` switches modes and restarts. The previous
  temporary tunnel keeps running until `./bridge tunnel retire-quick`.
- **Rollback:** `./bridge tunnel use quick`.

`./bridge status` reports each layer separately: the cloudflared process,
its connection to Cloudflare (`/ready`), DNS, public HTTPS, whether MCP
still demands authentication, and ChatGPT's recent authenticated or
rejected requests. A running cloudflared alone is never reported as
working.

## Running in the background (`./bridge up`)

One command runs both processes as macOS background services (launchd
LaunchAgents in your own login session). No terminal window has to stay
open.

```bash
./bridge up
```
```bash
./bridge status
```
```bash
./bridge down
```
```bash
./bridge restart
```
```bash
./bridge doctor
```
```bash
./bridge logs --follow
```

- **`up`** starts the bridge server first. It waits for the MCP endpoint
  and the tunnel, then starts the ChatGPT handoff agent.
  - Running it again changes nothing, and it never starts a duplicate.
  - A server you started from a terminal is moved into the background
    service, keeping the tunnel and its URL.
  - It starts no Claude Code task. It does not change the handoff,
    autonomy or automation switches.
- **`down`** stops both services, including an agent you started in a
  terminal. Running Claude Code tasks keep running, and the next `up`
  re-adopts them. No state is deleted.
  - The services stay stopped, even after you log in again, until `up`.
  - `--keep-tunnel` keeps the tunnel URL.
- **`restart`** restarts both services and keeps the tunnel URL.
- **`status`** shows the whole system in one screen, with a one-line
  summary such as "Bridge running. Handoff agent stopped. Automatic
  reviews unavailable." and what to fix:
  - server, MCP endpoint, tunnel and the last ChatGPT tool call;
  - the agent, and the handoff and autonomy switches;
  - the current and latest executions, the latest handoff and the last
    review;
  - pending or blocked handoffs.
- **`doctor`** checks:
  - the configuration and passphrase;
  - the binaries and the Claude Code subscription login;
  - cloudflared;
  - the launchd jobs and duplicate processes;
  - the permissions the background agent recorded.
- **`logs`** shows the recent lines of the service events, server, agent
  and tunnel logs.
  - `--follow` follows them; `--lines N` sets the number of lines.
  - Name one log with `services`, `server`, `bridge`, `agent`, `tunnel` or `relay`.
  - Logs are rotated at 5 MB, keeping 2 old copies; they live in
    `~/.ai-bridge/logs/`.

**Recovery.** launchd restarts a service that exits unexpectedly. The
service then:
- records the crash in `state/services/<name>.json` and `logs/services.log`;
- waits with a bounded backoff (5, 10, 20 … at most 120 s);
- after 5 unexpected exits within 10 minutes, stops restarting and reports
  a crash loop until `./bridge up`.

A missing passphrase, a port taken by another program, or missing macOS
permission is recorded as *blocked*, never retried in a loop. The agent:
- resumes handoffs that were never sent;
- delivers completions that finished while it was down;
- never resends a handoff that was submitted or may have been (uncertain);
- skips anything ChatGPT already reviewed or continued.

Only one agent ever owns the event loop: a second one waits on standby.

**One-time macOS permission (required for automatic handoffs).** macOS
gives a launchd service's privacy permissions to the service's own
program, not to iTerm2. The background agent runs through
`build/bridge_launcher`, a tiny helper that is rarely rebuilt.
- On the first `up`, macOS shows its Accessibility dialog for
  `bridge_launcher`. Switch it on in System Settings → Privacy &
  Security → Accessibility.
- The agent waits and continues by itself within 30 s.
- The agent's startup check of Chrome may also ask to let
  `bridge_launcher` control Google Chrome (Automation).
- Until both are granted, `status` says the agent is waiting. An agent
  you run in iTerm2 keeps working meanwhile, and the background one takes
  over when you stop it.
- If `bridge_launcher` is ever rebuilt (only when
  `tool/launcher/bridge_launcher.swift` changes), grant it again.

**Login.** By default both services start when you log in
(`"services": {"start_at_login": true}`; the plists live in
`~/Library/LaunchAgents`). With `false`, only `./bridge up` starts them.
`./bridge down` always keeps them stopped until the next `up`.

The older commands still work. `start` and `stop` manage a server outside
launchd, and `chatgpt-handoff agent` runs the agent in a terminal.

## Everyday use

```bash
./bridge start     # server + tunnel in the background; prints the ChatGPT URL
```
```bash
./bridge status    # running?, URL, active tasks
```
```bash
./bridge logs      # recent log lines (--follow to follow)
```
```bash
./bridge monitor   # open the live Claude Code dashboard in your browser
```
```bash
./bridge automation stop --project my-app   # pause | stop | resume | status (also on the dashboard)
```
```bash
./bridge handoff   # what ChatGPT's next handoff check would see; when a scheduled task last checked
```
```bash
./bridge review    # the summary ChatGPT sees for the latest execution (--execution id)
```
```bash
./bridge batch status   # multi-cycle batch approval: batch start|status|end
```
```bash
./bridge notify-test    # send a test completion notification
```
```bash
./bridge verify-auth  # confirm Claude Code would run on your claude.ai subscription (launches nothing)
```
```bash
./bridge restart   # restart the bridge but keep the tunnel, so the ChatGPT URL stays the same
```
```bash
./bridge stop      # stop the bridge and tunnel (running Claude tasks continue; add --stop-tasks to end them)
```

`./bridge run` runs in the foreground instead. `./bridge check` validates the
config.

## Live dashboard

`./bridge monitor` opens <http://127.0.0.1:8787/monitor>, where you can watch
Claude Code work while ChatGPT orchestrates. It is part of the bridge server:
no extra process and no API calls. It only follows each execution's persisted
`claude_stream.jsonl`, so it never starts, resumes or changes a task.

There are two Monitors on the same API, sign-in and security checks; pick one by address. The Flutter Monitor
(`frontend/`, built into `web/monitor_flutter`; see "Development") is at `/monitor`. Its pages are Overview (Current
Task, What happens next, latest result and review), History, Settings, Details (results, code, tests, instructions,
logs, delivery, diagnostics) and Events. The HTML Monitor (`web/monitor`, no build) is at `/monitor/html/`; the
panels described below are the HTML Monitor's. Some of them are not in the Flutter Monitor yet.

- **Lifecycle:** the execution manager is authoritative, not the last
  stream event. The states are:
  - **queued**, **running**, **finalizing** (Claude Code has exited; the
    bridge is collecting evidence and running verify commands), then
    **completed**, **failed**, **cancelled** or **interrupted** (the process
    vanished without an exit record).
  - A restart during finalizing resumes it, and a dead process is reconciled
    automatically.
  - Claude Code's `result` event ends a *turn*, not the run, and a headless
    run can wake up for more turns. While the process is alive after a turn
    ends, the dashboard says so instead of "finished".
- **Following executions:** "Follow new executions" (on by default)
  switches to a new execution of the selected project as soon as it starts.
  Choosing an execution yourself pins it, and the page stops following. A
  banner then says when a newer execution is running, and "Show live
  execution" switches back. The top bar always says whether Claude Code is
  running through the bridge ("No Claude Code task is currently running
  through this bridge." otherwise) and when ChatGPT last called a tool.
- **Header:** project, execution (with Copy ID) and lifecycle, start and
  finish times, elapsed time (stopped when the process ends) and the time
  limit. Also the model, the verified billing/auth method (for example
  "claude.ai subscription (max) · verified"), the Claude process state, the
  last execution event, the dashboard's own stream connection, the last
  *authenticated* MCP request, and tunnel status.
- **Status colours:** running is blue, completed green, failed red,
  finalizing amber, cancelled neutral, and disconnected gray. Nothing
  blinks or animates.
- **Current activity:** taken from the real events, with the inferred phase
  (Investigation, Code editing, Build, Testing & checks, Evidence
  collection).
  - Long-running commands show their running time. Claude Code reports a
    command's output only when it finishes.
  - It distinguishes a running command, "thinking", a turn ended with the
    process alive, and "no events for 10+ minutes while the process is
    alive". It is never marked stalled because of a brief silence.
- **Counters** reconcile with the Tests and Problems tabs: verified passed
  and failed checks, unknown outcomes, shell command failures, tool errors
  and permission denials. Each tool call is counted once, even if its event
  is duplicated.
- **Test and check outcomes:**
  - **Passed** or **failed** only from the tool's own evidence: a
    `dart test`/`flutter test` summary line, `--reporter json` results,
    pytest/unittest summaries, analyzer verdicts by severity (info-only lints
    pass), `dart format --set-exit-if-changed`, or build output. The exit
    status counts only for a plain, unwrapped invocation.
  - A pipeline or compound command with no summary is **unknown**. If such a
    command failed, it is a **command error** (a wrapper such as `grep` may
    have failed, not the tests).
  - Interrupted or timed-out runs are **cancelled**.
  - `grep`/`tail` of a log is not a test run.
  - "Failures without a later verified pass" lists a failure until later
    verified passing runs cover the same test files (or the whole suite) with
    a compatible name filter.
- **Test reports read by the bridge:** when a test command writes a
  Flutter/Dart JSON report (`--reporter json > PATH`), the bridge reads it
  only if the file is inside one of the project's `test_artifact_roots`, or
  inside the project and written during this execution. The path never comes
  from anywhere else, so command text cannot make the bridge read arbitrary
  files. A parsed report gives exact passed/failed/skipped counts and the
  failing test names. With `test_baseline_file` configured, the failures are
  compared with the known baseline. The comparison is marked *verified* only
  when the report lists every failing test. Missing, stale, disallowed or
  incomplete reports are shown as such, never as passes.
- **Results tab:** shown automatically when an execution ends, unless you
  picked another tab. It includes:
  - "Copy results summary" (plain text without logs or secrets) and Copy ID;
  - **bridge-verified evidence**, kept separate from **Claude Code's
    claims**;
  - outcome, times, model, exit code, billing/auth, and whether the bridge
    finalized it. The cost is Claude Code's own *estimate* of model usage
    at API prices, not an actual charge;
  - permission denials and remaining problems;
  - Claude's final report, labelled unverified;
  - task-scoped created, modified and deleted files with line counts and
    diffs;
  - validation (tests, checks, builds, bridge verify commands, and what was
    not run);
  - the STATUS.md headline, accomplishments, blockers, decisions and next
    steps, with the full text available;
  - redacted execution artifacts from the bridge store, paged.
- **Independent review (Results tab):**
  - ChatGPT's recorded review status (Not reviewed, Reviewed or Needs
    correction), with its note;
  - how often and when ChatGPT last requested review evidence;
  - the completion-notification state;
  - an evidence summary: unresolved, unverified, corrected,
    known-baseline and safety-restriction counts;
  - open failures and failing test runs, with "Show in log" links.

  It updates in place when ChatGPT records a decision. Nothing is ever
  labelled approved because Claude Code exited successfully.
- **Completion banner:** the newest finished execution awaiting review,
  with Open and Dismiss. Dismissals are remembered in this browser.
- **Subagents tab:** each subagent's task, start, status
  (running/completed/failed) and latest activity. Click a subagent to show
  only its steps in the activity log.
- **Connection tab:** local bridge and MCP endpoint probes, tunnel process,
  public `/healthz` reachability, last authenticated request, last rejected
  token (expired or unknown), unauthenticated probes (normal: ChatGPT
  probes before authorizing), token refresh history, live token counts,
  whether reauthorization is required, and a plain-language verdict. It
  separates the bridge process, the MCP endpoint, the tunnel, authenticated
  ChatGPT requests and Claude Code executions, and lists recent MCP activity
  (tool name, outcome and duration only; never arguments, prompts or
  tokens). That history is bounded to 200 entries in
  `state/mcp_activity.json`. No token values are ever shown.
- **Activity log:** every read, edit, command, test, failure, denial,
  subagent step and Claude message.
  - Rows show status and duration. Click a row for its output;
    "Show full output" pages large outputs from disk.
  - Filters: All, Claude messages, Shell commands, File operations, Tests,
    Subagents and Problems. A search box filters locally.
  - Shell rows show the exit code. A running command shows its running
    time; Claude Code reports its output only when it finishes.
  - Auto-scroll stops when you scroll up and resumes when you choose
    "Resume". "Load earlier events" pages older history.
- **Layout:** full window width, a draggable splitter between the log and
  the tabs, and a compact mode. The selected tab, filter, splitter position
  and compact mode are remembered in the browser. On a phone the Progress
  card leads; "Technical log" shows the activity log and tabs.
- **Progress** (`progress` in the live summary; `lib/src/monitor/monitor_progress.dart`):
  - **Milestones** come from the assignment the bridge recorded at launch
    (objective and acceptance criteria) and its own evidence: assignment
    registered, launched on the verified subscription, code changes, tests
    and checks, STATUS.md updated, the run ending cleanly, bridge evidence
    and verify commands, and the independent ChatGPT review. States:
    Pending, In progress, Completed, Failed, Blocked, Skipped.
  - A work milestone completes only on bridge evidence at the end (the
    before/after snapshot, STATUS.md hash, verified test outcomes, verify
    commands), never on Claude's report. Tests complete only with a
    verified pass and no failure lacking a later verified pass; failures
    that exactly match a verified baseline are shown as inherited.
  - The indicator is "N of M milestones completed". There is no
    percentage. Elapsed time is shown against the limit, labelled as time,
    not completion. Without a recorded objective and criteria it says
    "Progress unavailable".
  - **Acceptance criteria** are split from the recorded text (numbered or
    bulleted). Each shows three separate tracks: Claude's claim (the line
    of its final report that refers to it, quoted, unverified), the Bridge
    check (only for what it can check: tests, analyze, format, STATUS.md,
    with the exact basis), and the ChatGPT review (whole-assignment
    acceptance). Nothing is "accepted" until ChatGPT records it.
  - **Engineering progress** (`engineering` in the summary;
    `monitor/milestone_registry.dart`, `engineering_progress.dart`): the
    assignment's own milestones, separate from the lifecycle above.
    - Registered once per execution, in `executions/<id>/milestones.json`,
      with stable ids `m1…`. Three sources: ChatGPT's optional
      `run_claude_task` `milestones` (each with its evidence); otherwise
      derived at launch from the prompt's numbered work items and
      validation bullets; for a run started earlier,
      `./bridge milestones register --execution <id> --file m.json`.
    - Evidence kinds: `edits` (the bridge snapshot), `check` (verified test
      results; a later verified failure reopens it), `command` (runs of a
      command, plus an optional `progress` counter), `status_file`,
      `review`, and `none` (shown as not verifiable by the Bridge).
    - Every state is re-derived from evidence on each read, so a restart or
      a replayed stream never changes or duplicates it.
    - It shows completed of total on a bar labelled "milestone completion",
      the current phase, the last completed milestone, the next one needing
      attention, and the criteria not yet accepted.
    - **Evaluation counts:** a `progress` spec (`root`, `file`, `total`,
      optional `key`, `group_by`) counts the complete JSONL rows a harness
      wrote inside the project during this execution. Anything malformed,
      outside the project or not yet written makes it "unavailable", never
      a partial guess.
  - **Diagnostics:**
    - each automation indicator explains itself;
    - "ChatGPT review:" gives the reason from the Bridge's records:
      running, finalizing, another reviewer's claim, a pending decision
      (from the decision lifecycle, not the raw review flag), a needed
      correction, or awaiting ChatGPT;
    - the MCP line separates a healthy connection (an older rejection is
      history), one rejection, repeated rejections, no successful
      connection, and rejections while a review waits (the only error).
  - **Activity:** Claude Code's own one-line description of a shell
    command leads; the raw command is under "Technical details".
  - **Latest updates:** short readable lines from the same deduplicated
    events (edits, check results with the tool's own counts, denials,
    subagents, turn ends). Claude's narration, reads and ordinary commands
    between two such events fold into one line. Also: blockers, the last
    real progress time, test case counts from a finished run's own
    summary or report, and "no new events for N minutes" (never called a
    hang).

Updates stream over Server-Sent Events: one bridge-wide stream (execution
list, MCP activity) and one per viewed execution. Each event has a stable
sequence number taken from the persisted stream, so refreshing the page, a
dropped connection or a bridge restart resumes without gaps or duplicates.

The page updates in place and never rebuilds a panel wholesale:
- the log is append-only, with batched inserts;
- lists are reconciled by key;
- a panel re-renders only when its own data changed;
- stale responses are discarded after you switch executions.

So scroll position, expanded rows, open sections, the selected tab and the
filter all survive live updates. The browser keeps at most 2,000 log rows.
A finished execution's results are fetched once, not polled.

**Security.**
- **Permanent URL:** `http://127.0.0.1:8787/monitor`. Bookmark it; there
  is no login link, cookie or session, so nothing expires (`./bridge
  monitor` just opens it). Old `/monitor/login?code=…` links redirect there.
- `/monitor` answers only requests made directly to the loopback listener
  with a loopback `Host`. Anything carrying tunnel or proxy headers
  (`Cf-Ray`, `Cf-Connecting-Ip`, `X-Forwarded-*`, `Forwarded`) or a public
  hostname gets a plain 404, so the dashboard is unreachable through the
  VPS relay (whose listener also refuses it) or a Cloudflare URL.
- Only processes of the macOS user running the bridge get in (checked with
  `lsof` per browser connection); another account on the Mac gets 403.
- Actions (Pause, Stop, Resume, and Stop task if enabled) also need the
  dashboard's custom request header (which other websites cannot send
  without a preflight that is never granted) and a typed confirmation.
- APIs reject cross-origin requests. Execution ids are validated, and file
  diffs are limited to files the task changed.
- All output passes through the bridge's secret redaction.
- The data views are read-only. Pause/Stop/Resume Automation and **New
  Task…** (`"monitor": {"allow_launch": true}`, the default) work here and,
  for an owner signed in with the passphrase, on the remote dashboard (see
  below); New Task is `run_claude_task` itself, so every gate still
  applies. **Stop Execution** appears only when
  `"monitor": {"allow_stop": true}` is set. Each needs confirmation.
  Project selection and following executions are described at the start of
  this section.

**Remote access from a phone (opt-in).** With
`"relay": {…, "remote_monitor": true}` the dashboard is also served at
`https://<relay hostname>/monitor`, through the same VPS relay as MCP:
- The Mac's loopback listener is never exposed. Requests arrive only via
  Caddy (HTTPS) → the SSH reverse tunnel → the relay-only listener, which
  checks the hostname and proxy headers.
- Sign-in is the bridge owner passphrase (`./bridge set-passphrase`), with
  the OAuth consent page's shared failure lockout (see "Passphrase lockout"
  under "Security model"; `./bridge unlock` ends it). The session is a random
  token in a `__Host-` cookie (Secure, HttpOnly, SameSite=Strict); only its
  SHA-256 is stored, in `state/monitor_remote_sessions.json`. It lasts as
  long as an OAuth refresh token (30 days), ends at "Sign out", and every
  session ends when the passphrase changes.
- Everything without a session gets 401 (the page redirects to sign-in).
- What a signed-in owner can change remotely (each with the same
  confirmation and checks as on the Mac): Approval Center decisions and
  approvals (protected operations stay on the Mac with
  `resume_requires_local`), **New Task…** (`monitor.allow_launch`, through
  `run_claude_task` and all its gates), Pause, Stop and Resume Automation,
  **Stop Execution** (`monitor.allow_stop`), and MCP event subscriptions.
  Every other change is refused (403): autonomy settings, event recovery
  and the rest stay on the Mac. A session without the owner role is
  read-only.
- It depends on the Mac: the dashboard is served by the bridge on the Mac,
  so it works while the screen is locked, but not while the Mac sleeps or
  is offline (the relay reconnects on wake).
- Activation: set the flag, `./bridge relay setup` (re-renders the Caddy
  site with `/monitor`), run the rendered `vps_setup.sh` on the VPS (as
  before), `./bridge restart --server`, then `./bridge relay verify`.

## Connecting ChatGPT

This was verified against OpenAI's help center and developer docs on
2026-10-22.

1. `./bridge start` and copy the printed **ChatGPT MCP server URL**
   (`https://<random>.trycloudflare.com/mcp`).
2. Open <https://chatgpt.com/plugins>, select **+**, then **Add custom MCP
   server**. Name it "AI Bridge", paste the URL under
   **Connection → Server URL**, and choose **OAuth** as the authentication.
   Accept the risk acknowledgement, then **Create as a plugin** and install
   it.
3. ChatGPT opens the bridge's approval page. Enter your passphrase and click
   **Approve**.
4. In a conversation, type `@` and pick the plugin, for example: "@Claude Code
   Bridge read the project status". Selecting the plugin applies to that
   message only, so mention it again for follow-ups. ChatGPT asks you to
   confirm write actions (`run_claude_task`, `stop_claude_task`). You can
   allow them for the rest of the conversation.

**Plan limits.** OpenAI's docs list full MCP (write tools) for Business and
Enterprise/Edu, and describe Pro as "read/fetch only". **Tested 2026-10-22 on
a Pro account in ordinary ChatGPT web Chat:** all five tools worked,
including `run_claude_task`. ChatGPT read STATUS.md, launched a task, waited
for and retrieved the verified result, evaluated it, and drafted the next
assignment, all in one conversation. OpenAI may still tighten this, in which
case use *Fallback* below.

**Tunnel URL changes.** The tunnel runs as its own process, and
`./bridge restart` leaves it running. The URL therefore survives bridge
restarts, but a `trycloudflare.com` URL changes whenever the tunnel itself
restarts (`./bridge stop`, a reboot). ChatGPT does **not** let you edit a
plugin's server URL; only its name and description can be changed. A new URL
therefore means creating a new plugin under a different name (or deleting
the old one first) and approving it again. For daily use, get a stable URL:
use a named Cloudflare tunnel or an ngrok domain and set `public_url`, or use
OpenAI's Secure MCP Tunnel (next section).

**ChatGPT UI notes.** The first click on **Create as a plugin** only runs
discovery, so click it again if the dialog stays open. When you `@`-mention,
pick the plugin from the menu: typing the full name can complete to a
similarly named plugin.

### OpenAI Secure MCP Tunnel (alternative)

This is an outbound-only connector, so the bridge has no public endpoint at
all. It needs an OpenAI Platform organization (your personal one is fine)
with Tunnels permissions, and a `CONTROL_PLANE_API_KEY`. Create a tunnel at
<https://platform.openai.com/settings/organization/tunnels>, download
`tunnel-client`, then:

```bash
tunnel-client init --profile ai-bridge --tunnel-id <tunnel_id> --mcp-server-url http://127.0.0.1:8787/mcp
```

Set `"tunnel": {"command": ["tunnel-client", "run", "--profile",
"ai-bridge"]}`. The tunnel forwards MCP traffic only, not the OAuth pages,
so also set `"auth": {"mode": "none",
"i_understand_no_auth_is_only_for_secure_mcp_tunnel": true}`. In ChatGPT,
choose **Connection → Tunnel** and **No authentication**. OpenAI's docs do
not say whether personal Plus or Pro accounts may use tunnels, and this path
has not been tested here.

## Fallback when ChatGPT blocks write tools

ChatGPT enforces write permission per account, and the bridge does not try to
get around it. No tool is mislabelled as read-only. On a read-only plan:

- ChatGPT still uses `get_project_status`, `get_project_context` and
  `get_task_result`. It reads results directly, so you no longer copy
  STATUS.md.
- You start the assignment yourself with one command. Paste ChatGPT's
  assignment into `assignment.txt` (or pipe it from the clipboard). The CLI
  uses the same safety settings, session continuity and evidence as the MCP
  tool:

  ```bash
  pbpaste | ./bridge submit --project my-app
  ```

  Then ask ChatGPT to "get the task result".

## Security model

- Listens on loopback only. Non-loopback `host` values are rejected.
- `/mcp` requires an OAuth bearer token, issued only after the owner
  passphrase is entered. PKCE S256 is mandatory. Tokens are stored as
  SHA-256 hashes in mode-600 files under `~/.ai-bridge`. Access tokens last
  1 hour and refresh tokens rotate (30 days). `./bridge revoke-all`
  disconnects every client.
- The passphrase is stored as a PBKDF2-HMAC-SHA256 hash (600,000
  iterations, random salt). A hash from an older release (210,000
  iterations) keeps working and is re-hashed at the next successful
  sign-in; remote dashboard sessions survive that.
- **Client registration** (open to anyone who reaches the tunnel, as
  ChatGPT's connector requires) accepts only the allowed redirect URIs, at
  most 5 per client and 512 bytes each. At most 10 registrations are
  accepted per 10 minutes, from everyone together. At most 50 clients are
  kept: a new registration replaces the oldest client that holds no live
  token, never one that does. A client that never completed authorization
  is removed after 24 hours. At most 64 consent requests wait in memory.
- **The consent page** shows the client's name, its client ID and when it
  was registered ("2026-12-08 16:20 UTC (3 minutes ago)"). Approve only a
  client you connected yourself just now; anything registered earlier, or a
  name you did not expect, should be denied.
- **Passphrase lockout.** After 5 wrong passphrases within 15 minutes, the
  consent page and the remote dashboard sign-in are locked for 15 minutes.
  The count is global: requests through the tunnel carry no trustworthy
  client address, so anyone's failures lock everyone out, the owner
  included. To end it at once, run `./bridge unlock` on the bridge's Mac.
  It also clears the registration limit above, takes effect in the running
  bridge at its next check, and restarts nothing. It is local only (it
  writes a file in the private state directory); no MCP tool or web page
  can unlock. If the lock keeps coming back, someone is guessing your
  passphrase: check `./bridge logs`, choose a stronger passphrase with
  `./bridge set-passphrase`, and consider `./bridge revoke-all`.
- Browser requests with a foreign `Origin` are rejected. Request bodies are
  capped (1 MB for `/mcp`).
- Only registered project ids are accepted. Instruction and context files must
  be relative paths inside the project. `..`, absolute paths, symlinks that
  leave the project, and credential-like files (`.env`, `env/`, keys,
  service-account JSON and similar) are refused.
- Logs never include headers, query strings or tool arguments. All logged
  text and returned command output pass through a redactor for bearer tokens
  and API keys. Claude Code inherits your environment (so its login works),
  minus `BRIDGE_*` variables, anything listed in `remove_env`, and all API
  credentials and provider overrides. See "Billing: claude.ai subscription
  only" above; that policy has no setting to turn it off.

## Configuration reference (`config/bridge.json`)

Top level: `port`, `state_dir`, `public_url` (optional; otherwise derived from
the tunnel's forwarded host), `auth.mode` (`oauth` | `none`),
`auth.allowed_redirect_prefixes`, `tunnel.command` (argv, started and
stopped with the bridge), `max_concurrent_tasks`, and `claude` defaults.

`claude` keys (global, overridable per project): `permission_mode` (`auto`,
`acceptEdits`, `dontAsk` or `plan`), `max_duration_minutes`, `model`,
`effort`, `max_budget_usd`, `disallowed_tools` (replaces the defaults),
`extra_disallowed_tools` (adds to them), `remove_env`, `executable`.

Register each repository as one `projects` entry with a unique `id` and an
absolute `path`; each project needs its own, non-overlapping worktree (see
"Setup on macOS"). `branch` and `allowed_branches` name the branch(es) a
task may run on. Clients choose only among registered project ids, and the
Monitor's project selection is described under "Live dashboard". Top-level
`workspace_root` (optional) confines every project path.

Project keys: `id`, `name`, `path`, `branch`, `allowed_branches`,
`initial_automation_state`, `governance` (`standard` or `simple`; see "Simple governance"), `retired` (`true` hides the project; see "Retiring decisions and projects"), `milestone_noun`, `legacy_milestone_pattern`,
`status_file`, `instruction_files`,
`context_files`, `testing_notes`, `verify_commands`, `test_command_patterns`,
`append_system_prompt`, `test_artifact_roots`, `test_baseline_file`,
`review_watch_paths`.

Top level also takes:
- `notifications.macos` (default `false`): completion notifications;
- `notifications.chatgpt_url`: an `https://chatgpt.com/...` conversation
  link a notification click opens;
- `keep_awake_while_running` (default `true`);
- `automation.resume_requires_local` (default `false`): resume only from the
  dashboard or CLI.

Project keys `change_aware_testing` (default `false`) and
`test_reuse_inputs` (directories every test may read) configure
`bridge_test`.
- `verify_commands` are argv lists the bridge runs itself after each task, as
  verified evidence.
- `test_command_patterns` are extra regexes that mark test runs in the
  transcript.
- `test_artifact_roots` are directories where the dashboard may read JSON
  test reports written by test commands. `/`, `/tmp`, your home directory
  and paths containing `..` are rejected.
- `test_baseline_file` is a text file with one known-failing test name per
  line, used to check a run against the baseline.
- `review_watch_paths` is a list of `{"label", "pattern"}` objects (regexes
  over project-relative paths). The review evidence lists changed files that
  match them, for example migrations or retrieval code. This is evidence
  only.

## Troubleshooting

- **ChatGPT doesn't show the new review tools.** ChatGPT loads a
  connector's tool list when it connects. Refresh the existing connector in
  ChatGPT's app/connector settings; the URL and plugin stay the same, and no
  new plugin is needed.

- **ChatGPT says it can't connect.** Run `./bridge status` and check that the
  URL ends in `/mcp` and matches the current tunnel URL. Quick-tunnel URLs
  change on restart. Check `~/.ai-bridge/tunnel.log`.
- **The approval page never appears, or OAuth fails.** Run `./bridge logs`
  and look for `Rejected client registration`. The redirect URI must start
  with an entry in `auth.allowed_redirect_prefixes`. Add the URI shown in
  ChatGPT's server settings if OpenAI changes it.
- **401 after it worked before.** The token expired and the refresh failed,
  or you ran `revoke-all`. Reconnect the plugin in ChatGPT.
- **"already has an active execution".** One task per project. Use
  `get_task_result`, or `stop_claude_task`.
- **"Refused: the bridge only runs Claude Code on the claude.ai
  subscription".** Run `./bridge verify-auth` to see why. If it says logged
  out or expired, run `claude` in a terminal and `/login` with your
  claude.ai account. If it reports an API key, a provider override is set in
  a way the bridge cannot remove (for example in Claude Code's own
  settings). Remove it there.
- **A task failed instantly.** `get_task_result` shows stderr. Run
  `claude auth status` in a terminal. Raw output is in
  `~/.ai-bridge/executions/<id>/`.
- **Claude didn't do X and lists a permission denial.** That is the safety
  layer working. Do X yourself, or adjust the project's `claude` settings
  deliberately.
- **Bridge restarted mid-task.** The task keeps running and is re-adopted. If
  its process vanished, the task shows as `failed` with `interrupted: true`,
  and its logs are kept.

## Development

```bash
dart test        # unit, OAuth/HTTP, execution, review and headless-browser tests (fake claude)
```
```bash
dart analyze
```
```bash
dart run tool/build_monitor.dart                 # Monitor tests, analysis and release build into web/monitor_flutter
(cd frontend && flutter analyze && flutter test) # Flutter Monitor tests only
```

There are two Monitors. The Flutter Monitor at `/monitor` is the web app in `frontend/`, served from its build in
`web/monitor_flutter` (not in git). `./bridge check`, `serve` and `up` (and `start`, `run`, `restart`) build it
when it is missing or older than `frontend/`. Without Flutter, or when a build fails, they print a warning and carry
on: an existing build keeps being served, and a missing one makes `/monitor` answer with a page explaining how to
build it. The HTML Monitor at `/monitor/html/` is `web/monitor` served as-is, with no build. The headless-browser
tests for the Flutter Monitor skip until it has been built; those for the HTML Monitor always run.

Layout: `bin/bridge_server.dart` (CLI), `lib/src/mcp` (protocol and tools),
`lib/src/http` (transport), `lib/src/claude` (CLI arguments and stream
parsing), `lib/src/execution` (lifecycle and process groups),
`lib/src/projects` (status, context, git), `lib/src/security` (OAuth, paths,
redaction), `lib/src/monitor` (dashboard events, metrics, SSE, security),
`lib/src/review` (review evidence, error classes, completion records,
batches),
`lib/src/tunnel.dart` (tunnel process), `frontend/` (the Flutter Monitor) with
`tool/build_monitor.dart` (builds it into `web/monitor_flutter`), and
`web/monitor` (the HTML Monitor).

## Development worktrees

Read [the worktree rules in AGENTS.md](../AGENTS.md#persistent-development-worktrees)
before creating, moving or retiring a worktree. Persistent development belongs in
visible siblings such as `project-codex` and `project-claude`; reuse existing
worktrees and preserve all uncommitted work.
