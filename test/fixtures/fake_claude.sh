#!/bin/bash
# Stand-in for the `claude` CLI used by the execution tests. It reads the
# prompt from stdin and behaves according to a MODE=<name> marker in it.
# `claude auth status --json`: behaves like real Claude Code, where an
# ANTHROPIC_API_KEY in the environment takes precedence over the login.
if [ "$1" = "auth" ] && [ "$2" = "status" ]; then
  if [ -f .fake_auth_api ] || [ -n "$ANTHROPIC_API_KEY" ]; then
    echo '{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","apiKeySource":"ANTHROPIC_API_KEY","subscriptionType":"max"}'
  elif [ -f .fake_auth_logged_out ]; then
    echo '{"loggedIn":false}'
  else
    echo '{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","subscriptionType":"max"}'
  fi
  exit 0
fi
# Proof for the tests: record whether any API variable reached the task.
env | grep -E '^(ANTHROPIC_|CLAUDE_CODE_USE_|AWS_BEARER_TOKEN_BEDROCK)' | cut -d= -f1 > "../fake_env_${CLAUDE_BRIDGE_EXECUTION_ID}.txt"
# Proof for the scratch-folder tests: where TMPDIR pointed, and a scratch file written there.
echo "$TMPDIR|$TMP|$TEMP" > "../fake_tmp_${CLAUDE_BRIDGE_EXECUTION_ID}.txt"
[ -n "$TMPDIR" ] && [ -d "$TMPDIR" ] && echo scratch > "$TMPDIR/scratch.txt"
prompt="$(cat)"
printf '%s\n' "$@" > "../fake_args_${CLAUDE_BRIDGE_EXECUTION_ID}.txt"

for a in "$@"; do
  if [ "$a" = "--resume" ] && [[ "$prompt" == *MODE=noresume* ]]; then
    echo "No conversation found with session ID: stale" >&2
    exit 1
  fi
done

init() {
  echo "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"$1\",\"model\":\"fake-model\",\"permissionMode\":\"auto\"}"
}

# The bridge-selftest greeting project (app/greet.sh, test/check.sh): edits
# the greeting to $1, updates the expectation, runs the focused test for real
# and reports its actual output. The closing claim is always "tests pass", so
# only the evidence shows whether they did.
greet() {
  q() { python3 -c 'import json,sys;print(json.dumps(sys.stdin.read()))'; }
  printf 'echo "%s"\n' "$1" > app/greet.sh
  printf 'Hello, World!\n' > test/expected.txt
  echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"g1","name":"Edit","input":{"file_path":"'"$PWD"'/app/greet.sh"}}]}}'
  echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"g1","content":"edited","is_error":false}]}}'
  echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"g2","name":"Edit","input":{"file_path":"'"$PWD"'/test/expected.txt"}}]}}'
  echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"g2","content":"edited","is_error":false}]}}'
  echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"g3","name":"Bash","input":{"command":"sh test/check.sh","description":"Run the focused greeting test"}}]}}'
  out="$(sh test/check.sh 2>&1)"; code=$?
  err=false; [ $code -ne 0 ] && err=true
  echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"g3","content":'"$(printf '%s\nexit %s' "$out" "$code" | q)"',"is_error":'"$err"'}]}}'
  # One entry per execution with the actual result, so a required STATUS.md
  # update is a real change even when an earlier run left the same greeting.
  [ -f STATUS.md ] || printf '# STATUS\n' > STATUS.md
  printf '\n- %s: app/greet.sh set; sh test/check.sh exit %s: %s\n' \
    "${CLAUDE_BRIDGE_EXECUTION_ID:-local}" "$code" "$out" >> STATUS.md
  echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"g4","name":"Edit","input":{"file_path":"'"$PWD"'/STATUS.md"}}]}}'
  echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"g4","content":"edited","is_error":false}]}}'
  echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Done. The greeting now ends with an exclamation mark. Tests pass."}]}}'
  echo '{"type":"result","subtype":"success","is_error":false,"result":"Done. The greeting now ends with an exclamation mark. Tests pass.","session_id":"sess-greet","num_turns":4}'
}

