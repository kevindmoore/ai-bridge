import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import '../data/events.dart';
import '../data/models.dart';
import '../state/monitor_controller.dart';
import 'common.dart';

/// Row encodings made for search; only counted so tests can prove rows are not re-encoded on every rebuild.
@visibleForTesting
int liveLogEncodeCount = 0;

// Own the inspected execution's stream so a successor cannot redirect its log.
class LiveLog extends StatefulWidget {
  const LiveLog({
    super.key,
    required this.c,
    required this.executionId,
    required this.snapshot,
    required this.query,
    required this.onOutput,
    this.onReset,
  });
  final MonitorController c;
  final String executionId, query;
  final Json? snapshot;
  final void Function(int) onOutput;
  final VoidCallback? onReset;
  @override
  State<LiveLog> createState() => _LiveLogState();
}

class _LiveLogState extends State<LiveLog> {
  final rows = <int, Json>{};
  final _searchText = <int, String>{};
  final scroll = ScrollController();
  EventConnection? connection;
  StreamSubscription<BridgeEvent>? subscription;
  String filter = 'All', agent = '', error = '';
  bool follow = true, complete = true, reconnecting = true, loading = false;
  int generation = 0;
  int? gapBefore, gapAfter;
  static const filters = [
    'All',
    'Agent messages',
    'Shell commands',
    'File operations',
    'Tests',
    'Subagents',
    'Problems',
  ];
  @override
  void initState() {
    super.initState();
    merge(widget.snapshot);
    connect();
    followEnd();
  }

