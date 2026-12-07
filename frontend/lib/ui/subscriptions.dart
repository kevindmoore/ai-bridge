import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/bridge_api.dart';
import '../data/models.dart';
import '../data/navigation.dart';
import 'common.dart';

/// "Events & subscriptions": the owner's own view of who receives Bridge
/// events, and what happened to each event. Everything shown comes from the
/// Bridge (`/monitor/api/subscriptions`); nothing is guessed. A ChatGPT
/// subscription is managed by ChatGPT, so only the Bridge-side operations are
/// offered for it and the rest are explained, never faked.
class SubscriptionsPage extends StatefulWidget {
  const SubscriptionsPage({
    super.key,
    required this.api,
    required this.project,
    required this.owner,
    this.refresh = 0,
  });
  final BridgeApi api;

  /// The project selected in the Monitor: the default scope of every list and
  /// bulk action. Other projects are never included silently.
  final String? project;
  final bool owner;

  /// Changes whenever the owner navigates back to this page.
  final int refresh;
  @override
  State<SubscriptionsPage> createState() => _SubscriptionsPageState();
}

const _muted = Color(0xffa7b5c0);
const _allProjects = '*';

String when(dynamic v) {
  final s = text(v);
  if (s.isEmpty) return '—';
  final t = DateTime.tryParse(s);
  if (t == null) return s;
  final u = t.toUtc();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${u.year}-${two(u.month)}-${two(u.day)} ${two(u.hour)}:${two(u.minute)} UTC';
}

String stateLabel(String s) => switch (s) {
  'enabled' => 'Enabled',
  'disabled' => 'Disabled',
  'expired' => 'Expired',
  'disconnected' => 'Disconnected',
  _ => s,
};

class _SubscriptionsPageState extends State<SubscriptionsPage> {
  Json data = {};
  Json history = {};
  String? loadError;
  bool loading = true, busy = false;
  String? banner;
  bool bannerIsError = false;
  late String scope = widget.project ?? _allProjects;
  late String historyScope = widget.project ?? _allProjects;
  String deliveryFilter = '', search = '';
  bool showCleared = false;
  final selected = <String>{};

  @override
  void initState() {
    super.initState();
    reload();
  }

  @override
  void didUpdateWidget(SubscriptionsPage old) {
    super.didUpdateWidget(old);
    if (old.refresh != widget.refresh) reload();
    if (old.project != widget.project && widget.project != null) {
      scope = historyScope = widget.project!;
      selected.clear();
    }
  }

  List<Json> get all => objects(data['subscriptions']);
  List<Json> get visible => [
    for (final s in all)
      if (scope == _allProjects || s['project_id'] == scope) s,
  ];

  Future<void> reload() async {
    setState(() => loading = true);
    try {
      final q = StringBuffer('subscriptions/history?limit=200');
      if (historyScope != _allProjects) q.write('&project=$historyScope');
      if (deliveryFilter.isNotEmpty) q.write('&delivery=$deliveryFilter');
      if (showCleared) q.write('&include_cleared=1');
      final d = await widget.api.get('subscriptions');
      final h = await widget.api.get(q.toString());
      if (!mounted) return;
      setState(() {
        data = d;
        history = h;
        loadError = null;
        loading = false;
        final ids = {for (final s in all) text(s['id'])};
        selected.removeWhere((id) => !ids.contains(id));
      });
    } on BridgeFailure catch (e) {
      if (!mounted) return;
      setState(() {
        loadError = e.message;
        loading = false;
      });
    }
  }

  /// One action at a time: the controls stay disabled while it is pending,
  /// and the saved state is re-read afterwards whatever the outcome.
  Future<Json?> run(
    String progress,
    String done,
    Future<Json> Function() action,
  ) async {
    if (busy) return null;
    setState(() {
      busy = true;
      banner = progress;
      bannerIsError = false;
    });
    Json? result;
    try {
      result = await action();
      if (mounted) {
        setState(() {
          banner = done;
          bannerIsError = false;
        });
      }
    } on BridgeFailure catch (e) {
      if (mounted) {
        setState(() {
          banner = e.message;
          bannerIsError = true;
        });
      }
    }
    if (mounted) {
      setState(() => busy = false);
      await reload();
    }
    return result;
  }

