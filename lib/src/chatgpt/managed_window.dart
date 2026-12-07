import 'dart:convert';
import 'dart:io';

/// One Chrome window as the bridge sees it. Tab URLs are read only for the
/// Bridge's own window; a user window exposes its id, order, state and
/// selected tab id (for restoring focus), never its pages.
class ChromeWindow {
  ChromeWindow({
    required this.id,
    required this.name,
    required this.index,
    required this.minimized,
    this.activeTabId,
    this.tabs = const [],
    this.bounds,
  });
  final int id;

  /// Chrome's "given name" (Window ▸ Name Window…); the bridge names its
  /// window [ManagedWindow.windowName].
  final String name;

  /// 1 = Chrome's front window.
  final int index;
  final bool minimized;
  final int? activeTabId;

  /// (tab id, URL), only for the Bridge window.
  final List<(int, String)> tabs;

  /// x, y, width, height in screen points (top-left origin): how the
  /// accessibility helper finds exactly this window (not page content).
  final List<num>? bounds;
}

/// Chrome's supported scripting interface (Apple Events), addressed by
/// process id. Never runs page JavaScript; never touches a tab of a window
/// the bridge does not own except to restore which window is in front.
abstract class ChromeWindows {
  /// Every window (null when Chrome cannot be scripted). URLs only for
  /// windows named [ownedName].
  Future<List<ChromeWindow>?> list(int pid, String ownedName);

  /// A new normal window (the user's profile and sign-in) named [name]
  /// showing [url]; null when it could not be created.
  Future<ChromeWindow?> create(int pid, String url, String name);

  /// Loads [url] in a tab of the Bridge window.
  Future<bool> navigate(int pid, int windowId, int tabId, String url);
  Future<bool> rename(int pid, int windowId, String name);

  /// Un-minimizes the Bridge window and selects [tabId] in it. Raising it
  /// is done by the accessibility helper (`raise`), because Chrome's
  /// scripting `index` is unreliable with several windows and displays.
  Future<bool> front(int pid, int windowId, int tabId);

  /// Puts a window back in front through scripting (a fallback when its
  /// frame is unknown).
  Future<bool> raise(int pid, int windowId);

  /// Sets the frame (x, y, width, height) of the Bridge window only: the
  /// helper targets it by frame, which must not be shared with any of the
  /// user's windows.
  Future<bool> setBounds(int pid, int windowId, List<num> bounds);
}

class JxaChromeWindows implements ChromeWindows {
  Future<String?> _run(int pid, String body, List<String> args) async {
    final r = await Process.run('/usr/bin/osascript', [
      '-l',
      'JavaScript',
      '-e',
      'function run(argv) { const c = Application(Number(argv[0])); $body }',
      '$pid',
      ...args,
    ]);
    return r.exitCode == 0 ? '${r.stdout}'.trim() : null;
  }

  @override
  Future<List<ChromeWindow>?> list(int pid, String ownedName) async {
    final out = await _run(
      pid,
      r'''
      const ws = c.windows();
      const rows = [];
      for (let i = 0; i < ws.length; i++) {
        const w = ws[i];
        let name = ''; try { name = w.givenName() || ''; } catch (e) {}
        let mini = false; try { mini = w.minimized(); } catch (e) {}
        let mode = 'normal'; try { mode = w.mode(); } catch (e) {}
        if (mode !== 'normal') continue;
        const row = {id: Number(w.id()), name: name, index: i + 1, minimized: mini,
          active: Number(w.activeTab().id())};
        const b = w.bounds(); row.bounds = [b.x, b.y, b.width, b.height];
        if (name === argv[1]) {
          row.tabs = w.tabs().map(t => [Number(t.id()), t.url()]);
        }
        rows.push(row);
      }
      return JSON.stringify(rows);''',
      [ownedName],
    );
    if (out == null) return null;
    try {
      return [
        for (final r in (jsonDecode(out) as List).cast<Map>())
          ChromeWindow(
            id: r['id'] as int,
            name: '${r['name']}',
            index: r['index'] as int,
            minimized: r['minimized'] == true,
            activeTabId: r['active'] as int?,
            tabs: [
              for (final t in (r['tabs'] as List?) ?? const [])
                ((t as List)[0] as int, '${t[1]}'),
            ],
            bounds: (r['bounds'] as List?)?.cast<num>(),
          ),
      ];
    } on FormatException {
      return null;
    }
  }

