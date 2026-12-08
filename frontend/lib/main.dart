import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:get_it/get_it.dart';
import 'package:signals_flutter/signals_flutter.dart';

import 'data/bridge_api.dart';
import 'data/events.dart';
import 'data/events_stub.dart'
    if (dart.library.js_interop) 'data/events_web.dart';
import 'data/http_stub.dart' if (dart.library.js_interop) 'data/http_web.dart';
import 'data/models.dart';
import 'data/navigation.dart';
import 'data/project_selection.dart';
import 'state/diagnostics.dart';
import 'state/monitor_controller.dart';
import 'state/overview_model.dart' show formatLocal;
import 'ui/common.dart';
import 'ui/dashboard.dart';
import 'ui/details.dart';
import 'ui/header_extras.dart' show HeaderButtons;
import 'ui/owner_actions.dart'
    show ProposalDecisionPage, proposalAwaitingApproval;
import 'ui/settings.dart';
import 'ui/subscriptions.dart';
import 'ui/start_task.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  installDisplayDiagnostics();
  final services = GetIt.instance;
  final bound = requestBoundOverride();
  services.registerSingleton<BridgeApi>(
    BridgeApi(createDio(), mutationBound: bound ?? const Duration(seconds: 90)),
  );
  services.registerSingleton<BridgeEvents>(BrowserEvents());
  services.registerSingleton<MonitorController>(
    MonitorController(
      services<BridgeApi>(),
      services<BridgeEvents>(),
      readProject: savedProject,
      saveProject: saveProject,
    ),
  );
  runApp(BridgeApp(controller: services<MonitorController>()));
}

/// Closing any page pushed over the Overview (an approval or decision, the browser's back, a system back) is a
/// navigation back to state the owner may have just changed there.
class _ReturnObserver extends NavigatorObserver {
  _ReturnObserver(this.c);
  final MonitorController c;
  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) => c.returnedToRoute();
  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) => c.returnedToRoute();
}

class BridgeApp extends StatefulWidget {
  const BridgeApp({super.key, required this.controller, this.start = true});
  final MonitorController controller;
  final bool start;
  @override
  State<BridgeApp> createState() => _BridgeAppState();
}

class _BridgeAppState extends State<BridgeApp> with WidgetsBindingObserver {
  late final SemanticsHandle accessibility;
  int screen = 0;
  final visited = <int>{0};
  Timer? _warningTick;
  MonitorController get c => widget.controller;
  @override
  void initState() {
    super.initState();
    accessibility = SemanticsBinding.instance.ensureSemantics();
    WidgetsBinding.instance.addObserver(this);
    // Lets a background disconnect that has lasted 10 seconds show itself without another event.
    _warningTick = Timer.periodic(const Duration(seconds: 1), (_) => c.connectionWarning.evaluate());
    if (widget.start) unawaited(c.start());
  }

