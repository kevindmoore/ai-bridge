import 'dart:convert';

import 'package:ai_bridge/bridge.dart';
import 'package:crypto/crypto.dart';

const handoffUrl = 'https://chatgpt.com/c/6ada2f08-22c0-83e9-81ba-24a2b1285d15';
const otherConversation =
    'https://chatgpt.com/c/11111111-2222-3333-4444-555555555555';
const chromePid = 4242;
const otherAppPid = 777;

/// One window of the fake Chrome, with per-window page state.
class FakeWindow {
  FakeWindow(this.id, this.tabs, {this.name = '', int? active})
    : active = active ?? tabs.first.$1;
  int id;
  String name;
  bool minimized = false;
  List<(int, String)> tabs;
  int active;

  /// The composer of the page this window shows holds a draft / ChatGPT
  /// is answering in it.
  bool draft = false;
  bool generating = false;

  /// The composer's exact text (null: empty). [draft] stands for the
  /// owner's own text when this is null.
  String? composer;

  /// Messages posted in the conversation this window shows.
  final posted = <String>[];
  String get url => tabs.firstWhere((t) => t.$1 == active).$2;
}

/// The user's Chrome as the bridge scripts it (windows front to back,
/// names, tabs) and the ChatGPT page as the accessibility helper reports
/// it. The helper sees only the Bridge window (as the real one does with
/// BRIDGE_WINDOW_FRAME), so typing into a user window cannot happen here
/// unless the code under test made the Bridge window show something else.
class FakeChrome implements ChromeWindows {
  FakeChrome([List<FakeWindow>? windows])
    : order =
          windows ??
          [
            // The user's single ChatGPT tab, on another conversation.
            FakeWindow(1, [(11, otherConversation)]),
          ];

  /// Front to back.
  final List<FakeWindow> order;
  bool running = true;
  bool scriptable = true;
  bool createFails = false;

  /// The accessibility raise does not make the window focused.
  bool raiseFails = false;
  bool online = true;
  bool signedOut = false;
  bool dialog = false;
  int frontApp = otherAppPid;
  int _nextId = 500;

  /// Like ChatGPT's editor on 2026-10-27: entering by accessibility value
  /// fails and removing it leaves the whole message in the composer.
  bool enterLeavesText = false;

  /// How long a page takes to load after it is shown or created.
  Duration reload = Duration.zero;
  DateTime? _shownAt;
  final submits = <(int, String)>[];

  /// The conversation each submission went to.
  final submittedUrls = <String>[];
  final ops = <String>[];

  FakeWindow? get bridge =>
      order.where((w) => w.name == ManagedWindow.windowName).firstOrNull;
  FakeWindow byId(int id) => order.firstWhere((w) => w.id == id);

  /// Every window has its own frame (as on screen).
  List<num> frameOf(FakeWindow w) => frames[w.id] ?? [w.id, 20, 900, 700];

  /// Chrome quits and restores its session: new ids, names kept when
  /// [restoreNames].
  void restart({bool restoreNames = true}) {
    for (final w in order) {
      w.id = _nextId++;
      w.tabs = [for (final t in w.tabs) (_nextId++, t.$2)];
      w.active = w.tabs.first.$1;
      if (!restoreNames) w.name = '';
    }
  }

  @override
  Future<List<ChromeWindow>?> list(int pid, String ownedName) async {
    if (!scriptable || !running) return null;
    return [
      for (final (i, w) in order.indexed)
        ChromeWindow(
          id: w.id,
          name: w.name,
          index: i + 1,
          minimized: w.minimized,
          activeTabId: w.active,
          tabs: w.name == ownedName ? List.of(w.tabs) : const [],
          bounds: frameOf(w),
        ),
    ];
  }

  @override
  Future<ChromeWindow?> create(int pid, String url, String name) async {
    ops.add('create');
    if (createFails || !scriptable) return null;
    final tab = _nextId++;
    final w = FakeWindow(_nextId++, [(tab, url)], name: name);
    order.insert(0, w);
    frontApp = chromePid;
    _shownAt = DateTime.now();
    return ChromeWindow(
      id: w.id,
      name: name,
      index: 1,
      minimized: false,
      activeTabId: tab,
      tabs: [(tab, url)],
    );
  }

  @override
  Future<bool> navigate(int pid, int windowId, int tabId, String url) async {
    ops.add('navigate $windowId');
    final w = byId(windowId);
    w.tabs = [for (final t in w.tabs) t.$1 == tabId ? (t.$1, url) : t];
    _shownAt = DateTime.now();
    return true;
  }

  @override
  Future<bool> rename(int pid, int windowId, String name) async {
    ops.add('rename $windowId "$name"');
    byId(windowId).name = name;
    return true;
  }

  /// Like Chrome's scripting here: un-minimizes and selects the tab; it
  /// does not reliably reorder windows (raising is the helper's `raise`).
  @override
  Future<bool> front(int pid, int windowId, int tabId) async {
    ops.add('front $windowId');
    final w = byId(windowId);
    if (w.minimized) _shownAt = DateTime.now();
    w
      ..minimized = false
      ..active = tabId;
    return true;
  }