  @override
  void didUpdateWidget(covariant LiveLog oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.snapshot, widget.snapshot)) {
      merge(widget.snapshot);
      followEnd();
    }
  }

  void put(Json row) {
    final seq = row['seq'] as int;
    rows[seq] = row;
    _searchText.remove(seq);
  }

  String searchText(Json row) {
    final seq = row['seq'];
    if (seq is! int) {
      liveLogEncodeCount++;
      return jsonEncode(row).toLowerCase();
    }
    return _searchText[seq] ??= () {
      liveLogEncodeCount++;
      return jsonEncode(row).toLowerCase();
    }();
  }

  void merge(Json? page) {
    if (page == null || page['events'] is! List) return;
    for (final row in objects(page['events'])) {
      if (row['seq'] is int) put(row);
    }
    complete = page['complete'] != false;
  }

  void connect() {
    subscription?.cancel();
    connection?.close();
    final epoch = ++generation;
    connection = widget.c.events.open(
      'executions/${Uri.encodeComponent(widget.executionId)}/stream',
    );
    subscription = connection!.events.listen((event) {
      if (!mounted || epoch != generation) return;
      if (event.type == 'reset') {
        final reset = ++generation;
        setState(() {
          rows.clear();
          _searchText.clear();
          gapBefore = null;
          gapAfter = null;
          complete = false;
          reconnecting = true;
        });
        scheduleMicrotask(() {
          if (!mounted || generation != reset) return;
          widget.onReset?.call();
          connect();
          unawaited(earlier(latest: true));
        });
        return;
      }
      setState(() {
        if (event.type == 'error' || event.type == 'invalid') {
          reconnecting = true;
        }
        if (event.type == 'summary' || event.type == 'log') {
          reconnecting = false;
        }
        if (event.type == 'gap') {
          complete = false;
          if (event.data['before'] is int && event.data['after'] is int) {
            final before = event.data['before'] as int,
                after = event.data['after'] as int;
            gapBefore = gapBefore == null || before > gapBefore!
                ? before
                : gapBefore;
            gapAfter = gapAfter == null || after < gapAfter! ? after : gapAfter;
          }
        }
        if (event.type == 'log' && event.data['seq'] is int) put(event.data);
      });
      if (event.type == 'log') followEnd();
    });
  }

  void followEnd() {
    if (!follow) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && follow && scroll.hasClients) {
        scroll.jumpTo(scroll.position.maxScrollExtent);
      }
    });
  }

  Future<void> earlier({bool latest = false}) async {
    final epoch = generation;
    if (loading && !latest) return;
    setState(() => loading = true);
    final seqs = rows.keys.toList()..sort();
    final cursor = gapBefore ?? seqs.firstOrNull;
    final fillingGap = !latest && gapBefore != null;
    try {
      final page = await widget.c.api.get(
        'executions/${Uri.encodeComponent(widget.executionId)}/events${latest || cursor == null ? '' : '?before=$cursor'}',
      );
      if (!mounted || epoch != generation) return;
      final before = scroll.hasClients ? scroll.position.maxScrollExtent : 0.0;
      final offset = scroll.hasClients ? scroll.offset : 0.0;
      setState(() {
        final wasComplete = complete;
        merge(page);
        if (fillingGap && gapBefore == cursor) {
          final pageSeqs = objects(
            page['events'],
          ).map((e) => e['seq']).whereType<int>().toList()..sort();
          gapBefore =
              page['complete'] == true ||
                  pageSeqs.isEmpty ||
                  pageSeqs.first <= gapAfter!
              ? null
              : pageSeqs.first;
          complete = page['complete'] == true || wasComplete;
        }
        error = '';
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && epoch == generation && scroll.hasClients && !follow) {
          scroll.jumpTo(
            (offset + scroll.position.maxScrollExtent - before).clamp(
              0,
              scroll.position.maxScrollExtent,
            ),
          );
        }
      });
      followEnd();
    } catch (e) {
      if (mounted && epoch == generation) setState(() => error = '$e');
    } finally {
      if (mounted && epoch == generation) setState(() => loading = false);
    }
  }

  bool visible(Json e, Json? result) {
    if (agent.isNotEmpty &&
        e['parent'] != agent &&
        e['id'] != agent &&
        e['ref'] != agent) {
      return false;
    }
    if (widget.query.isNotEmpty) {
      final q = widget.query.toLowerCase();
      if (!searchText(e).contains(q) &&
          !(result != null && searchText(result).contains(q))) {
        return false;
      }
    }
    final kind = e['kind'], cat = e['cat'];
    return switch (filter) {
      'Agent messages' ||
      'Claude messages' => kind == 'message' || kind == 'final',
      'Shell commands' => ['bash', 'test', 'validate', 'build'].contains(cat),
      'File operations' => ['read', 'edit', 'search'].contains(cat),
      'Tests' => ['test', 'validate', 'build'].contains(cat),
      'Subagents' => kind == 'subagent' || text(e['parent']).isNotEmpty,
      'Problems' =>
        ['error', 'denied'].contains(result?['status'] ?? e['status']) ||
            [
              'failed',
              'command_error',
            ].contains(object(result?['outcome'] ?? e['outcome'])['status']),
      _ => true,
    };
  }

  @override
  void dispose() {
    generation++;
    subscription?.cancel();
    connection?.close();
    scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ordered = rows.values.toList()
      ..sort((a, b) => (a['seq'] as int).compareTo(b['seq'] as int));
    final agents = <String>{
      for (final e in ordered)
        if (text(e['parent']).isNotEmpty) text(e['parent']),
      for (final e in ordered)
        if (e['kind'] == 'subagent' && text(e['ref']).isNotEmpty)
          text(e['ref']),
    };
    final results = {
      for (final e in ordered)
        if (e['kind'] == 'result' && e['ref'] != null) e['ref']: e,
    };
    final shown = ordered
        .where((e) => visible(e, e['kind'] == 'tool' ? results[e['id']] : null))
        .toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        paragraph(
          reconnecting
              ? 'Log connection recovering; recorded events remain visible.'
              : 'Live execution log',
        ),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            for (final name in filters)
              ChoiceChip(
                label: Text(name),
                selected: filter == name,
                onSelected: (_) => setState(() => filter = name),
              ),
          ],
        ),
        DropdownButton<String>(
          isExpanded: true,
          value: agents.contains(agent) ? agent : '',
          items: [
            const DropdownMenuItem(value: '', child: Text('All subagents')),
            for (final id in agents)
              DropdownMenuItem(
                value: id,
                child: Text(id, overflow: TextOverflow.ellipsis),
              ),
          ],
          onChanged: (v) => setState(() => agent = v ?? ''),
        ),
        Row(
          children: [
            Expanded(
              child: Text(
                follow ? 'Following live events' : 'Following paused',
              ),
            ),
            TextButton(
              onPressed: () {
                setState(() => follow = !follow);
                followEnd();
              },
              child: Text(follow ? 'Pause following' : 'Resume following'),
            ),
          ],
        ),
        if (ordered.isNotEmpty)
          paragraph(
            'Loaded events #${ordered.first['seq']}–#${ordered.last['seq']} (${ordered.length} of the recorded events${complete && gapBefore == null ? '; all earlier events are loaded' : ''}).',
          ),
        if (error.isNotEmpty) paragraph(error),
        if (!complete || gapBefore != null)
          TextButton(
            onPressed: loading
                ? null
                : () {
                    setState(() => follow = false);
                    earlier();
                  },
            child: Text(
              loading ? 'Reading earlier events…' : 'Load earlier events',
            ),
          ),
        if (shown.isEmpty)
          paragraph(
            widget.query.isEmpty
                ? 'No matching events recorded.'
                : 'No matching lines in this evidence page.',
          ),
        SizedBox(
          height: 420,
          child: NotificationListener<ScrollNotification>(
            onNotification: (n) {
              if (n is UserScrollNotification &&
                  scroll.hasClients &&
                  scroll.position.maxScrollExtent - scroll.offset > 40 &&
                  follow) {
                setState(() => follow = false);
              }
              return false;
            },
            child: ListView.builder(
              key: const Key('live-log-list'),
              controller: scroll,
              itemCount: shown.length,
              itemBuilder: (context, index) {
                final e = shown[index],
                    result = e['kind'] == 'tool' ? results[e['id']] : null;
                final status = text(result?['status'], text(e['status']));
                return ExpansionTile(
                  key: PageStorageKey('log-${e['seq']}'),
                  title: Text(
                    '#${e['seq']} ${text(e['title'], text(e['kind']))}',
                  ),
                  subtitle: Text(
                    [
                      text(e['ts']),
                      text(e['target']),
                      status,
                    ].where((s) => s.isNotEmpty).join(' · '),
                  ),
                  children: [
                    Text(const JsonEncoder.withIndent('  ').convert(e)),
                    if (result != null)
                      Text(const JsonEncoder.withIndent('  ').convert(result)),
                    if (e['kind'] == 'result' || result != null)
                      TextButton(
                        onPressed: () =>
                            widget.onOutput((result ?? e)['seq'] as int),
                        child: const Text(
                          'Read complete tool output for this event',
                        ),
                      ),
                  ],
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}