  @override
  Future<ChromeWindow?> create(int pid, String url, String name) async {
    final out = await _run(
      pid,
      r'''
      const w = c.Window().make();
      try { w.givenName = argv[2]; } catch (e) {}
      w.activeTab.url = argv[1];
      return String(w.id()) + ':' + String(w.activeTab().id());''',
      [url, name],
    );
    final parts = out?.split(':');
    if (parts == null || parts.length != 2) return null;
    return ChromeWindow(
      id: int.parse(parts[0]),
      name: name,
      index: 1,
      minimized: false,
      activeTabId: int.parse(parts[1]),
      tabs: [(int.parse(parts[1]), url)],
    );
  }

  @override
  Future<bool> navigate(int pid, int windowId, int tabId, String url) async =>
      await _run(
        pid,
        r'''
      const w = c.windows.byId(Number(argv[1]));
      const t = w.tabs.byId(Number(argv[2]));
      t.url = argv[3];
      return 'ok';''',
        ['$windowId', '$tabId', url],
      ) ==
      'ok';

  @override
  Future<bool> rename(int pid, int windowId, String name) async =>
      await _run(
        pid,
        r'''
      c.windows.byId(Number(argv[1])).givenName = argv[2];
      return 'ok';''',
        ['$windowId', name],
      ) ==
      'ok';

  @override
  Future<bool> front(int pid, int windowId, int tabId) async =>
      await _run(
        pid,
        r'''
      const w = c.windows.byId(Number(argv[1]));
      try { if (w.minimized()) w.minimized = false; } catch (e) {}
      const tabs = w.tabs();
      for (let i = 0; i < tabs.length; i++) {
        if (String(tabs[i].id()) === argv[2]) w.activeTabIndex = i + 1;
      }
      return 'ok';''',
        ['$windowId', '$tabId'],
      ) ==
      'ok';

  @override
  Future<bool> raise(int pid, int windowId) async =>
      await _run(
        pid,
        r'''
      c.windows.byId(Number(argv[1])).index = 1;
      return 'ok';''',
        ['$windowId'],
      ) ==
      'ok';

  @override
  Future<bool> setBounds(int pid, int windowId, List<num> bounds) async =>
      await _run(
        pid,
        r'''
      const b = argv.slice(2).map(Number);
      c.windows.byId(Number(argv[1])).bounds = {x: b[0], y: b[1], width: b[2], height: b[3]};
      return 'ok';''',
        ['$windowId', for (final n in bounds) '${n.round()}'],
      ) ==
      'ok';
}

/// Where the Bridge-managed conversation is, and how it was found.
class ManagedTarget {
  ManagedTarget({required this.window, required this.tabId, required this.how});
  final ChromeWindow window;
  final int tabId;

  /// reused, adopted, navigated or created.
  final String how;
}

/// The Bridge's own Chrome window for the configured conversation, so a
/// handoff never depends on, navigates or types into the user's tabs.
///
/// Ownership is twofold and durable: Chrome's window name ("Claude Code
/// Bridge", kept across Chrome restarts with session restore) and the
/// record in `chatgpt_handoff/managed_window.json` (window, tab, Chrome
/// pid, URL). A named window is reused; its tab is pointed at a changed
/// configured URL only when it still shows what the bridge put there. If
/// the user navigated it elsewhere, it becomes theirs (the name is removed)
/// and a new window is made. At most one window is created per attempt and
/// none while a named window exists, so windows never multiply.
class ManagedWindow {
  ManagedWindow(this.chrome, {this.stateDir});

  static const windowName = 'AI Bridge';

  final ChromeWindows chrome;
  final String? stateDir;