  @override
  Future<bool> raise(int pid, int windowId) async {
    ops.add('raise $windowId');
    final w = byId(windowId);
    order
      ..remove(w)
      ..insert(0, w);
    return true;
  }

  /// Window frames set by the Bridge (by id); others keep their default.
  final frames = <int, List<num>>{};

  @override
  Future<bool> setBounds(int pid, int windowId, List<num> bounds) async {
    ops.add('bounds $windowId');
    frames[windowId] = bounds;
    return true;
  }

  /// Whether the Bridge window shows [url] where the helper can use it.
  bool pageVisible(String url) {
    final b = bridge;
    return b != null && !b.minimized && b.url == url;
  }

  static String digest(String text) =>
      sha256.convert(utf8.encode(text.trim())).toString();

  Future<Map<String, Object?>> helper(
    List<String> args, [
    Map<String, String>? env,
  ]) async {
    switch (args.first) {
      case 'trusted':
        return {'trusted': true};
      case 'chrome-pid':
        return running ? {'ok': true, 'pid': chromePid} : {'ok': false};
      case 'frontmost':
        return {'pid': frontApp};
      case 'activate':
        frontApp = int.parse(args[1]);
        return {'ok': true};
      case 'env':
        return {'screen_locked': false};
      case 'raise':
        final same = order.where((w) => frameOf(w).join(',') == args[1]);
        if (same.length > 1) {
          return {'ok': false, 'error': '${same.length} windows have it'};
        }
        final w = same.firstOrNull;
        if (w == null) return {'ok': false, 'error': 'no such frame'};
        if (raiseFails && w.name == ManagedWindow.windowName) {
          return {'ok': false, 'focused': false, 'main': false};
        }
        ops.add('raise-ax ${w.id}');
        w.minimized = false;
        order
          ..remove(w)
          ..insert(0, w);
        frontApp = chromePid;
        return {'ok': true, 'focused': true, 'main': true};
    }
    final loading =
        _shownAt != null && DateTime.now().difference(_shownAt!) < reload;
    if (pageVisible(args[1]) && !online) {
      return {'ok': false, 'error': 'ChatGPT is not ready (no network).'};
    }
    if (!pageVisible(args[1])) {
      return {
        'ok': false,
        'error':
            'No visible Chrome tab shows exactly ${args[1]} in the Bridge window.',
      };
    }
    final b = bridge!;
    // As the real helper: the composer's text is the Bridge's only when its
    // digest is exactly one the Bridge recorded.
    final own = {...?env?['BRIDGE_OWN_DIGESTS']?.split(',')};
    final text = b.composer ?? (b.draft ? 'my own unsent notes' : null);
    final ownText = text != null && own.contains(digest(text))
        ? digest(text)
        : null;
    Map<String, Object?> c(String n, bool pass, [String? evidence]) => {
      'check': n,
      'pass': pass,
      'evidence': evidence ?? n,
    };
    final checks = [
      c('exact_url', true),
      c('signed_in', online && !signedOut && !loading),
      c('composer_available', online && !loading),
      c(
        'composer_empty',
        online && !loading && text == null,
        text == null
            ? 'empty'
            : ownText != null
            ? 'holds the Bridge\'s own earlier message (digest '
                  '${ownText.substring(0, 12)}; value ${text.length} characters)'
            : 'contains a draft — never overwritten (value ${text.length} '
                  'characters; ownership not verified)',
      ),
      c('no_dialog', !dialog),
      c('not_generating', !b.generating),
    ];
    final ok = checks.every((x) => x['pass'] == true);
    final onlyOwn =
        ownText != null &&
        checks.every(
          (x) => x['pass'] == true || x['check'] == 'composer_empty',
        );
    if (args.first == 'inspect') {
      return {
        'ok': ok,
        'checks': checks,
        'own_text': ownText,
        'only_own_text': onlyOwn,
      };
    }
    final resume = env?['BRIDGE_RESUME'] == '1';
    if (!(ok || (resume && onlyOwn))) {
      return {'ok': false, 'submitted': false, 'error': 'not ready'};
    }
    final message = args[2];
    final marker = args.length > 4 ? args[4] : '';
    String? superseded;
    var method = 'accessibility value';
    if (ownText != null && ownText == digest(message)) {
      if (marker.isNotEmpty && b.posted.any((m) => m.contains(marker))) {
        return {
          'ok': false,
          'stage': 'resume',
          'submitted': false,
          'already_posted': true,
          'error': 'its marker is already in the conversation; not sent again',
        };
      }
      method = 'resumed (the message was already in the composer)';
    } else {
      if (ownText != null) {
        superseded = ownText;
        b.composer = null;
      }
      if (enterLeavesText) {
        b.composer = message;
        return {
          'ok': false,
          'stage': 'enter_text',
          'submitted': false,
          'own_text_left': digest(message),
          'error': 'entering failed; the Bridge\'s text could not be removed',
        };
      }
    }
    b.composer = null;
    b.posted.add(message);
    submits.add((b.id, message));
    submittedUrls.add(args[1]);
    return {
      'ok': true,
      'submitted': true,
      'method': method,
      'superseded': superseded,
      'message_confirmed': true,
      'response_finished': true,
    };
  }
}
