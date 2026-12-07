import 'package:ai_bridge/src/review/chatgpt_handoff.dart';
import 'package:test/test.dart';

/// "Put timestamps on these messages" (owner, 2026-11-25): every message the Bridge posts in the ChatGPT conversation starts
/// with a time line (the run's recorded finish in Pacific time, the project, what happened), asks ChatGPT to start its reply
/// the same way, and stays one line. Without a recorded time the older, undated text is produced unchanged, so messages
/// already in the conversation are still recognized as the Bridge's own.
void main() {
  final finished = DateTime.utc(2026, 11, 25, 4, 38, 26);

  test('the review request starts with the Pacific time line and asks for a dated reply; one line', () {
    final m = handoffMessage(
      eventId: 'evt-exec_1',
      projectId: 'acme-app',
      executionId: 'exec_1',
      outcome: 'completed',
      exitCode: 0,
      test: false,
      finishedAt: finished,
    );
    expect(m, startsWith('[November 24, 2026, 8:38:26 PM PST · acme-app · run exec_1 finished, review requested] AI Bridge handoff evt-exec_1:'));
    expect(m, endsWith('Begin your reply with the bracketed time line at the start of this message.'));
    expect(m, isNot(contains('\n')));
  });

  test('without a recorded time the message is exactly the older undated text', () {
    String make({DateTime? at}) => handoffMessage(
      eventId: 'evt-exec_1',
      projectId: 'acme-app',
      executionId: 'exec_1',
      outcome: 'completed',
      exitCode: 0,
      test: false,
      finishedAt: at,
    );
    final undated = make();
    expect(undated, startsWith('AI Bridge handoff evt-exec_1:'));
    expect(undated, isNot(contains('Begin your reply')));
    // The dated message is exactly: the time line, the undated text, the request for a dated reply.
    expect(
      make(at: finished),
      '${messageTimeLine(finished, 'acme-app', 'run exec_1 finished, review requested')}$undated Begin your reply with the bracketed time line at the start of this message.',
    );
  });

  test('the report of a review done elsewhere is dated the same way', () {
    final m = reportMessage(
      eventId: 'evt-exec_2',
      projectId: 'acme-app',
      executionId: 'exec_2',
      outcome: 'completed',
      exitCode: 0,
      test: false,
      finishedAt: DateTime.utc(2026, 7, 4, 19, 5, 1),
    );
    expect(m, startsWith('[July 4, 2026, 12:05:01 PM PDT · acme-app · run exec_2 finished, already reviewed] AI Bridge handoff evt-exec_2:'));
    expect(m, isNot(contains('\n')));
  });

  test('the time line names the moment, the project and what happened', () {
    expect(messageTimeLine(finished, 'demo', 'x happened'), '[November 24, 2026, 8:38:26 PM PST · demo · x happened] ');
    expect(messageTimeLine(null, 'demo', 'x'), '');
  });
}