  String? get _path =>
      stateDir == null ? null : '$stateDir/chatgpt_handoff/managed_window.json';

  Map<String, Object?> read() {
    final p = _path;
    if (p == null || !File(p).existsSync()) return {};
    try {
      return (jsonDecode(File(p).readAsStringSync()) as Map)
          .cast<String, Object?>();
    } catch (_) {
      return {};
    }
  }

  void _write(Map<String, Object?> j) {
    final p = _path;
    if (p == null) return;
    final f = File(p)..parent.createSync(recursive: true);
    final tmp = File('$p.tmp')
      ..writeAsStringSync(const JsonEncoder.withIndent(' ').convert(j));
    tmp.renameSync(f.path);
  }

  /// Records the managed window's state for the dashboard.
  void note(String state, {String? reason}) => _write({
    ...read(),
    'state': state,
    'reason': reason,
    'state_at': DateTime.now().toUtc().toIso8601String(),
  });

  static bool _blank(String url) =>
      url.isEmpty ||
      url == 'about:blank' ||
      url.startsWith('chrome://newtab') ||
      url.startsWith('chrome://new-tab-page');

  /// The Bridge window showing [url] (made if needed), or why not.
  Future<(ManagedTarget?, String?)> resolve(int pid, String url) async {
    final windows = await chrome.list(pid, windowName);
    if (windows == null) {
      return (
        null,
        'Chrome could not be scripted (macOS Automation permission for '
            'Chrome, or Chrome not answering)',
      );
    }
    final rec = read();
    final owned = windows.where((w) => w.name == windowName).toList()
      ..sort((a, b) {
        // The recorded window first, then front to back.
        if (a.id == rec['window_id']) return -1;
        if (b.id == rec['window_id']) return 1;
        return a.index.compareTo(b.index);
      });
    for (final w in owned) {
      final tab =
          w.tabs.where((t) => t.$1 == rec['tab_id']).firstOrNull ??
          w.tabs.where((t) => t.$1 == w.activeTabId).firstOrNull ??
          w.tabs.firstOrNull;
      if (tab == null) continue;
      final how = rec['window_id'] == w.id && rec['chrome_pid'] == pid
          ? 'reused'
          : 'adopted';
      if (tab.$2 == url) return (_keep(w, tab.$1, url, pid, how), null);
      // Still what the bridge put there (the configured URL changed), or a
      // blank page of its own: point it at the configured conversation.
      if (tab.$2 == rec['url'] || _blank(tab.$2)) {
        if (await chrome.navigate(pid, w.id, tab.$1, url)) {
          return (_keep(w, tab.$1, url, pid, 'navigated'), null);
        }
        return (null, 'the Bridge window could not be pointed at $url');
      }
      // The user took this window over (another page): it is theirs now.
      await chrome.rename(pid, w.id, '');
      _write({
        ...rec,
        'relinquished': [
          ...((rec['relinquished'] as List?) ?? const []),
          {
            'window_id': w.id,
            'at': DateTime.now().toUtc().toIso8601String(),
            'why': 'it showed another page (used by you); left as it is',
          },
        ],
      });
    }
    note('creating');
    final made = await chrome.create(pid, url, windowName);
    if (made == null) {
      return (null, 'the Bridge window could not be created in Chrome');
    }
    final fresh = (await chrome.list(
      pid,
      windowName,
    ))?.where((w) => w.id == made.id).firstOrNull;
    return (_keep(fresh ?? made, made.activeTabId!, url, pid, 'created'), null);
  }

  ManagedTarget _keep(
    ChromeWindow w,
    int tabId,
    String url,
    int pid,
    String how,
  ) {
    final rec = read();
    _write({
      ...rec,
      'window_id': w.id,
      'tab_id': tabId,
      'url': url,
      'chrome_pid': pid,
      'name': windowName,
      if (how == 'created')
        'created_at': DateTime.now().toUtc().toIso8601String(),
      'last_resolved': how,
      'last_resolved_at': DateTime.now().toUtc().toIso8601String(),
    });
    return ManagedTarget(window: w, tabId: tabId, how: how);
  }
}
