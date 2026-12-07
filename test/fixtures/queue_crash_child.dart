// Child process for request_queue_crash_test.dart: opens the real project control record of an isolated state
// directory and promotes a waiting request through the real `AutomationControl.propose`, then is killed by
// SIGKILL (a true crash, no cleanup) at the exact point the test asks for:
//   before_commit  inside propose's project lock, after promotion was validated, before the record is written;
//   after_commit   right after propose returned, so the plan and the promotion were committed together.
// Arguments: <mode> <bridge.json> <queue_id> <follows_execution_id>
import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';

/// Dies by SIGKILL the first time the promotion asks whether a task is running (inside the lock).
class CrashingManager extends ExecutionManager {
  CrashingManager(super.config, {super.pollInterval});
  bool armed = false;

  @override
  Execution? activeFor(String projectId) {
    if (armed) {
      stdout.writeln('crashing-before-commit');
      Process.killPid(pid, ProcessSignal.sigkill);
      sleep(const Duration(seconds: 30));
    }
    return super.activeFor(projectId);
  }
}

Future<void> main(List<String> a) async {
  final mode = a[0], queueId = a[2], follows = a[3];
  final config = BridgeConfig.fromJson(
    (jsonDecode(File(a[1]).readAsStringSync()) as Map).cast<String, Object?>(),
  );
  final manager = CrashingManager(
    config,
    pollInterval: const Duration(milliseconds: 100),
  );
  await manager.init();
  final monitor = MonitorService(manager);
  final review = ReviewService(monitor);
  final store = CompletionStore(
    manager,
    facts: review.completionFacts,
    sender: null,
    dashboardUrl: (e) => 'http://127.0.0.1/monitor#exec=${e.id}',
  );
  final batches = BatchStore(
    manager,
    reviewOf: store.read,
    factsOf: store.read,
  );
  final automation = AutomationControl(
    manager,
    batches: batches,
    completions: store,
  );
  final saved = automation.requests.find('demo', queueId);
  manager.armed = mode == 'before_commit';
  automation.propose(
    'demo',
    assignment: '${saved['text']}',
    objective: '${saved['title']}',
    acceptanceCriteria:
        'The request is done exactly as written and its checks pass.',
    autoStart: false,
    follows: follows,
    queueId: queueId,
  );
  manager.armed = false;
  stdout.writeln('committed');
  Process.killPid(pid, ProcessSignal.sigkill);
  sleep(const Duration(seconds: 30));
}