  Future<Json> post(String path, Json body) =>
      widget.api.post('subscriptions/$path', body, 'subscriptions');

  bool get canAct => widget.owner && !busy;

  @override
  Widget build(BuildContext context) {
    final chatgpt = object(object(data['platform'])['chatgpt']);
    return pageBody('subscriptions', [
      section(
        'Events & subscriptions',
        [
          if (!widget.owner)
            paragraph(
              'Sign in as the owner to change subscriptions. You can read everything here.',
            ),
          if (banner != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Row(
                key: const ValueKey('subscription-banner'),
                children: [
                  if (busy)
                    const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  else
                    Icon(
                      bannerIsError ? Icons.error_outline : Icons.check_circle,
                      size: 18,
                      color: bannerIsError ? Colors.redAccent : Colors.green,
                    ),
                  const SizedBox(width: 8),
                  Expanded(child: Text(banner!)),
                ],
              ),
            ),
          if (loadError != null) paragraph('Could not read: $loadError'),
          if (loading && data.isEmpty)
            paragraph('Reading subscriptions…')
          else ...[
            _boundary(chatgpt),
            const SizedBox(height: 8),
            ..._subscriptions(),
            ..._history(),
          ],
        ],
        trailing: IconButton(
          tooltip: 'Refresh',
          onPressed: busy ? null : reload,
          icon: const Icon(Icons.refresh),
        ),
      ),
    ]);
  }

  Widget _boundary(Json chatgpt) => Card(
    margin: EdgeInsets.zero,
    child: ExpansionTile(
      key: const PageStorageKey('boundary'),
      title: const Text('What the Bridge can and cannot do'),
      subtitle: const Text(
        'ChatGPT subscriptions are managed by ChatGPT',
        style: TextStyle(color: _muted),
      ),
      childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      children: [
        paragraph(text(chatgpt['explanation'])),
        for (final step in (chatgpt['owner_flow'] as List? ?? const []))
          paragraph('• $step'),
        paragraph(
          'Bridge subscriptions (a webhook receiver you run) can be created, renamed, paused, redirected and deleted here.',
        ),
      ],
    ),
  );

  // ---- Subscriptions -------------------------------------------------------

