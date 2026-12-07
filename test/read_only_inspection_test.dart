import 'package:ai_bridge/src/review/evidence_explanations.dart';
import 'package:test/test.dart';

/// The recognizer behind `explain_evidence` kind `exploratory_superseded` for read-only jq inspections. The two commands are
/// the retained shapes of exec_20261109_203955_b31564 (ev_7000, ev_19000): a leading `R=… &&` assignment, jq pipelines ending
/// in `cut`, an unquoted `====` that zsh rejects, and a loop whose `set -- $pair` zsh does not word-split.
const ev7000 = r"""R=.acceptance_runs/pipeline_check_20261105_p1 && jq '.success, .failure_families_note, (.analysis // null)' $R/protocol.json | cut -c1-1800; echo ====; jq -c '.cases[]|{case,role,family,question,retained_label,repeat,adj:.adjudication_key}' $R/cohort.json | cut -c1-1500""";
const ev7000Output = '{\n  "definition": "all four"\n}\nnull\nnull\n(eval):1: === not found';
const ev19000 = r"""R=.acceptance_runs/pipeline_check_20261105_p1_run && jq -r '"\(.case) \(.arm) run\(.run_index) status=\(.status)"' $R/results.jsonl; echo; for pair in "c139:U05 BASE 0" "c139:U05 PDF 0"; do set -- $pair; echo "=== $1 $2 run $3"; jq -r --arg c "$1" --arg a "$2" --argjson r "$3" 'select(.case==$c and .arm==$a and .run_index==$r)|.output' $R/results.jsonl; done""";
const ev19000Output =
    'c139:U05 BASE run0 status=ok\n\n=== c139:U05 BASE 0  run \njq: invalid JSON text passed to --argjson\nUse jq --help for help with command-line options,\nor see the jq manpage, or online docs  at https://jqlang.github.io/jq';

void refuses(String command, String output, int? exit, Pattern why) =>
    expect(() => requireReadOnlyJqInspection(command, output, exit), throwsA(isA<StateError>().having((e) => e.message, 'message', contains(why))));

void main() {
  test('the exact retained ev_7000 shape: `&&` assignment, jq | cut pipelines, zsh refusing an unquoted ====', () {
    requireReadOnlyJqInspection(ev7000, ev7000Output, 1);
  });

  test('the exact retained ev_19000 shape: loop, `set -- \$pair`, positional parameters, jq usage error', () {
    requireReadOnlyJqInspection(ev19000, ev19000Output, 2);
  });

  test('a variable the command never assigned is still refused, after `&&`, in a pipeline and inside a loop', () {
    refuses(r'R=a/b && jq . $Q/x.json | cut -c1-9', 'jq: error (at <stdin>:0): x', 5, 'did not assign');
    refuses(r'jq . $R/x.json', 'jq: error x', 5, 'did not assign');
    refuses(r'for p in "a b"; do jq . $Z/f.json; done', 'jq: error x', 5, 'did not assign');
  });

  test('the assignment must be a plain word: no substitution, no second command smuggled into the value', () {
    refuses(r'R=$(rm -rf x) && jq . $R/x.json', 'jq: error x', 5, 'command substitution');
    refuses('jq . `id`', 'jq: error x', 5, 'command substitution');
    refuses(r'jq . $(id)', 'jq: error x', 5, 'command substitution');
  });

  test('only read-only tools: rm, an interpreter and a trailing non-jq command are refused', () {
    refuses(r'R=x && rm -f $R/a; jq . a.json', 'jq: error x', 5, 'not a read-only inspection tool');
    refuses(r'R=x && python3 -c "print(1)"; jq . a.json', 'jq: error x', 5, 'not a read-only inspection tool');
    refuses(r'jq . a.json; sort b.txt', 'jq: error x', 5, 'does not end in a jq filter');
    refuses(r'sort b.txt | jq . a.json', 'jq: error x', 5, 'does not end in a jq filter');
    refuses(r'for p in "a"; do rm -f x; jq . a.json; done', 'jq: error x', 5, 'not a read-only inspection tool');
  });

  test('writes: only /tmp is allowed, including through a loop variable or a positional parameter', () {
    requireReadOnlyJqInspection(r'R=/tmp/x && jq . a.json > $R/o.json', 'jq: error x', 5);
    refuses('jq . a.json > out.json', 'jq: error x', 5, 'writes outside a temporary directory');
    refuses(r'for p in "a b"; do set -- $p; jq . a.json > $1; done', 'jq: error x', 5, 'writes outside a temporary directory');
    refuses(r'for p in "a b"; do jq . a.json > $p; done', 'jq: error x', 5, 'writes outside a temporary directory');
  });

  test('loops and `set` are limited: `set -e`, a malformed loop and background jobs are refused', () {
    refuses(r'set -e; jq . a.json', 'jq: error x', 5, 'set --');
    refuses('jq . a.json &', 'jq: error x', 5, 'background job');
    refuses('for p; do jq . a.json; done', 'jq: error x', 5, 'loop');
  });

  test('the failure must be the inspection\'s own: a success, an unrelated exit, or another tool failing is refused', () {
    refuses(ev7000, ev7000Output, 0, 'not one of jq');
    refuses(ev7000, '{}\nsome other failure', 1, 'not one of jq');
    refuses(ev19000, 'no jq line here', 2, 'no jq filter error');
    refuses(ev19000, ev19000Output, 1, 'not one of jq');
    refuses(ev19000, '$ev19000Output\ncut: stdin: Illegal byte sequence', 2, 'another tool also failed');
    refuses(ev7000, '$ev7000Output\nNo such file or directory', 1, 'another tool also failed');
  });

  test('the original compact form still works: leading `NAME=value;` and a plain jq filter', () {
    requireReadOnlyJqInspection(r'R=a/b; jq .x $R/c.json', 'jq: error (at a/b/c.json:0): Cannot index', 5);
  });
}
