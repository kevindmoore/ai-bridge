# AGENTS.md — AI Bridge engineering rules

## Persistent Development Worktrees

This is mandatory for Claude Code, Codex and future agents, before any worktree
creation, move or retirement. Persistent development worktrees belong in
visible, durable directories adjacent to the primary repository: `project/`,
`project-codex/`, and `project-claude/` when needed. Never put important work in
`/tmp`, `/private/tmp`, caches or hidden temporary directories. Temporary
worktrees are permitted only for explicitly disposable test fixtures.

- Inspect `git worktree list --porcelain`, destination existence, branch/HEAD,
  tracked/untracked/ignored work and active processes before changing worktrees.
- Reuse an existing appropriate worktree; do not create unnecessary copies.
- Resolve the destination and its ancestors before creation; refuse a temporary,
  cache or hidden development location, including symlink aliases into one.
- Never automatically delete, reset, clean, stash or overwrite uncommitted work.
- Use Git worktree commands to move or retire registered worktrees. Do not use
  Finder, manual directory copies or filesystem moves as migration shortcuts.
- Do not move a worktree that another process is using; stop and report the
  precise blocker. Do not edit another agent's owned worktree or start a parallel
  integration without coordination.
- Record and verify exact Git state and file integrity before and after a move.
  Preserve historical evidence and pending patches; update current development
  references without rewriting execution records.

These are agent workflow requirements, not a global Git hook or application
filesystem sandbox.

These rules are permanent. They apply to every change in this repository.

## Build location