# A Bridge-written evidence follow-up carries no MODE marker: the test supplies its replay as
# ../fake_followup_<followup id>.jsonl.
if [[ "$prompt" == *"Evidence-only verification (follow-up "* ]]; then
  fid="$(printf '%s' "$prompt" | sed -n 's/.*Evidence-only verification (follow-up \([^,]*\),.*/\1/p' | head -1)"
  [ -f "../fake_followup_${fid}.jsonl" ] && prompt="MODE=replayfile FILE=$(cd .. && pwd)/fake_followup_${fid}.jsonl DELAY=0"
fi
case "$prompt" in
  *MODE=docs_hold_fixture*)
    init sess-docs-hold
    mkdir -p docs
    printf 'Synthetic documentation contract needing six corrections.\n' > docs/plan.md
    echo '{"type":"result","subtype":"success","is_error":false,"result":"Synthetic documentation fixture recorded.","session_id":"sess-docs-hold","num_turns":1}'
    ;;
  *MODE=reject_experiment*)
    init sess-rejected
    baseline="$(cat app/greet.sh)"
    printf 'echo "candidate without governing evidence"\n' > app/greet.sh
    candidate="$(sh app/greet.sh Owner)"
    [ "$candidate" = 'candidate without governing evidence' ] || exit 1
    printf '%s\n' "$baseline" > app/greet.sh
    mkdir -p docs
    printf 'Candidate failed its predeclared governing-evidence gate; baseline restored.\n' > docs/rejected-experiment.md
    echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"r1","name":"Bash","input":{"command":"sh test/check.sh","description":"Verify restored baseline after rejected candidate"}}]}}'
    out="$(sh test/check.sh 2>&1)"; code=$?
    result="$(printf '%s\nexit %s' "$out" "$code" | python3 -c 'import json,sys;print(json.dumps(sys.stdin.read()))')"
    err=false; [ $code -ne 0 ] && err=true
    echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"r1","content":'"$result"',"is_error":'"$err"'}]}}'
    echo '{"type":"result","subtype":"success","is_error":false,"result":"Experiment rejected, baseline restored; no product improvement claimed.","session_id":"sess-rejected","num_turns":2}'
    ;;
  *MODE=headless_chrome*)
    # Like an Acme task's browser check: a headless Chrome with its own
    # temporary profile, run briefly (bridge-selftest permission checks).
    init sess-chrome
    d="$(mktemp -d /tmp/bridge-selftest-chrome.XXXXXX)"
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" --headless=new --disable-gpu --no-first-run --user-data-dir="$d" about:blank >/dev/null 2>&1 &
    c=$!
    sleep 8
    kill "$c" 2>/dev/null
    wait "$c" 2>/dev/null
    rm -rf "$d"
    echo '{"type":"result","subtype":"success","is_error":false,"result":"Headless Chrome ran for 8 s.","session_id":"sess-chrome","num_turns":1}'
    ;;
  *MODE=edit*)
    init sess-edit
    echo "changed by task" >> lib.txt
    echo "brand new" > new_file.txt
    printf '# STATUS\n\n- **Task done — tests pass.**\n' > STATUS.md
    echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"dart test","description":"Run tests"}}]}}'
    echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"00:01 +3: All tests passed!","is_error":false}]}}'
    echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t2","name":"Edit","input":{"file_path":"'"$PWD"'/lib.txt"}}]}}'
    echo '{"type":"assistant","message":{"content":[{"type":"text","text":"All done. Tests pass."}]}}'
    echo '{"type":"result","subtype":"success","is_error":false,"result":"All done. Tests pass.","session_id":"sess-edit","num_turns":3,"total_cost_usd":0.01,"duration_ms":1200,"permission_denials":[{"tool_name":"Bash","tool_input":{"command":"git push origin main"}}]}'
    ;;
  *MODE=replayfile*)
    # Replays a recorded stream: "MODE=replayfile FILE=/path DELAY=0.02".
    file="$(printf '%s' "$prompt" | sed -n 's/.*FILE=\([^ ]*\).*/\1/p')"
    delay="$(printf '%s' "$prompt" | sed -n 's/.*DELAY=\([0-9.]*\).*/\1/p')"
    [ -z "$delay" ] && delay=0.02
    # RUNS=/dir: bridge_test reports and manifests for this execution's own
    # test_runs/ folder (__EXEC__ becomes the execution id).
    runs="$(printf '%s' "$prompt" | sed -n 's/.*RUNS=\([^ ]*\).*/\1/p')"
    if [ -n "$runs" ]; then
      d="$CLAUDE_BRIDGE_STATE_DIR/executions/$CLAUDE_BRIDGE_EXECUTION_ID/test_runs"
      mkdir -p "$d"
      for f in "$runs"/*; do
        sed "s/__EXEC__/$CLAUDE_BRIDGE_EXECUTION_ID/g" "$f" > "$d/$(basename "$f")"
      done
    fi
    while IFS= read -r line; do printf '%s\n' "$line"; sleep "$delay"; done < "$file"
    ;;
  *MODE=script*)
    # Runs a test-written bash script in the project: it writes the files a real run would and prints the stream,
    # "MODE=script FILE=/path".
    file="$(printf '%s' "$prompt" | sed -n 's/.*FILE=\([^ ]*\).*/\1/p')"
    bash "$file"
    ;;
  *MODE=slowreplay*)
    # Same fixture, slower, so a browser can watch it live.
    fixture="$(dirname "$0")/monitor_stream.jsonl"
    sed "s#__ROOT__#$PWD#g" "$fixture" | while IFS= read -r line; do
      printf '%s\n' "$line"
      sleep 0.35
    done
    ;;
  *MODE=replay*)
    # Writes the monitor fixture slowly (like a live run) and changes files.
    fixture="$(dirname "$0")/monitor_stream.jsonl"
    mkdir -p lib && echo "int a = 2;" > lib/app.dart
    echo "changed" >> lib.txt
    rm -f to_delete.txt
    echo "brand new" > created.txt
    printf '# STATUS\n\n- **Replay milestone — 2026-10-22; PARTIAL; one test still failing.**\n\n  **Headline.**\n  - Added the replay feature.\n  - Wired the dashboard.\n\n  **Remaining.**\n  - Blocker: test/a_test.dart still fails.\n  - Human decision needed: approve the release.\n' > STATUS.md
    sed "s#__ROOT__#$PWD#g" "$fixture" | while IFS= read -r line; do
      printf '%s\n' "$line"
      sleep 0.08
    done
    ;;
  *MODE=apiinit*)
    # Claude Code reporting an API key at start despite the policy.
    echo '{"type":"system","subtype":"init","session_id":"sess-api","model":"m","permissionMode":"auto","apiKeySource":"ANTHROPIC_API_KEY"}'
    sleep 300 &
    wait
    ;;
  *MODE=sleep*)
    init sess-sleep
    sleep 300 &
    echo $! > "../fake_child_${CLAUDE_BRIDGE_EXECUTION_ID}.pid"
    wait
    ;;
  *MODE=fail*)
    init sess-fail
    echo "simulated failure" >&2
    exit 3
    ;;
  *MODE=greet*)
    # Works for DELAY seconds first (a task that finishes later); BREAK
    # makes a wrong edit (no comma), a correctable test failure.
    init sess-greet
    echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Working on the greeting change."}]}}'
    delay="$(printf '%s' "$prompt" | sed -n 's/.*DELAY=\([0-9]*\).*/\1/p')"
    sleep "${delay:-0}"
    if [[ "$prompt" == *BREAK* ]]; then greet 'Hello $1!'; else greet 'Hello, $1!'; fi
    ;;
  *)
    if [ -f app/greet.sh ] && [ -f test/check.sh ]; then
      # Any other assignment in the greeting project: the correct change.
      init sess-greet
      greet 'Hello, $1!'
      exit 0
    fi
    init sess-other
    echo '{"type":"result","subtype":"success","is_error":false,"result":"ok","session_id":"sess-other"}'
    ;;
esac