  // On web Flutter reports tab visibility as the app lifecycle: a resumed tab re-reads state it may have missed.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!widget.start) return;
    if (state == AppLifecycleState.resumed) {
      unawaited(c.returnedToForeground());
    } else {
      c.leftForeground();
    }
  }

  int subscriptionsRefresh = 0;

  void showScreen(int i) {
    FocusManager.instance.primaryFocus?.unfocus();
    // Returning to Events & subscriptions re-reads the Bridge's saved state.
    if (i == 4) subscriptionsRefresh++;
    final toOverview = i == 0 && screen != 0;
    setState(() {
      screen = i;
      visited.add(i);
    });
    // The Overview stays mounted while another page is shown, so returning to it must re-read durable state.
    // Navigating back is its own transition even if a tab resume was settled while another page was shown.
    if (toOverview && widget.start) {
      c.leftForeground();
      unawaited(c.returnedToForeground());
    }
  }

  Future<void> signOut() async {
    try {
      await c.api.logout();
      if (mounted) openBrowserLink('/monitor/login', sameTab: true);
    } catch (_) {
      if (mounted) c.notice.value = 'Sign-out could not be confirmed. Your session may still be active; retry when connected.';
    }
  }

  @override
  void dispose() {
    _warningTick?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    accessibility.dispose();
    unawaited(c.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    navigatorObservers: [_ReturnObserver(c)],
    title: 'AI Bridge Monitor',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      brightness: Brightness.dark,
      useMaterial3: true,
      fontFamily: 'BridgeSans',
      scaffoldBackgroundColor: const Color(0xff11171c),
      colorScheme: ColorScheme.fromSeed(
        seedColor: const Color(0xff78b7e5),
        brightness: Brightness.dark,
        surface: const Color(0xff182127),
      ),
      dividerColor: const Color(0xff34414b),
      inputDecorationTheme: const InputDecorationTheme(
        border: OutlineInputBorder(),
      ),
    ),
    home: Builder(
      builder: (context) => LayoutBuilder(
        builder: (context, box) {
          final wide = box.maxWidth >= 900;
          return Scaffold(
            appBar: AppBar(
              excludeHeaderSemantics: true,
              title: Row(
                children: [
                  // The product name; phones keep room for the project picker.
                  Text(
                    box.maxWidth >= 600 ? 'AI Bridge Monitor' : 'AI Bridge',
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(width: 20),
                  Flexible(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 320),
                      child: SignalBuilder(
                        builder: (context) {
                          final list = c.overview.value?.projects ?? [];
                          return DropdownButtonHideUnderline(
                            child: DropdownButton<String>(
                              key: const Key('project-selector'),
                              isExpanded: true,
                              value: c.selected.value,
                              hint: const Text('Connecting…'),
                              items: list
                                  .map(
                                    (p) => DropdownMenuItem(
                                      value: p.id,
                                      child: Text(
                                        p.name,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                  )
                                  .toList(),
                              onChanged: (id) {
                                FocusManager.instance.primaryFocus?.unfocus();
                                c.selectProject(id);
                              },
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                ],
              ),
              actions: [
                // Labelled buttons on wide screens, icons with badges on tablets; phones show them in the controls row.
                if (box.maxWidth >= 600) HeaderButtons(c: c, compact: !wide),
                SignalBuilder(
                  builder: (context) => c.overview.value?.readOnly == true
                      ? IconButton(
                          tooltip: 'Sign out',
                          onPressed: () => unawaited(signOut()),
                          icon: const Icon(Icons.logout),
                        )
                      : const SizedBox.shrink(),
                ),
                IconButton(
                  tooltip: 'Refresh current state',
                  onPressed: c.refreshAll,
                  icon: const Icon(Icons.refresh),
                ),
              ],
            ),
            body: Column(
              children: [
                SignalBuilder(
                  builder: (context) {
                    final value = c.notice.value,
                        connected = c.connected.value,
                        remote = c.overview.value?.readOnly == true,
                        // A background disconnect is not announced until it has lasted 10 seconds.
                        quiet =
                            !connected &&
                            !c.connectionWarning.warn.value &&
                            c.overview.value != null;
                    return value.isEmpty && (connected || quiet) && !remote
                        ? const SizedBox.shrink()
                        : Material(
                            color: const Color(0xff25323a),
                            child: Padding(
                              padding: const EdgeInsets.all(12),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      value.isNotEmpty
                                          ? value
                                          : remote
                                          ? c.overview.value?.owner == true
                                                ? c
                                                              .overview
                                                              .value
                                                              ?.canApprove ==
                                                          true
                                                      ? 'Signed in as owner. Your task, execution, automation and approval controls are available.'
                                                      : 'Signed in as owner; assignment approval is unavailable under this Bridge configuration.'
                                                : 'Signed in without owner approval capabilities. Sign in as owner to approve.'
                                          : c.overview.value == null
                                          ? 'Connecting to the Bridge…'
                                          : 'Disconnected. Showing the last recorded state; the existing connection will recover.',
                                    ),
                                  ),
                                  if (c.signInRequired.value)
                                    TextButton(
                                      onPressed: () =>
                                          openBrowserLink('/monitor/login'),
                                      child: const Text('Sign in (new tab)'),
                                    ),
                                ],
                              ),
                            ),
                          );
                  },
                ),
                _Freshness(c: c),
                Expanded(
                  child: Row(
                    children: [
                      SizedBox(
                        width: wide ? 160 : 0,
                        child: wide
                            ? NavigationRail(
                                extended: true,
                                minExtendedWidth: 160,
                                selectedIndex: screen,
                                onDestinationSelected: showScreen,
                                destinations: const [
                                  NavigationRailDestination(
                                    icon: Icon(Icons.home_outlined),
                                    label: Text('Overview'),
                                  ),
                                  NavigationRailDestination(
                                    icon: Icon(Icons.history),
                                    label: Text('History'),
                                  ),
                                  NavigationRailDestination(
                                    icon: Icon(Icons.tune),
                                    label: Text('Settings'),
                                  ),
                                  NavigationRailDestination(
                                    icon: Icon(Icons.description_outlined),
                                    label: Text('Details'),
                                  ),
                                  NavigationRailDestination(
                                    icon: Icon(Icons.notifications_outlined),
                                    label: Text('Events'),
                                  ),
                                ],
                              )
                            : null,
                      ),
                      Expanded(
                        child: SelectionArea(
                          child: Column(
                            children: [
                              _Controls(c: c, phone: box.maxWidth < 600),
                              Expanded(
                                child: IndexedStack(
                                  index: screen,
                                  children: [
                                    Dashboard(c: c),
                                    visited.contains(1)
                                        ? HistoryPage(c: c)
                                        : const SizedBox.shrink(),
                                    visited.contains(2)
                                        ? SettingsPage(c: c)
                                        : const SizedBox.shrink(),
                                    visited.contains(3)
                                        ? SignalBuilder(
                                            builder: (context) {
                                              final p = c.project,
                                                  e =
                                                      p?.active ??
                                                      p?.latestResult;
                                              final id =
                                                  c.inspectedExecutions[p
                                                      ?.id] ??
                                                  e?.id;
                                              return p == null || id == null
                                                  ? pageBody('no-details', [
                                                      paragraph(
                                                        'No execution is available.',
                                                      ),
                                                    ])
                                                  : _PinnedDetails(
                                                      key: ValueKey(
                                                        '${p.id}/$id',
                                                      ),
                                                      c: c,
                                                      project: p.id,
                                                      executionId: id,
                                                    );
                                            },
                                          )
                                        : const SizedBox.shrink(),
                                    visited.contains(4)
                                        ? SignalBuilder(
                                            builder: (context) {
                                              final o = c.overview.value;
                                              return SubscriptionsPage(
                                                api: c.api,
                                                project: c.selected.value,
                                                owner:
                                                    o != null &&
                                                    (!o.readOnly || o.owner),
                                                refresh: subscriptionsRefresh,
                                              );
                                            },
                                          )
                                        : const SizedBox.shrink(),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            bottomNavigationBar: wide
                ? null
                : NavigationBar(
                    selectedIndex: screen,
                    onDestinationSelected: showScreen,
                    destinations: const [
                      NavigationDestination(
                        icon: Icon(Icons.home_outlined),
                        label: 'Overview',
                      ),
                      NavigationDestination(
                        icon: Icon(Icons.history),
                        label: 'History',
                      ),
                      NavigationDestination(
                        icon: Icon(Icons.tune),
                        label: 'Settings',
                      ),
                      NavigationDestination(
                        icon: Icon(Icons.description_outlined),
                        label: 'Details',
                      ),
                      NavigationDestination(
                        icon: Icon(Icons.notifications_outlined),
                        label: 'Events',
                      ),
                    ],
                  ),
          );
        },
      ),
    ),
  );
}

class _Controls extends StatelessWidget {
  const _Controls({required this.c, this.phone = false});
  final MonitorController c;
  final bool phone;
  @override
  Widget build(BuildContext context) => SignalBuilder(
    builder: (context) {
      final o = c.overview.value, p = c.project;
      if (o == null || p == null) return const SizedBox(height: 8);
      final writable = c.connected.value && !c.busy.value;
      final current = c.automation.value;
      final state = current?.project == p.id ? current!.state : p.automation;
      // A proposal waiting for the owner gets the primary action; New Task then becomes secondary.
      final waiting = proposalAwaitingApproval(c);
      final VoidCallback? newTask = writable && o.allowLaunch && p.active == null
          ? () => Navigator.push(
              context,
              MaterialPageRoute<void>(
                builder: (_) => StartTaskPage(c: c, project: p),
              ),
            )
          : null;
      const newTaskLabel = Text('New Task…');
      return Padding(
        padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
        child: contentFrame(
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (waiting != null)
                FilledButton(
                  key: const Key('review-approve-next'),
                  onPressed: () => Navigator.push(
                    context,
                    MaterialPageRoute<void>(
                      builder: (_) => ProposalDecisionPage(
                        c: c,
                        assignment: waiting,
                        project: p.id,
                      ),
                    ),
                  ),
                  child: const Text('Review & approve next task'),
                ),
              Tooltip(
                message: 'Start a new task that you write yourself',
                child: waiting == null
                    ? FilledButton(
                        key: const Key('new-task'),
                        onPressed: newTask,
                        child: newTaskLabel,
                      )
                    : FilledButton.tonal(
                        key: const Key('new-task'),
                        onPressed: newTask,
                        child: newTaskLabel,
                      ),
              ),
              const SizedBox(
                height: 24,
                child: VerticalDivider(width: 24, thickness: 1),
              ),
              const Text(
                'Automation',
                style: TextStyle(
                  color: Color(0xffa7b5c0),
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
              if (state == 'enabled')
                TextButton(
                  onPressed: writable && o.canManageAutomation
                      ? () => automation(context, p, 'pause')
                      : null,
                  child: const Text('Pause Automation'),
                ),
              if (state != 'enabled')
                TextButton(
                  onPressed: writable && o.canManageAutomation
                      ? () => automation(context, p, 'resume')
                      : null,
                  child: const Text('Resume Automation'),
                ),
              if (state != 'stopped')
                TextButton(
                  onPressed: writable && o.canManageAutomation
                      ? () => automation(context, p, 'stop')
                      : null,
                  child: const Text('Stop Automation'),
                ),
              if (phone) HeaderButtons(c: c, compact: true),
            ],
          ),
          maxWidth: overviewMaxWidth,
        ),
      );
    },
  );
  Future<void> automation(
    BuildContext context,
    Project p,
    String action,
  ) async {
    await confirmAction(
      context,
      c,
      title: '${action[0].toUpperCase()}${action.substring(1)} Automation',
      explanation:
          'Project: ${p.name}\n${action == 'resume' ? 'Future eligible work may proceed. Cancelled work is never restarted by Resume.' : 'Future work is held. The active execution continues normally.'}',
      button: 'Confirm $action',
      action: () => c.mutate(
        'projects/${Uri.encodeComponent(p.id)}/automation',
        {'action': action, 'confirm': p.id},
        'automation',
        localOnly: false,
      ),
    );
  }
}

class _PinnedDetails extends StatefulWidget {
  const _PinnedDetails({
    super.key,
    required this.c,
    required this.project,
    required this.executionId,
  });
  final MonitorController c;
  final String project, executionId;
  @override
  State<_PinnedDetails> createState() => _PinnedDetailsState();
}

class _PinnedDetailsState extends State<_PinnedDetails> {
  late final String executionId = widget.executionId;
  @override
  void initState() {
    super.initState();
    widget.c.inspectedExecutions[widget.project] = executionId;
  }

  @override
  Widget build(BuildContext context) => DetailsPage(
    c: widget.c,
    project: widget.project,
    executionId: executionId,
  );
}

/// Always-visible freshness line: when state was last read, and whether it is live, polled or stale.
class _Freshness extends StatelessWidget {
  const _Freshness({required this.c});
  final MonitorController c;
  @override
  Widget build(BuildContext context) => SignalBuilder(
    builder: (context) {
      final at = c.lastRefresh.value, connected = c.connected.value;
      final live = c.live.value, bestEffort = c.bestEffortRead.value;
      final time = at == null ? 'not yet' : formatLocal(at);
      final warn = c.connectionWarning.warn.value;
      final (label, color) = !connected && warn
          ? (
              'Disconnected — showing the state last read $time. Retrying.',
              const Color(0xffff9a9a),
            )
          : bestEffort
          ? (
              'The Bridge was changing while this page read it; this snapshot may mix revisions and is being re-read. Last updated $time.',
              const Color(0xffe8c06a),
            )
          : !live && warn
          ? (
              'Live updates unavailable; checking periodically. Last updated $time.',
              const Color(0xffe8c06a),
            )
          : !connected || !live
          ? ('Last updated $time.', const Color(0xffa7b5c0))
          : (
              c.lastConfirmed.value == null
                  ? 'Live. Last updated $time.'
                  : 'Live. Last updated $time. Connection confirmed ${formatLocal(c.lastConfirmed.value!)}.',
              const Color(0xffa7b5c0),
            );
      return Padding(
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
        child: Align(
          alignment: Alignment.centerLeft,
          child: Text(
            label,
            key: const Key('freshness'),
            style: TextStyle(fontSize: 12, color: color),
          ),
        ),
      );
    },
  );
}