The live server, Monitor assets and handoff executable are built and served from one checkout. Optionally, a local,
untracked marker file `.bridge-canonical-checkout` (naming the checkout's own physical path; gitignored) pins the
build location: when it exists, `./bridge` and `dart run tool/build_monitor.dart` refuse to build in any other
checkout, so a stray copy cannot compile and deploy stale source. Without the marker any checkout may build.

- A development worktree never serves, deploys or restarts anything; work there is merged before it is built and
  deployed.
- Every build records the source revision in `build/artifacts.json` (path, sha256, git HEAD, branch, whether the
  source scope has uncommitted changes, and a sha256 of the exact source tree built). Deploy only recorded artifacts.
- The handoff agent runs `build/chatgpt_handoff` through `build/bridge_launcher`, the program macOS Accessibility is
  granted to. A rebuild replaces `chatgpt_handoff` by atomic rename and never touches the launcher; the running agent
  keeps its old image until the owner restarts it. `./bridge publish-handoff [--dry-run]` copies only a built handoff
  executable and its provenance to another checkout's runtime path (not needed when building in place).
- Local config (`config/bridge.json`), durable state (`~/.ai-bridge`), build output and credentials are never
  committed.

## Tools and Scripts Are Written in Dart (2026-11-24)

The Bridge is a Dart project, so every tool, script and test fixture kept in this repository is written in Dart:
helper commands under `tool/`, test fixtures and fakes under `test/fixtures/`, and scripts kept under `docs/`.

- Do not add Python (or another language) for a kept tool. Use a Dart script (`dart <file>.dart`, or
  `#!/usr/bin/env dart` for an executable fake), or one plain shell command where that is all it takes. Existing shell
  fakes (`test/fixtures/*.sh`) and the Swift launcher (`tool/launcher/`, which macOS needs as a native binary) stay.
- Throwaway helpers that never enter the repository (a scratch folder, or a gitignored `build/verification/` run
  folder) may use anything. Prefer Dart there too.
- A fake that launchd or another minimal-PATH environment starts names the Dart executable exactly
  (`Platform.resolvedExecutable`), because `#!/usr/bin/env dart` cannot find `dart` without the user's PATH.
- Frozen copies kept as records (`docs/hardening-temporary-archive/`, decision records) are history: they are not
  rewritten or converted.

## No Arbitrary Timeouts or Limits

Do not introduce any of the following without explicit user
authorization:
- timeouts or expiration periods;
- retry limits or maximum attempt counts;
- correction-count limits (a cap on corrective cycles, under any name);
- fixed lease or claim expiration;
- automatic shutdown or stop conditions.

Never silently abandon recoverable work. If something cannot proceed, it
stays pending, visible and recoverable.

- A per-request bound is allowed so one call cannot hang. Examples: a
  helper command, an HTTP probe, waiting for a page to load, an MCP tool
  call that ChatGPT ends.
- Such a bound is distinct from abandoning the workflow. When it is
  reached, that single attempt ends and the workflow retries. It never
  ends the workflow.
- Backoff that repeats its last interval is allowed: it bounds resource use.
  A retry sequence must never end in a permanent failure for a recoverable
  condition.

## Durable Operations

A legitimate pending operation must survive all of these:
- idle periods;
- restarts of the bridge, the handoff agent or the Mac;
- browser closure;
- disconnected networks;
- screen locking, the screen saver and display sleep;
- temporary service outages.

Keep it in durable state files and resume it on start.

## State-Based Completion

Use verified execution, review, delivery and successor states to decide
that something is complete. Never use elapsed time.

- A handoff ends when one of these holds:
  - it is reviewed;
  - it is continued;
  - it is handled elsewhere;
  - the user disables it.
- A review claim ends when one of these happens:
  - a decision is recorded;
  - its holder gives it up;
  - another path takes it over with a fenced generation.

## Safe Recovery

Recover stalled operations without duplicate submissions, conflicting
reviews or bypassing safety gates.

- **Fencing.** Use fencing tokens (claim generations), exclusive OS locks
  and atomic writes. A stale owner's decision is rejected, never merged.
- **Uncertain deliveries.** Never resend an uncertain delivery
  automatically. Keep it for the user's reconciliation:
  `./bridge chatgpt-handoff reconcile <event> sent|not-sent`.
- **Abandoned reviews.** Never resolve one by approving it.
- **Liveness.** Never assume a reviewer stopped because its heartbeat is
  old. Take over only when that is safe, because the old owner is fenced
  out.

## No Repeated Ineffective Assignments

- Corrective attempts that made no measurable progress are diagnostic
  history. They are never a reason to stop.
- The reviewer must change the engineering approach.
- An assignment identical to an earlier corrective attempt that made no
  progress is refused, by identity rather than by count.

## Bridge-Owned Browser Resources Stay Isolated

- **The Bridge's window.** The bridge delivers only into its own Chrome
  window, named "AI Bridge". Ownership is recorded in
  `chatgpt_handoff/managed_window.json` and is never inferred from tab
  positions or from which window is in front.
- **The user's tabs and windows** are never navigated, typed into,
  selected, closed or moved. The one exception: their front window is put
  back in front after a handoff. They are never used as a delivery target,
  even when they show the configured conversation.
- **Page content.** Page URLs are read only in the Bridge's own window.
  Elsewhere, only window and tab ids are read.
- **If the user takes over the Bridge's window** (navigates it elsewhere),
  it becomes theirs: unnamed, left as it is, and a new one is made.
- **No new window while one is named.** At most one window is created per
  attempt, and none while a named one exists.
- **The helper targets the Bridge window by its frame**
  (`BRIDGE_WINDOW_FRAME`) and never falls back to another window.
- **No global keystrokes.** Typing goes only to Chrome, only while it is
  in front, only after every readiness check. The user's front app,
  window and tab are restored and verified after every handoff.

## Notifications Report the Current State, Never History

- A local notification is a convenience, never a development controller.
  It never decides, delays or authorizes review or continuation.
- Before delivering, and on every scan, a queued report is reconciled
  with the current project state. It is `superseded` (kept as audit,
  never sent) once its execution has a successor, a newer execution
  exists, or the cloud run recorded its Work-chat report
  (`record_owner_report`), unless an owner decision on it is still
  unresolved.
- Never replay a backlog. Never send a review request for a reviewed
  execution, an obsolete launch instruction, or an approval request for a
  resolved decision.

## Routine Development Operations Are Authorized

The owner authorized these permanently (2026-10-29); they never need a
fresh approval (`routineOperations` in `lib/src/review/decisions.dart`):
- tests and analyzers;
- debug builds;
- restarting the project's own development services;
- reading local files and evidence; temporary research artifacts;
- correcting tests and application code.

A pending protected-operation decision that only asks for one of these is
covered with `apply_standing_authorization` (or `./bridge decisions
cover`). The Bridge refuses it unless the operation positively matches the
category and mentions nothing consequential. Consequential operations still
need the owner:
- production deployment or publication;
- production database changes not already authorized as a plan;
- destructive operations on user data or protected artifacts;
- credentials and security configuration;
- authoritative source content and rule interpretations;
- significant architecture decisions;
- irreversible Git;
- terminating unrelated applications, processes or workloads.

## Owner Decisions Block Only What Depends on Them

- An unresolved owner decision blocks the operation it concerns, never the
  project. An assignment depends on it when it names it
  (`depends_on_decisions`) or performs a protected operation it gates
  (`decision_blocks`). Independent work continues, with the decision's
  operation excluded from the run (`independent_of_decisions`). Work needs
  no declaration to be independent (ChatGPT may hold a tool list without
  the scope fields). A direct continuation of the execution that raised a
  decision with no recorded scope waits for it (the approval it asked for,
  or a correction of the work a judgment is about), unless it declares
  itself independent; the next cycle after an accepted review that raised a
  judgment proceeds (2026-10-30). Decisions are never resolved or changed
  by this.
- Protected operations (`protectedCategories` in
  `lib/src/review/owner_authorizations.dart`): significant UI or
  navigation changes, significant architecture, schema migrations,
  production deployment or publishing, authoritative source facts and rule
  interpretations, destructive operations on protected data, the
  production AI provider or model. Each needs an owner authorization
  (`authorize_assignment`, or `./bridge decisions authorize` on the Mac).
  Everything else is routine engineering.
- An authorization is bound to an authenticated identity (an OAuth client
  of this bridge, the local CLI, or the Bridge Monitor's Approval Center:
  this Mac's user, or a relay session signed in with the owner passphrase),
  never to a name in prompt text. It
  records the owner's words, scope, operations and origin. It stays valid
  across sessions and conversations until revoked or superseded. It covers
  exactly its approved plan (sha256, first launch only) and corrections that
  follow an execution launched under it, with the same `protected_target`;
  a next step, another target or another category needs a new approval. A
  changed approval of the same plan is a new version that supersedes the
  old one. Launching the plan's text keeps the plan's declaration (a launch
  may add to it, never weaken it). Every launch mode (ordinary, autonomous,
  correction, batch) passes the same check (`AutonomyControl.scopeBlock`).
- The owner's explicit approval of one protected-operation decision (for
  example a production deployment) is recorded with `resolve_user_decision`
  or `authorize_assignment` (`decision_id`) from an authenticated
  connection. It authorizes exactly that decision's stated operation,
  target and limits, and every gate (handoff, launch) reads it the same
  way. Judgment decisions are decided, never authorized.
  A correction of work launched under that approval (review
  `needs_correction`, protected operations within the decision) is the
  same approved work: the continuation reconciler verifies it, links it to
  the exact proposal and launches it once, with no second approval
  (2026-11-15). A next step, an added protected operation or a new owner
  question raised by the review exceeds it, and the Monitor names that
  difference and the decision the owner must make. "Waiting for the owner"
  is shown only when such an owner decision is actually open.
- ChatGPT re-reads the tool list only when its connector is refreshed. A new
  tool is invisible to it until then (`./bridge status` names the missing
  ones), so instructions never depend on a newly added tool alone.
- The Approval Center (dashboard) and `submit_owner_decision` (ChatGPT)
  record owner actions in the same decision store, each naming the version
  it was shown at (stale or already-handled actions are refused, a repeat
  is recorded once). A protected operation's approval goes through the
  same authorization record and is never shown as done.
- Review judges the work; authorization permits operations. An accepted
  review never needs a redundant approval gate.

## Approval Screens Use Plain Language

Every owner approval screen shows, by default:
- a concise action title;
- one or two plain sentences describing the action;
- a short consequence, when relevant;
- clear action buttons.

Rules for the default view:
- **No technical identifiers.** It never shows hashes, execution, decision
  or authorization ids, process ids, paths, raw authorization prose or
  internal gate terminology.
- **Technical details hold the rest.** The complete authorization,
  evidence and identifiers go in an explicitly expandable Technical
  details section, closed by default. It is available before consent,
  including on the confirmation page.
- **Consent covers the exact operation.** The short summary only presents
  the decision. Consent always records the exact operation, decision
  version, scope and confirmation, with server checks, audit records and
  request idempotency unchanged. The shortened text is never what is
  authorized.
- **Older decisions get a safe fallback.** A decision without a short
  summary gets a concise generic description, with its full wording under
  Technical details.

## No Hidden Limits

If an external API or dependency imposes a timeout or limit, document it
precisely. Examples: macOS, ChatGPT, OAuth, SSH, GitHub. Do not add another
arbitrary internal restriction on top of it.

## Limits that remain, and why

Keep these. Do not change them without the user's explicit instruction.

**User-authorized:**
- the per-task runtime limit (`max_duration_minutes`, autonomy
  `max_task_minutes`);
- a batch's cycle count: the owner's own finite scope; the batch is
  complete when its requested cycles have run;
- crash-loop detection for the background services.

**Safety-critical:**
- one active Claude Code execution per project;
- one successor per predecessor (`follows_execution_id`);
- the duplicate-assignment window;
- no automatic resend of an uncertain handoff;
- relay stops for a rejected key or a changed host key;
- fenced review tokens, which reject stale decisions;
- the owner passphrase lockout (5 wrong passphrases in 15 minutes lock the
  OAuth consent page and remote dashboard sign-in; `./bridge unlock` ends
  it);
- OAuth dynamic client registration bounds (owner-authorized 2026-12-08),
  because anyone who reaches the tunnel may register: 5 redirect URIs per
  client and 512 bytes per URI, 10 registrations per 10 minutes
  (`./bridge unlock` clears it), 50 registered clients (a new one replaces
  the oldest client holding no live token), 24 hours for a client that
  never completed authorization, and 64 consent requests waiting in memory.

**Removed by the user's decision, never to be reintroduced:**
- `max_unproductive_corrections` and any corrective-cycle count;
- the daily autonomous-cycle cap (`max_cycles_per_day`), the daily usage
  budget (`max_estimated_usd_per_day`) and the cooldown
  (`cooldown_minutes`), removed 2026-10-27;
- the batch total duration (`total_minutes`), and batch stops on
  unresolved errors, regressions or unmet acceptance: those are corrected,
  never stopped on (2026-10-27).

Do not replace them with higher numbers, equivalent counters, new manual
approval gates or hidden stop conditions. Authorized engineering
continues until its objective is met, a real technical failure needs
intervention, or an owner boundary is reached.

**Externally imposed:**
- OAuth token lifetimes;
- MCP tool-call duration (`wait_seconds` ≤ 100);
- the ChatGPT scheduled-task cadence and approvals;
- macOS session locking.