  List<Widget> _subscriptions() {
    final list = visible;
    final projects = [
      for (final p in (data['projects'] as List? ?? const [])) '$p',
    ];
    final scopeName = scope == _allProjects ? 'all projects' : 'project $scope';
    final chosen = [
      for (final s in list)
        if (selected.contains(s['id'])) s,
    ];
    return [
      const SizedBox(height: 12),
      Row(
        children: [
          const Expanded(
            child: Text(
              'SUBSCRIPTIONS',
              style: TextStyle(fontWeight: FontWeight.w700, letterSpacing: 1),
            ),
          ),
          FilledButton.icon(
            key: const ValueKey('add-subscription'),
            onPressed: canAct ? addSubscription : null,
            icon: const Icon(Icons.add),
            label: const Text('Add'),
          ),
        ],
      ),
      const SizedBox(height: 8),
      Wrap(
        spacing: 12,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          DropdownButton<String>(
            key: const ValueKey('subscription-scope'),
            value: scope,
            items: [
              const DropdownMenuItem(
                value: _allProjects,
                child: Text('All projects'),
              ),
              for (final p in projects)
                DropdownMenuItem(value: p, child: Text(p)),
            ],
            onChanged: busy
                ? null
                : (v) => setState(() {
                    scope = v!;
                    selected.clear();
                  }),
          ),
          Text(
            'Showing ${list.length} in $scopeName',
            style: const TextStyle(color: _muted),
          ),
          OutlinedButton(
            key: const ValueKey('delete-selected'),
            onPressed: canAct && chosen.isNotEmpty
                ? () => deleteMany(chosen, 'selected')
                : null,
            child: Text('Delete selected (${chosen.length})'),
          ),
          OutlinedButton(
            key: const ValueKey('delete-all'),
            onPressed: canAct && list.isNotEmpty
                ? () => deleteMany(
                    list,
                    scope == _allProjects ? 'all' : 'project',
                  )
                : null,
            child: Text(
              scope == _allProjects
                  ? 'Delete all (${list.length})…'
                  : 'Delete all in $scope (${list.length})…',
            ),
          ),
        ],
      ),
      const SizedBox(height: 8),
      if (list.isEmpty)
        paragraph(
          all.isEmpty
              ? 'The Bridge knows of no subscriptions. A ChatGPT subscription appears here after ChatGPT subscribes.'
              : 'No subscriptions in $scopeName.',
        ),
      for (final s in list) _card(s),
    ];
  }

  Widget _chip(String label, {Color? color}) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
    decoration: BoxDecoration(
      border: Border.all(color: color ?? _muted),
      borderRadius: BorderRadius.circular(10),
    ),
    child: Text(label, style: TextStyle(fontSize: 12, color: color ?? _muted)),
  );

  /// How each routing fact is known, kept apart: a callback address ChatGPT registered, a chat or task the owner typed
  /// (descriptive only), verified metadata (none is available), endpoint acceptance, and unknown receipt and push.
  Widget _routing(Json s) {
    final r = object(s['routing']);
    if (r.isEmpty) return const SizedBox.shrink();
    final id = text(s['id']);
    final callback = object(r['callback_endpoint']);
    final entered = object(r['owner_entered_reference']);
    final accepted = object(r['endpoint_acceptance']);
    final rebind = object(r['rebind']);
    Widget line(String label, String value) => Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Text('$label: $value', style: const TextStyle(fontSize: 12.5)),
    );
    return ExpansionTile(
      key: PageStorageKey('routing-$id'),
      tilePadding: EdgeInsets.zero,
      title: const Text('Routing and provenance', style: TextStyle(fontSize: 13)),
      childrenPadding: const EdgeInsets.only(bottom: 8),
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      children: [
        line(
          'Callback endpoint',
          '${text(callback['host'])} (fingerprint ${text(callback['fingerprint'])}), ${text(callback['provenance']).replaceAll('_', ' ')}',
        ),
        line(
          'Chat or task you entered',
          entered['present'] == true
              ? '${text(entered['task_id']).isEmpty ? '' : 'task ${text(entered['task_id'])} '}${text(entered['conversation_id']).isEmpty ? '' : 'chat ${text(entered['conversation_id'])} '}(descriptive, not verified${text(entered['entered_at']).isEmpty ? '' : ', entered ${text(entered['entered_at'])}'})'
              : 'none entered',
        ),
        line('Verified task or chat metadata', 'not available: ${text(object(r['verified_task_metadata'])['note'])}'),
        line(
          'Endpoint acceptance',
          '${text(accepted['state']).replaceAll('_', ' ')}${text(accepted['at']).isEmpty ? '' : ' at ${text(accepted['at'])}'} (not receipt by a chat)',
        ),
        line('Chat receipt / push delivery', 'unknown / unknown'),
        if (rebind['supported'] != true)
          line('Changing the destination', text(rebind['reason'])),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            key: ValueKey('copy-routing-$id'),
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: text(r['diagnostic'])));
              if (!mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('Routing diagnostic copied')),
              );
            },
            icon: const Icon(Icons.copy, size: 16),
            label: const Text('Copy routing diagnostic'),
          ),
        ),
      ],
    );
  }

  Widget _card(Json s) {
    final id = text(s['id']);
    final d = object(s['destination']);
    final caps = object(s['capabilities']);
    final last = object(s['last_delivery']);
    final bridge = s['managed_by'] == 'bridge';
    final state = text(s['state']);
    final dups = objects(s['duplicates']);
    final chatUrl = text(d['open_chat_url']);
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Card(
        key: ValueKey('subscription-$id'),
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(8, 8, 8, 4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Checkbox(
                    key: ValueKey('select-$id'),
                    value: selected.contains(id),
                    onChanged: busy
                        ? null
                        : (v) => setState(
                            () => v == true
                                ? selected.add(id)
                                : selected.remove(id),
                          ),
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          text(s['name']),
                          style: const TextStyle(
                            fontWeight: FontWeight.w600,
                            fontSize: 15,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          children: [
                            _chip(
                              stateLabel(state),
                              color: switch (state) {
                                'enabled' => Colors.green,
                                'disconnected' => Colors.redAccent,
                                _ => Colors.amber,
                              },
                            ),
                            _chip(
                              bridge
                                  ? 'Managed by Bridge'
                                  : 'Managed by ChatGPT',
                            ),
                            _chip(text(s['project_id'])),
                            for (final e in (s['events'] as List? ?? const []))
                              _chip('$e'),
                            if (dups.isNotEmpty)
                              _chip(
                                s['duplicate_kind'] == 'same_destination'
                                    ? 'Duplicate destination'
                                    : 'Same project and events as another',
                                color: Colors.amber,
                              ),
                            if (s['reappeared_after_removal'] == true)
                              _chip(
                                'Subscribed again after you removed it',
                                color: Colors.amber,
                              ),
                          ],
                        ),
                        if (text(s['state_reason']).isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 6),
                            child: Text(
                              text(s['state_reason']),
                              style: const TextStyle(color: _muted),
                            ),
                          ),
                        const SizedBox(height: 6),
                        Text(
                          text(d['conversation_name']).isEmpty
                              ? 'Chat: unknown to the Bridge'
                              : 'Chat: ${text(d['conversation_name'])}',
                        ),
                        Text(switch (text(d['status'])) {
                          'verified' => 'Destination verified by the Bridge',
                          'owner_entered' =>
                            'Chat entered by you, not verified',
                          _ => 'Destination unknown',
                        }, style: const TextStyle(color: _muted, fontSize: 12)),
                        if (chatUrl.isNotEmpty)
                          TextButton.icon(
                            key: ValueKey('open-chat-$id'),
                            onPressed: () => openBrowserLink(chatUrl),
                            icon: const Icon(Icons.open_in_new, size: 16),
                            label: const Text('Open chat'),
                          ),
                        _routing(s),
                        const SizedBox(height: 4),
                        Text(
                          last.isEmpty
                              ? 'No delivery recorded'
                              : 'Last delivery ${when(last['at'])}: ${text(last['outcome'])}'
                                    '${text(last['reason']).isEmpty ? '' : ' — ${text(last['reason'])}'}',
                          key: ValueKey('last-delivery-$id'),
                          style: TextStyle(
                            color: text(last['outcome']) == 'failed'
                                ? Colors.redAccent
                                : _muted,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              Wrap(
                spacing: 4,
                children: [
                  TextButton(
                    key: ValueKey('rename-$id'),
                    onPressed: canAct ? () => rename(s) : null,
                    child: const Text('Rename'),
                  ),
                  if (state != 'disconnected')
                    TextButton(
                      key: ValueKey('toggle-$id'),
                      onPressed: canAct
                          ? () => run(
                              state == 'disabled' ? 'Enabling…' : 'Disabling…',
                              state == 'disabled' ? 'Enabled.' : 'Disabled.',
                              () => post('enabled', {
                                'id': id,
                                'enabled': state == 'disabled',
                                'revision': s['revision'],
                              }),
                            )
                          : null,
                      child: Text(state == 'disabled' ? 'Enable' : 'Disable'),
                    ),
                  TextButton(
                    key: ValueKey('destination-$id'),
                    onPressed: canAct ? () => changeDestination(s, caps) : null,
                    child: Text(
                      bridge ? 'Change destination' : 'Chat reference…',
                    ),
                  ),
                  TextButton(
                    key: ValueKey('delete-$id'),
                    onPressed: canAct
                        ? () => deleteMany([s], 'selected')
                        : null,
                    child: const Text('Delete'),
                  ),
                ],
              ),
              ExpansionTile(
                key: PageStorageKey('details-$id'),
                tilePadding: const EdgeInsets.symmetric(horizontal: 8),
                title: const Text(
                  'Technical details',
                  style: TextStyle(fontSize: 13, color: _muted),
                ),
                childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                expandedCrossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _kv('Subscription ID', id),
                  _kv('Conversation ID', text(d['conversation_id'], 'unknown')),
                  _kv('Receiver host', text(d['host'])),
                  _kv('Receiver fingerprint', text(d['fingerprint'])),
                  _kv('Created', when(s['created_at'])),
                  _kv('Last refreshed', when(s['refreshed_at'])),
                  _kv(
                    'Expires',
                    s['expires_at'] == null ? 'never' : when(s['expires_at']),
                  ),
                  _kv('Verified', when(s['verified_at'])),
                  _kv(
                    'Deliveries',
                    objectsCounts(object(s['delivery_counts'])),
                  ),
                  if (dups.isNotEmpty)
                    _kv(
                      'Overlaps with',
                      dups.map((d) => '${d['id']} (${d['kind']})').join(', '),
                    ),
                  paragraph(text(caps['platform_note'])),
                  if (text(caps['change_destination_reason']).isNotEmpty)
                    paragraph(text(caps['change_destination_reason'])),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  static String objectsCounts(Json c) =>
      'delivered ${c['delivered'] ?? 0} · failed ${c['failed'] ?? 0} · pending ${c['pending'] ?? 0} · not sent ${c['not_sent'] ?? 0}';

  Widget _kv(String k, String v) => Padding(
    padding: const EdgeInsets.only(bottom: 4),
    // Not SelectableText: its inner scrollable would read an expansion tile's stored bool as an offset.
    child: Text.rich(
      TextSpan(
        children: [
          TextSpan(
            text: '$k: ',
            style: const TextStyle(color: _muted),
          ),
          TextSpan(text: v),
        ],
      ),
    ),
  );

  // ---- Actions -----------------------------------------------------------------

  Future<String?> _ask(
    String title,
    List<(String, String, String)> fields, {
    String? note,
    required String button,
  }) => showDialog<String>(
    context: context,
    builder: (context) =>
        _FieldsDialog(title: title, fields: fields, note: note, button: button),
  );

  Future<void> rename(Json s) async {
    final r = await _ask(
      'Rename subscription',
      [('name', 'Name', text(s['name']))],
      note: s['managed_by'] == 'bridge' ? null : 'This names it in the Bridge only. ChatGPT’s own task name is unchanged.',
      button: 'Rename',
    );
    if (r == null) return;
    await run(
      'Renaming…',
      'Renamed.',
      () =>
          post('rename', {'id': s['id'], 'name': r, 'revision': s['revision']}),
    );
  }

  Future<void> changeDestination(Json s, Json caps) async {
    final d = object(s['destination']);
    if (s['managed_by'] == 'bridge') {
      final r = await _ask(
        'Change destination',
        [('url', 'Receiver address (https)', '')],
        note: 'The Bridge sends a signed challenge to the new address first. If it does not answer, nothing changes.',
        button: 'Verify and change',
      );
      if (r == null) return;
      await run(
        'Verifying the new receiver…',
        'Destination changed and verified.',
        () => post('destination', {
          'id': s['id'],
          'url': r,
          'revision': s['revision'],
        }),
      );
      return;
    }
    final r = await _ask(
      'Chat reference',
      [
        ('conversation_name', 'Chat name', text(d['conversation_name'])),
        (
          'conversation_url',
          'Chat address (chatgpt.com/c/…)',
          text(d['conversation_url']),
        ),
        ('task_id', 'ChatGPT task ID (optional)', text(object(object(s['routing'])['owner_entered_reference'])['task_id'])),
      ],
      note:
          '${text(caps['change_destination_reason'])} What you enter here only describes where you believe events arrive. The Bridge cannot verify it, and it does not change where ChatGPT sends events. Leave both empty to clear it.',
      button: 'Save description',
    );
    if (r == null) return;
    final parts = r.split('\u0001');
    await run(
      'Saving…',
      'Chat reference saved (not verified).',
      () => post('conversation', {
        'id': s['id'],
        'conversation_name': parts[0],
        'conversation_url': parts[1],
        'task_id': parts.length > 2 ? parts[2] : '',
        'revision': s['revision'],
      }),
    );
  }

  Future<void> addSubscription() async {
    final projects = [
      for (final p in (data['projects'] as List? ?? const [])) '$p',
    ];
    final flow = [
      for (final x
          in (object(object(data['platform'])['chatgpt'])['owner_flow']
                  as List? ??
              const []))
        '$x',
    ];
    final body = await showDialog<Json>(
      context: context,
      builder: (context) => _AddDialog(
        projects: projects,
        initialProject: scope != _allProjects
            ? scope
            : (projects.firstOrNull ?? ''),
        chatgptHint: flow.isEmpty ? '' : flow.first,
      ),
    );
    if (body == null) return;
    final r = await run(
      'Verifying the receiver…',
      'Subscription created.',
      () => post('create', body),
    );
    final secret = text(r?['signing_secret']);
    if (secret.isNotEmpty && mounted) {
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Signing secret'),
          content: SelectableText(
            'Copy this into your receiver now. The Bridge will not show it again.\n\n$secret',
            key: const ValueKey('signing-secret'),
          ),
          actions: [
            FilledButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('I have copied it'),
            ),
          ],
        ),
      );
    }
  }

  Future<void> deleteMany(List<Json> targets, String kind) async {
    final project = kind == 'project' ? scope : null;
    final chatgptCount = targets
        .where((t) => t['managed_by'] != 'bridge')
        .length;
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        key: const ValueKey('delete-confirmation'),
        title: Text(
          'Delete ${targets.length} subscription${targets.length == 1 ? '' : 's'}?',
        ),
        content: SizedBox(
          width: 460,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                paragraph(switch (kind) {
                  'project' => 'Every subscription in project $scope:',
                  'all' => 'Every subscription in ALL projects:',
                  _ => 'The subscriptions you selected:',
                }),
                for (final t in targets)
                  Text(
                    '• ${t['name']} — ${t['project_id']} — ${t['managed_by'] == 'bridge' ? 'Bridge' : 'ChatGPT'} (${t['id']})',
                  ),
                if (chatgptCount > 0)
                  paragraph(
                    '\n$chatgptCount managed by ChatGPT: deleting removes only the Bridge’s record and stops delivery now. The ChatGPT task still exists and may subscribe again on its next refresh. Delete the task in ChatGPT to end it for good.',
                  ),
                paragraph(
                  '\nDelivery history, reviews and execution evidence are kept.',
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const ValueKey('dialog-confirm'),
            onPressed: () => Navigator.pop(context, true),
            child: Text('Delete ${targets.length}'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final r = await run(
      'Deleting ${targets.length}…',
      'Deleted.',
      () => post('delete', {
        'targets': [
          for (final t in targets) {'id': t['id'], 'revision': t['revision']},
        ],
        'scope': {'kind': kind, 'project': ?project},
        'confirm': 'delete ${targets.length}',
      }),
    );
    if (r == null || !mounted) return;
    final failed = objects(r['results']).where((x) => x['ok'] != true).toList();
    setState(() {
      selected.clear();
      banner = failed.isEmpty
          ? 'Deleted ${r['removed']}.'
          : 'Deleted ${r['removed']}; ${failed.length} not deleted: ${failed.map((f) => '${f['id']}: ${f['error']}').join('; ')}';
      bannerIsError = failed.isNotEmpty;
    });
  }

  // ---- Event history -------------------------------------------------------------

  List<Widget> _history() {
    final projects = [
      for (final p in (data['projects'] as List? ?? const [])) '$p',
    ];
    final events = [
      for (final e in objects(history['events']))
        if (search.isEmpty ||
            text(e['execution_id']).contains(search) ||
            text(e['event_id']).contains(search))
          e,
    ];
    return [
      const SizedBox(height: 24),
      const Text(
        'EVENT HISTORY',
        style: TextStyle(fontWeight: FontWeight.w700, letterSpacing: 1),
      ),
      const SizedBox(height: 8),
      Wrap(
        spacing: 12,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          DropdownButton<String>(
            key: const ValueKey('history-scope'),
            value: historyScope,
            items: [
              const DropdownMenuItem(
                value: _allProjects,
                child: Text('All projects'),
              ),
              for (final p in projects)
                DropdownMenuItem(value: p, child: Text(p)),
            ],
            onChanged: busy
                ? null
                : (v) {
                    historyScope = v!;
                    reload();
                  },
          ),
          DropdownButton<String>(
            key: const ValueKey('history-delivery'),
            value: deliveryFilter,
            items: const [
              DropdownMenuItem(value: '', child: Text('Any delivery')),
              DropdownMenuItem(value: 'delivered', child: Text('Delivered')),
              DropdownMenuItem(value: 'failed', child: Text('Failed')),
              DropdownMenuItem(value: 'pending', child: Text('Pending')),
              DropdownMenuItem(value: 'not_sent', child: Text('Not sent')),
            ],
            onChanged: busy
                ? null
                : (v) {
                    deliveryFilter = v!;
                    reload();
                  },
          ),
          SizedBox(
            width: 220,
            child: TextField(
              key: const ValueKey('history-search'),
              decoration: const InputDecoration(
                isDense: true,
                labelText: 'Execution or event ID',
              ),
              onChanged: (v) => setState(() => search = v.trim()),
            ),
          ),
          FilterChip(
            key: const ValueKey('show-cleared'),
            label: const Text('Show cleared'),
            selected: showCleared,
            onSelected: busy
                ? null
                : (v) {
                    showCleared = v;
                    reload();
                  },
          ),
          OutlinedButton(
            key: const ValueKey('clear-history'),
            onPressed: canAct ? clearHistory : null,
            child: const Text('Clear delivery history…'),
          ),
        ],
      ),
      const SizedBox(height: 8),
      if (events.isEmpty) paragraph('No events to show.'),
      for (final e in events) _event(e),
    ];
  }

  Future<void> clearHistory() async {
    final scopeName = historyScope == _allProjects
        ? 'all projects'
        : historyScope;
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        key: const ValueKey('clear-confirmation'),
        title: const Text('Clear delivery history?'),
        content: Text(
          'This hides the event list for $scopeName from this screen. It does not delete subscriptions, delivery records, execution evidence, reviews or the protection against duplicate successors. “Show cleared” brings it back.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const ValueKey('dialog-confirm'),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Hide history'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await run(
      'Clearing the display…',
      'History hidden. Nothing was deleted.',
      () => post('clear-history', {
        'project': historyScope == _allProjects ? null : historyScope,
        'confirm': 'clear-history',
      }),
    );
  }

  Widget _stage(String label, String value, {Color? color}) =>
      _chip('$label: $value', color: color);

  Widget _event(Json e) {
    final st = object(e['stages']);
    final delivery = object(st['event_delivery']);
    final deliveries = objects(e['deliveries']);
    final attempts = deliveries.fold<int>(
      0,
      (n, d) => n + ((d['attempts'] as num?)?.toInt() ?? 0),
    );
    final ds = text(delivery['state']);
    final review = text(object(st['review'])['state']);
    final assignment = text(object(st['next_assignment'])['state']);
    final successor = text(object(st['successor'])['state']);
    final report = text(object(st['owner_report'])['state']);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Card(
        key: ValueKey('event-${e['event_id']}'),
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${e['project_id']} · ${e['execution_id']}${e['kind'] == 'continuation' ? ' · continuation event' : ''}',
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              Text(
                'Completed ${when(e['completed_at'])} · published ${when(e['published_at'])} · $attempts attempt${attempts == 1 ? '' : 's'}'
                '${e['cleared'] == true ? ' · cleared' : ''}',
                style: const TextStyle(color: _muted, fontSize: 12),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  _stage('Event delivery', switch (ds) {
                    'delivered' => 'endpoint accepted',
                    'not_sent' => 'not sent',
                    'none' => 'no subscriber',
                    _ => ds,
                  }, color: ds == 'failed' ? Colors.redAccent : null),
                  _stage('Chat receipt / push', 'unknown'),
                  _stage('Independent review', review.replaceAll('_', ' ')),
                  _stage('Saved next assignment', switch (assignment) {
                    'saved' => 'saved',
                    'successor_without_saved_plan' => 'not recorded',
                    _ => 'none recorded',
                  }),
                  _stage(
                    'Successor',
                    successor == 'launched' ? 'launched' : 'none',
                  ),
                  _stage(
                    'Owner report',
                    report == 'recorded' ? 'recorded by ChatGPT' : 'none',
                  ),
                ],
              ),
              ExpansionTile(
                key: PageStorageKey('event-${e['event_id']}'),
                tilePadding: EdgeInsets.zero,
                title: const Text(
                  'Details',
                  style: TextStyle(fontSize: 13, color: _muted),
                ),
                childrenPadding: const EdgeInsets.only(bottom: 12),
                expandedCrossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const SizedBox(height: 8),
                  paragraph(text(delivery['detail'])),
                  for (final d in deliveries)
                    _kv(
                      '${d['subscription_name'] ?? d['subscription_id']}',
                      '${d['state']} · ${d['attempts']} attempt(s)'
                          '${d['http_status'] == null ? '' : ' · HTTP ${d['http_status']}'}'
                          '${text(d['reason']).isEmpty ? '' : ' · ${d['reason']}'}'
                          '${d['delivered_at'] == null ? '' : ' · delivered ${when(d['delivered_at'])}'}',
                    ),
                  ExpansionTile(
                    key: PageStorageKey('event-tech-${e['event_id']}'),
                    tilePadding: EdgeInsets.zero,
                    title: const Text(
                      'Technical details',
                      style: TextStyle(fontSize: 13, color: _muted),
                    ),
                    expandedCrossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _kv('Event ID', text(e['event_id'])),
                      _kv('Event type', '${e['event_type']} (${e['kind']})'),
                      _kv('Execution', text(e['execution_id'])),
                      _kv(
                        'Successor',
                        text(object(st['successor'])['execution_id'], 'none'),
                      ),
                      paragraph(
                        text(object(st['conversation_receipt'])['detail']),
                      ),
                      paragraph(text(object(st['owner_report'])['detail'])),
                    ],
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Owns its text controllers, so they outlive the dialog's closing animation.
class _FieldsDialog extends StatefulWidget {
  const _FieldsDialog({
    required this.title,
    required this.fields,
    required this.button,
    this.note,
  });
  final String title, button;
  final String? note;
  final List<(String, String, String)> fields;
  @override
  State<_FieldsDialog> createState() => _FieldsDialogState();
}

class _FieldsDialogState extends State<_FieldsDialog> {
  late final controllers = [
    for (final f in widget.fields) TextEditingController(text: f.$3),
  ];
  @override
  void dispose() {
    for (final c in controllers) {
      c.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: SizedBox(
      width: 420,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (widget.note != null) paragraph(widget.note!),
            for (var i = 0; i < widget.fields.length; i++)
              TextField(
                key: ValueKey('field-${widget.fields[i].$1}'),
                controller: controllers[i],
                decoration: InputDecoration(labelText: widget.fields[i].$2),
              ),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        key: const ValueKey('dialog-confirm'),
        onPressed: () => Navigator.pop(
          context,
          controllers.map((c) => c.text).join('\u0001'),
        ),
        child: Text(widget.button),
      ),
    ],
  );
}

class _AddDialog extends StatefulWidget {
  const _AddDialog({
    required this.projects,
    required this.initialProject,
    required this.chatgptHint,
  });
  final List<String> projects;
  final String initialProject, chatgptHint;
  @override
  State<_AddDialog> createState() => _AddDialogState();
}

class _AddDialogState extends State<_AddDialog> {
  late String project = widget.initialProject;
  late final name = TextEditingController(text: 'Webhook · $project');
  final url = TextEditingController();
  @override
  void dispose() {
    name.dispose();
    url.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Add a subscription'),
    content: SizedBox(
      width: 460,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'To ChatGPT',
              style: TextStyle(fontWeight: FontWeight.w600),
            ),
            paragraph(
              'The Bridge cannot create a ChatGPT subscription. ChatGPT creates it. ${widget.chatgptHint}',
            ),
            const Divider(),
            const Text(
              'To a webhook receiver you run (managed by the Bridge)',
              style: TextStyle(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 6),
            TextField(
              key: const ValueKey('field-name'),
              controller: name,
              decoration: const InputDecoration(labelText: 'Name'),
            ),
            DropdownButtonFormField<String>(
              key: const ValueKey('field-project'),
              initialValue: project.isEmpty ? null : project,
              decoration: const InputDecoration(labelText: 'Project'),
              items: [
                for (final p in widget.projects)
                  DropdownMenuItem(value: p, child: Text(p)),
              ],
              onChanged: (v) => setState(() => project = v ?? project),
            ),
            paragraph('\nEvent: execution.completed'),
            TextField(
              key: const ValueKey('field-url'),
              controller: url,
              decoration: const InputDecoration(
                labelText: 'Receiver address (https)',
              ),
            ),
            paragraph(
              '\nThe address must answer a signed challenge before anything is saved. The signing secret is shown once.',
            ),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        key: const ValueKey('dialog-confirm'),
        onPressed: () => Navigator.pop(context, {
          'name': name.text,
          'project': project,
          'events': ['execution.completed'],
          'url': url.text,
        }),
        child: const Text('Verify and create'),
      ),
    ],
  );
}
