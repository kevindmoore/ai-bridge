// Accessibility helper for the ChatGPT browser-handoff proof of concept.
//
// Uses only the documented macOS Accessibility API (AXUIElement) and
// CGEvent keyboard events; no injected JavaScript, no ChatGPT endpoints.
// It reads only the Chrome web area whose URL is exactly the target
// conversation, and reports controls by role and label (never conversation
// text; the one text it compares is an exact "HANDOFF_OK" match).
//
//   ax_helper trusted
//   ax_helper chrome-pid
//   ax_helper inspect <url>
//   ax_helper raise <x,y,width,height>
//   ax_helper send <url> <message> <timeout-seconds>
//   ax_helper submit <url> <message> <timeout-seconds> <marker> [<control.json> <automation.json>]
//
// Output: one JSON object on stdout. Exit 0 = ok, 2 = check failed,
// 3 = not permitted, 4 = target not found.
//
// BRIDGE_OWN_DIGESTS (inspect, submit): comma-separated SHA-256 digests of
// every message the Bridge itself entered into the conversation (its own
// records). The composer's whole text is compared by digest only; its
// text is never output. Only an exact match is the Bridge's own text.
// BRIDGE_RESUME (submit): "1" lets a composer that holds exactly this
// message be sent as it is, and the Bridge's own older text be cleared
// and replaced. A draft without an exact match is never touched.
import ApplicationServices
import Cocoa
import CryptoKit

func out(_ obj: [String: Any], _ code: Int32) -> Never {
  let data = try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
  print(String(data: data, encoding: .utf8)!)
  exit(code)
}

func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
  var v: AnyObject?
  return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
}

func str(_ e: AXUIElement, _ name: String) -> String {
  if let s = attr(e, name) as? String { return s }
  if let u = attr(e, name) as? URL { return u.absoluteString }
  return ""
}

func children(_ e: AXUIElement) -> [AXUIElement] {
  (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
}

/// Label of a control: description, title, help or placeholder.
func label(_ e: AXUIElement) -> String {
  for a in [kAXDescriptionAttribute, kAXTitleAttribute, "AXPlaceholderValue", kAXHelpAttribute] {
    let s = str(e, a as String).trimmingCharacters(in: .whitespacesAndNewlines)
    if !s.isEmpty { return s }
  }
  return ""
}

/// Depth-first walk with node and time limits.
func walk(_ root: AXUIElement, maxNodes: Int = 40000, _ visit: (AXUIElement, String) -> Bool) {
  var stack = [root]
  var n = 0
  let deadline = Date().addingTimeInterval(20)
  while let e = stack.popLast() {
    n += 1
    if n > maxNodes || Date() > deadline { return }
    let role = str(e, kAXRoleAttribute)
    if !visit(e, role) { continue }
    stack.append(contentsOf: children(e).reversed())
  }
}

guard CommandLine.arguments.count >= 2 else {
  out(["error": "usage: ax_helper trusted | inspect <url> | send <url> <message> <timeout>"], 64)
}
let command = CommandLine.arguments[1]

/// The user's own Chrome: the one running as a regular app. Headless or
/// automation instances (background-only) share the bundle id and are
/// never used.
func userChrome() -> NSRunningApplication? {
  let regular = NSRunningApplication.runningApplications(
    withBundleIdentifier: "com.google.Chrome"
  ).filter { $0.activationPolicy == .regular }
  return regular.count == 1 ? regular.first : nil
}

if command == "trusted" {
  // --prompt: macOS shows its own dialog that lists this program under
  // Accessibility for the user to switch on; nothing is granted here.
  if CommandLine.arguments.contains("--prompt") {
    let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    out(["trusted": AXIsProcessTrustedWithOptions(opts)], 0)
  }
  out(["trusted": AXIsProcessTrusted()], 0)
}
// The frontmost app (to give the desktop back after a handoff) and
// bringing an app back to the front: no permission needed, nothing else
// is read or changed.
if command == "frontmost" {
  out(["pid": Int(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0)], 0)
}
if command == "activate" {
  let target = CommandLine.arguments.count >= 3 ? pid_t(CommandLine.arguments[2]) ?? 0 : 0
  let ok = NSRunningApplication(processIdentifier: target)?.activate(options: []) ?? false
  out(["ok": ok], 0)
}
// The session's display state (public CoreGraphics / AppKit calls; no
// permission needed): whether every display is asleep, the screen is
// locked, or the screen saver is running.
if command == "env" {
  var ids = [CGDirectDisplayID](repeating: 0, count: 16)
  var count: UInt32 = 0
  CGGetOnlineDisplayList(16, &ids, &count)
  let asleep = ids.prefix(Int(count)).filter { CGDisplayIsAsleep($0) != 0 }.count
  let session = (CGSessionCopyCurrentDictionary() as? [String: Any]) ?? [:]
  let locked = (session["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue ?? false
  let onConsole = (session[kCGSessionOnConsoleKey as String] as? NSNumber)?.boolValue ?? true
  let saver = NSWorkspace.shared.runningApplications.contains {
    $0.bundleIdentifier == "com.apple.ScreenSaver.Engine" || $0.localizedName == "ScreenSaverEngine"
  }
  out(["displays": Int(count), "displays_asleep": asleep,
       "all_displays_asleep": count > 0 && asleep == Int(count),
       "screen_locked": locked, "screensaver": saver, "on_console": onConsole], 0)
}
if command == "chrome-pid" {
  let all = NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.Chrome")
  guard let c = userChrome() else {
    out(["ok": false, "instances": all.count,
         "error": "Expected exactly one regular Google Chrome app; found \(all.filter { $0.activationPolicy == .regular }.count)."], 4)
  }
  out(["ok": true, "pid": Int(c.processIdentifier), "background_instances_ignored": all.count - 1], 0)
}
guard AXIsProcessTrusted() else {
  out([
    "ok": false,
    "error": "Accessibility permission is not granted to the app that runs this tool.",
  ], 3)
}
guard CommandLine.arguments.count >= 3 else { out(["error": "missing url"], 64) }
let targetURL = CommandLine.arguments[2]

guard let chrome = userChrome() else {
  out(["ok": false, "error": "Your Google Chrome (a single regular app instance) is not running."], 4)
}
let pid = chrome.processIdentifier
let app = AXUIElementCreateApplication(pid)
// Documented switch for Chromium apps to expose web content to
// accessibility clients (same as an assistive technology would set).
AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)

/// The Bridge-managed window's frame (BRIDGE_WINDOW_FRAME="x,y,w,h", from
/// Chrome's own window bounds). When set, only that window is ever
/// considered: a user's window showing the same conversation is never
/// inspected or typed into.
let wantFrame: CGRect? = {
  guard let v = ProcessInfo.processInfo.environment["BRIDGE_WINDOW_FRAME"] else { return nil }
  let n = v.split(separator: ",").compactMap { Double($0) }
  return n.count == 4 ? CGRect(x: n[0], y: n[1], width: n[2], height: n[3]) : nil
}()

func frameOf(_ w: AXUIElement) -> CGRect? {
  guard let p = attr(w, kAXPositionAttribute), let s = attr(w, kAXSizeAttribute) else { return nil }
  var point = CGPoint.zero
  var size = CGSize.zero
  guard AXValueGetValue(p as! AXValue, .cgPoint, &point),
        AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
  return CGRect(origin: point, size: size)
}

func sameFrame(_ a: CGRect, _ b: CGRect) -> Bool {
  abs(a.minX - b.minX) <= 3 && abs(a.minY - b.minY) <= 3 &&
    abs(a.width - b.width) <= 3 && abs(a.height - b.height) <= 3
}

/// The frames of Chrome's windows (diagnostics when the target is missing).
func windowFrames() -> [String] {
  ((attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []).compactMap { w in
    frameOf(w).map { "\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width)),\(Int($0.height))" }
  }
}

/// The web area showing exactly the target URL (only a window's visible
/// tab is exposed), and its window; with BRIDGE_WINDOW_FRAME, only in that
/// window.
func findTarget() -> (AXUIElement, AXUIElement)? {
  let windows = (attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
  for w in windows {
    if let want = wantFrame {
      guard let f = frameOf(w), sameFrame(f, want) else { continue }
    }
    var found: AXUIElement?
    walk(w, maxNodes: 4000) { e, role in
      if found != nil { return false }
      if role == "AXWebArea" {
        if str(e, "AXURL") == targetURL { found = e }
        return false  // Never descend into other pages.
      }
      return true
    }
    if let f = found { return (w, f) }
  }
  return nil
}

struct Snapshot {
  var composer: AXUIElement?
  var composerValue = ""
  var composerLabel = ""
  var composerPlaceholder = ""
  var composerChars: Int? = nil
  var send: AXUIElement?
  var sendLabel = ""
  var sendEnabled = false
  var profileLabel = ""
  var loginLabel = ""
  var modelLabel = ""
  var workLabel = ""
  var dialogs: [String] = []
  var stopButton = false
  var handoffOk = 0
  var testMessageSeen = 0
  var markerCount = 0
}

let sendRe = try! NSRegularExpression(pattern: "^(send|send prompt|send message)$", options: [.caseInsensitive])
let profileRe = try! NSRegularExpression(pattern: "profile|account", options: [.caseInsensitive])
let loginRe = try! NSRegularExpression(pattern: "^(log in|sign up|sign in)$", options: [.caseInsensitive])
let modelRe = try! NSRegularExpression(pattern: "model selector|switch model|current model|^ChatGPT", options: [.caseInsensitive])
let workRe = try! NSRegularExpression(pattern: "ChatGPT Work|\\bWork\\b workspace", options: [.caseInsensitive])
// ChatGPT's control while a reply is being written ("Stop streaming",
// "Stop answering", "Stop", …).
let stopRe = try! NSRegularExpression(pattern: "^stop\\b", options: [.caseInsensitive])
let composerRe = try! NSRegularExpression(pattern: "ask|message|chat|prompt", options: [.caseInsensitive])

func matches(_ re: NSRegularExpression, _ s: String) -> Bool {
  re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
}

func snapshot(_ window: AXUIElement, _ web: AXUIElement, testMessage: String) -> Snapshot {
  var s = Snapshot()
  // Dialogs anywhere in the window (browser or page) mean: stop.
  walk(window, maxNodes: 4000) { e, role in
    if role == "AXWebArea" { return false }
    let sub = str(e, kAXSubroleAttribute)
    if role == "AXSheet" || sub == "AXDialog" || sub == "AXSystemDialog" {
      s.dialogs.append("\(role)/\(sub)")
    }
    return true
  }
  walk(web) { e, role in
    let sub = str(e, kAXSubroleAttribute)
    let l = label(e)
    // Text inside the composer is not conversation text: a message waiting
    // there must not count as posted.
    var descend = true
    switch role {
    case "AXTextArea", "AXTextField":
      if s.composer == nil && matches(composerRe, l) {
        descend = false
        s.composer = e
        s.composerLabel = l
        s.composerValue = str(e, kAXValueAttribute)
        s.composerPlaceholder = str(e, "AXPlaceholderValue")
        s.composerChars = (attr(e, kAXNumberOfCharactersAttribute) as? NSNumber)?.intValue
      }
    case "AXButton", "AXPopUpButton", "AXMenuButton":
      let title = l.isEmpty ? str(e, kAXValueAttribute) : l
      if matches(sendRe, title) {
        s.send = e
        s.sendLabel = title
        s.sendEnabled = (attr(e, kAXEnabledAttribute) as? Bool) ?? false
      }
      if s.profileLabel.isEmpty && matches(profileRe, title) { s.profileLabel = title }
      if matches(loginRe, title) { s.loginLabel = title }
      if s.modelLabel.isEmpty && matches(modelRe, title) { s.modelLabel = title }
      if matches(workRe, title) { s.workLabel = title }
      if matches(stopRe, title) { s.stopButton = true }
    case "AXLink":
      if matches(loginRe, l) { s.loginLabel = l }
    case "AXStaticText":
      let v = str(e, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
      if v == "HANDOFF_OK" { s.handoffOk += 1 }
      if v == testMessage { s.testMessageSeen += 1 }
      // Only the marker of our own message is looked for (Input, never
      // reading or keeping any reply text).
      if !marker.isEmpty && v.contains(marker) { s.markerCount += 1 }
    default:
      break
    }
    if sub == "AXApplicationDialog" || sub == "AXApplicationAlertDialog" {
      s.dialogs.append("page dialog: \(l)")
    }
    return descend
  }
  return s
}

func digest(_ text: String) -> String {
  SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
}

let ownDigests = Set(
  (ProcessInfo.processInfo.environment["BRIDGE_OWN_DIGESTS"] ?? "")
    .split(separator: ",").map { String($0) })

/// The digest of the composer's whole text when it is exactly a message
/// the Bridge entered itself, or nil (empty, or anyone else's text).
/// Never inferred from length, form or similarity.
func ownText(_ s: Snapshot) -> String? {
  let v = s.composerValue.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !v.isEmpty else { return nil }
  let d = digest(v)
  return ownDigests.contains(d) ? d : nil
}

/// Whether the composer holds no text. Chrome can report the placeholder
/// ("Ask anything") as the value of an empty composer, so the value alone
/// is not enough: the composer is empty when its value is blank, when its
/// editable character count is 0, or when its value is exactly its
/// placeholder attribute. Anything else counts as a draft (never touched).
func composerEmpty(_ s: Snapshot) -> (Bool, String) {
  let v = s.composerValue.trimmingCharacters(in: .whitespacesAndNewlines)
  let ph = s.composerPlaceholder.trimmingCharacters(in: .whitespacesAndNewlines)
  let send = s.send == nil ? "no Send control" : (s.sendEnabled ? "Send enabled" : "Send disabled")
  let facts = "value \(v.count) characters; character count \(s.composerChars.map(String.init) ?? "n/a"); "
    + "equals placeholder attribute: \(!ph.isEmpty && v == ph ? "yes" : "no"); "
    + "equals composer label: \(v == s.composerLabel ? "yes" : "no"); \(send)"
  if v.isEmpty { return (true, "empty") }
  if s.composerChars == 0 { return (true, "only placeholder text (\(facts))") }
  if !ph.isEmpty && v == ph { return (true, "only placeholder text (\(facts))") }
  // ChatGPT shows its label ("Ask ChatGPT") as the placeholder, and its
  // Send control is only enabled when there is text to send: both
  // together mean an empty composer. Anything else is a draft.
  if v == s.composerLabel && !s.sendEnabled {
    return (true, "only placeholder text (\(facts))")
  }
  if let own = ownText(s) {
    return (false, "holds the Bridge's own earlier message (digest \(own.prefix(12)); \(facts))")
  }
  return (false, "contains a draft — never overwritten (\(facts); ownership not verified: no exact match among the Bridge's \(ownDigests.count) recorded messages)")
}

/// The mandatory readiness checks, each with its evidence (control
/// labels, never conversation or draft text). The URL check is implied:
/// only the web area showing exactly the target URL is inspected.
func checks(_ s: Snapshot) -> [[String: Any]] {
  func c(_ name: String, _ pass: Bool, _ evidence: String) -> [String: Any] {
    ["check": name, "pass": pass, "evidence": evidence]
  }
  let empty = composerEmpty(s)
  return [
    c("exact_url", true, targetURL),
    c("signed_in", !s.profileLabel.isEmpty && s.loginLabel.isEmpty,
      s.loginLabel.isEmpty ? "profile control: \(s.profileLabel.isEmpty ? "not found" : s.profileLabel)" : "login control present: \(s.loginLabel)"),
    c("composer_available", s.composer != nil, s.composer == nil ? "no message composer found" : "composer: \(s.composerLabel)"),
    c("composer_empty", s.composer != nil && empty.0, s.composer == nil ? "no composer" : empty.1),
    c("no_dialog", s.dialogs.isEmpty, s.dialogs.isEmpty ? "none" : s.dialogs.joined(separator: ", ")),
    c("not_generating", !s.stopButton, s.stopButton ? "a response is still being generated" : "idle"),
  ]
}

/// Informational only: never a reason to stop, never changed.
func info(_ s: Snapshot) -> [String: Any] {
  [
    "model_control": s.modelLabel.isEmpty ? "not identified" : s.modelLabel,
    "work_control": s.workLabel.isEmpty ? "none found" : s.workLabel,
  ]
}

// raise <x,y,w,h>: brings exactly the Chrome window with that frame to the
// front (accessibility raise, main window, Chrome activated) and reports
// whether it is now Chrome's focused/main window. Chrome's scripting
// "index" is unreliable with several windows and displays.
if command == "raise" {
  let n = targetURL.split(separator: ",").compactMap { Double($0) }
  guard n.count == 4 else { out(["ok": false, "error": "raise needs x,y,width,height"], 64) }
  let want = CGRect(x: n[0], y: n[1], width: n[2], height: n[3])
  let all = (attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
  let same = all.filter { frameOf($0).map { sameFrame($0, want) } ?? false }
  // A frame shared by several windows does not identify one: raising the
  // first could put one of the user's windows in front (2026-10-27).
  if same.count > 1 {
    out(["ok": false, "error": "\(same.count) Chrome windows have the frame \(want); none is raised."], 2)
  }
  guard let w = same.first else {
    out(["ok": false, "error": "No Chrome window has the frame \(want); window frames: \(windowFrames().joined(separator: " | "))."], 4)
  }
  AXUIElementSetAttributeValue(w, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
  AXUIElementSetAttributeValue(w, kAXMainAttribute as CFString, kCFBooleanTrue)
  AXUIElementPerformAction(w, kAXRaiseAction as CFString)
  chrome.activate(options: [])
  usleep(400000)
  func isTarget(_ name: String) -> Bool {
    guard let v = attr(app, name) else { return false }
    return frameOf(v as! AXUIElement).map { sameFrame($0, want) } ?? false
  }
  let focused = isTarget(kAXFocusedWindowAttribute)
  let main = isTarget(kAXMainWindowAttribute)
  out(["ok": focused || main, "focused": focused, "main": main,
       "chrome_front": NSWorkspace.shared.frontmostApplication?.processIdentifier == pid],
      focused || main ? 0 : 2)
}

guard let (window, web) = findTarget() else {
  out([
    "ok": false,
    "error": wantFrame == nil
      ? "No visible Chrome tab shows exactly \(targetURL). Only the selected tab of each window is visible to accessibility."
      : "No visible Chrome tab shows exactly \(targetURL) in the Bridge window (frame \(wantFrame!)); window frames: \(windowFrames().joined(separator: " | ")).",
  ], 4)
}

let sending = command == "send" || command == "submit"
let testMessage = sending && CommandLine.arguments.count >= 4 ? CommandLine.arguments[3] : ""
/// `submit` only: a unique token inside the message (the event id) that
/// confirms the message was posted.
let marker = command == "submit" && CommandLine.arguments.count >= 6 ? CommandLine.arguments[5] : ""

/// `submit` only: the handoff switch and the project's automation state
/// (bridge files), re-read right before typing and right before Send, so
/// Disable, Pause and Stop take effect even during a delivery.
let gateFiles = command == "submit" && CommandLine.arguments.count >= 8
  ? (CommandLine.arguments[6], CommandLine.arguments[7]) : nil

func readJSON(_ path: String) -> [String: Any]? {
  guard let data = FileManager.default.contents(atPath: path) else { return nil }
  return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

/// Why delivery must not go on, or nil.
func gateClosed() -> String? {
  guard let (controlPath, automationPath) = gateFiles else { return nil }
  guard let control = readJSON(controlPath), control["enabled"] as? Bool == true else {
    return "the ChatGPT handoff was disabled"
  }
  if let auto = readJSON(automationPath), let state = auto["state"] as? String, state != "enabled" {
    return "automation is \(state)"
  }
  return nil
}
let snap = snapshot(window, web, testMessage: testMessage)
let results = checks(snap)
let ready = results.allSatisfy { ($0["pass"] as? Bool) == true }

/// The composer holds the Bridge's own text and every other check passes.
let onlyOwnText: Bool = {
  guard ownText(snap) != nil else { return false }
  return results.allSatisfy { ($0["pass"] as? Bool) == true || ($0["check"] as? String) == "composer_empty" }
}()

/// Diagnostics (inspect): BRIDGE_CANDIDATES, newline-separated messages
/// the Bridge generated; which one the composer's text is exactly, or a
/// contiguous part of. Only the index is output, never text.
func partOfCandidate() -> Any {
  let v = snap.composerValue.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !v.isEmpty else { return NSNull() }
  let all = (ProcessInfo.processInfo.environment["BRIDGE_CANDIDATES"] ?? "")
    .split(separator: "\n").map { String($0).trimmingCharacters(in: .whitespaces) }
  for (i, m) in all.enumerated() where m.contains(v) {
    return ["index": i, "whole": m == v, "digest": digest(v)]
  }
  return NSNull()
}

if command == "inspect" {
  out(["ok": ready, "part_of_candidate": partOfCandidate(), "url": targetURL, "checks": results, "info": info(snap), "handoff_ok_count": snap.handoffOk,
       "own_text": ownText(snap) ?? NSNull(), "only_own_text": onlyOwnText], ready ? 0 : 2)
}

guard sending, CommandLine.arguments.count >= (command == "submit" ? 6 : 5) else {
  out(["error": "usage: send <url> <message> <timeout> | submit <url> <message> <timeout> <marker>"], 64)
}
let resume = command == "submit" && ProcessInfo.processInfo.environment["BRIDGE_RESUME"] == "1"
let current = digest(testMessage.trimmingCharacters(in: .whitespacesAndNewlines))
let held = ownText(snap)
guard ready || (resume && onlyOwnText), let composer = snap.composer else {
  out(["ok": false, "stage": "precheck", "checks": results, "own_text": held ?? NSNull()], 2)
}
let timeout = Double(CommandLine.arguments[4]) ?? 180
let before = snap.handoffOk
let markersBefore = snap.markerCount

/// Selects all of the composer's text: its whole range by accessibility,
/// then Command-A posted to Chrome only, only while it is in front (key 0,
/// like typing; never Return, Space, Tab or Delete).
func selectAllInComposer() {
  AXUIElementSetAttributeValue(composer, kAXFocusedAttribute as CFString, kCFBooleanTrue)
  let n = (attr(composer, kAXNumberOfCharactersAttribute) as? NSNumber)?.intValue
    ?? str(composer, kAXValueAttribute).utf16.count
  var range = CFRange(location: 0, length: n)
  if let v = AXValueCreate(.cfRange, &range) {
    AXUIElementSetAttributeValue(composer, kAXSelectedTextRangeAttribute as CFString, v)
  }
  guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
        composerHasKeyboardFocus() else { return }
  let source = CGEventSource(stateID: .hidSystemState)
  for down in [true, false] {
    let ev = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)!
    ev.flags = .maskCommand
    ev.postToPid(pid)
  }
  usleep(150000)
}

/// Removes the Bridge's own text and confirms the composer reads as empty.
/// Only reached when the composer was verified empty before this tool
/// entered text, or holds exactly one of the Bridge's own messages, so it
/// removes nothing else. Setting the accessibility value alone does not
/// empty ChatGPT's editor (it kept a 1,621-character handoff on
/// 2026-10-27), so the selected text is then replaced by nothing, which
/// Chrome hands to the editor as an ordinary edit.
@discardableResult
func clearOwnText() -> Bool {
  AXUIElementSetAttributeValue(composer, kAXValueAttribute as CFString, "" as CFTypeRef)
  usleep(300000)
  selectAllInComposer()
  AXUIElementSetAttributeValue(composer, kAXSelectedTextAttribute as CFString, "" as CFTypeRef)
  usleep(300000)
  let s = snapshot(window, web, testMessage: testMessage)
  return composerEmpty(s).0 && ownText(s) == nil
}

/// Diagnostics when entering fails: every editable field in the page
/// (role, label, text length, focused, frame) and the element that has
/// keyboard focus. Labels and lengths only, never text.
func editableFields() -> String {
  var parts: [String] = []
  walk(web) { e, role in
    if role == "AXTextArea" || role == "AXTextField" {
      let n = str(e, kAXValueAttribute).count
      let focused = (attr(e, kAXFocusedAttribute) as? Bool) ?? false
      let f = frameOf(e).map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" } ?? "no frame"
      parts.append("\(role) '\(label(e))' \(n) chars\(focused ? " focused" : "") at \(f)\(e == composer ? " [composer]" : "")")
    }
    return true
  }
  let sys = AXUIElementCreateSystemWide()
  var focus = "unknown"
  if let f = attr(sys, kAXFocusedUIElementAttribute) {
    let fe = f as! AXUIElement
    focus = "\(str(fe, kAXRoleAttribute)) '\(label(fe))'\(fe == composer ? " [composer]" : "")"
  }
  return "fields: \(parts.joined(separator: " | ")); keyboard focus: \(focus)"
}

/// What a failed attempt left behind: the digest of the text still in the
/// composer when it is the Bridge's own (a recorded message, or a part of
/// the message this attempt entered into the composer it had verified
/// empty, so no character of it is anyone else's), or null. The Bridge
/// records it, so the text is recognized as its own next time.
func leftover() -> Any {
  let v = snapshot(window, web, testMessage: testMessage).composerValue
    .trimmingCharacters(in: .whitespacesAndNewlines)
  guard !v.isEmpty else { return NSNull() }
  return ownDigests.contains(digest(v)) || testMessage.contains(v) ? digest(v) : NSNull()
}

/// Whether the system's keyboard focus is exactly the composer (keys
/// posted to Chrome go to its focused window and element, which need not
/// be the Bridge window's composer).
func composerHasKeyboardFocus() -> Bool {
  guard let f = attr(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute) else { return false }
  return CFEqual(f, composer)
}

/// Types [text] with keyboard events posted only to Chrome, and only while
/// Chrome is the frontmost app and the composer has the keyboard focus;
/// false otherwise (before or during typing).
func typeIntoChrome(_ text: String) -> Bool {
  let utf16 = Array(text.utf16)
  let source = CGEventSource(stateID: .hidSystemState)
  var i = 0
  while i < utf16.count {
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
          composerHasKeyboardFocus() else { return false }
    var chunk = Array(utf16[i..<min(i + 16, utf16.count)])
    for down in [true, false] {
      let ev = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)!
      ev.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
      ev.postToPid(pid)
    }
    usleep(30000)
    i += 16
  }
  usleep(300000)
  return true
}

/// Enters the test message by [method], then waits for it to read back
/// exactly and for ChatGPT's Send control to become enabled for it.
func enter(_ method: String) -> (ok: Bool, snap: Snapshot, why: String) {
  AXUIElementSetAttributeValue(composer, kAXFocusedAttribute as CFString, kCFBooleanTrue)
  if method == "accessibility value" {
    AXUIElementSetAttributeValue(composer, kAXValueAttribute as CFString, testMessage as CFTypeRef)
  } else if method == "accessibility text insertion" {
    // Replaces the (empty) selection, which Chrome applies to the editor
    // as an ordinary text edit.
    var range = CFRange(location: 0, length: 0)
    if let v = AXValueCreate(.cfRange, &range) {
      AXUIElementSetAttributeValue(composer, kAXSelectedTextRangeAttribute as CFString, v)
    }
    AXUIElementSetAttributeValue(composer, kAXSelectedTextAttribute as CFString, testMessage as CFTypeRef)
  } else if !typeIntoChrome(testMessage) {
    return (false, snapshot(window, web, testMessage: testMessage),
            "not typed: Chrome is not in front or the composer does not have the keyboard focus")
  }
  // ChatGPT's editor applies input asynchronously: wait (bounded, this
  // attempt only) until the text reads back exactly and Send is enabled.
  func readBack() -> String {
    str(composer, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
  }
  var s = snapshot(window, web, testMessage: testMessage)
  var value = readBack()
  for _ in 0..<20 where !(s.send != nil && s.sendEnabled && value == testMessage) {
    usleep(300000)
    s = snapshot(window, web, testMessage: testMessage)
    value = readBack()
  }
  if value != testMessage {
    // Only the Bridge's own text is described (lengths, prefix), never shown.
    let common = zip(value, testMessage).prefix { $0 == $1 }.count
    return (false, s, "the composer did not contain exactly the message (read back \(value.count) of \(testMessage.count) characters; first difference at \(common))")
  }
  if !s.dialogs.isEmpty { return (false, s, "a dialog appeared") }
  if !(s.send != nil && s.sendEnabled) { return (false, s, "the Send control did not become enabled") }
  return (true, s, "")
}

if let closed = gateClosed() {
  out(["ok": false, "stage": "gate", "submitted": false, "error": "Not sent: \(closed)."], 2)
}

var method = "accessibility value"
var attempt: (ok: Bool, snap: Snapshot, why: String)
var superseded: Any = NSNull()
if held != nil && held == current {
  // Exactly this message is already in the composer (an earlier attempt
  // entered it and did not send): it is sent as it is, never entered
  // twice. If its marker is already in the conversation it may have been
  // posted, so nothing is sent (left to the owner to reconcile).
  if markersBefore > 0 {
    out(["ok": false, "stage": "resume", "submitted": false, "already_posted": true,
         "error": "The composer holds this handoff, and its marker is already in the conversation; not sent again."], 2)
  }
  method = "resumed (the message was already in the composer)"
  var s = snap
  for _ in 0..<10 where !(s.send != nil && s.sendEnabled) {
    usleep(300000)
    s = snapshot(window, web, testMessage: testMessage)
  }
  attempt = (s.send != nil && s.sendEnabled && s.dialogs.isEmpty, s,
             s.dialogs.isEmpty ? "the Send control is not enabled" : "a dialog appeared")
  if !attempt.ok {
    out(["ok": false, "stage": "resume", "submitted": false, "own_text_left": held!,
         "error": "\(attempt.why); the message stays in the composer and nothing was sent."], 2)
  }
} else {
  if let old = held {
    // The Bridge's own earlier message (another event, or a stale
    // review token): superseded by this one, never sent.
    guard clearOwnText() else {
      out(["ok": false, "stage": "supersede", "submitted": false, "own_text_left": leftover(),
           "error": "The Bridge's own earlier message could not be removed from the composer; nothing was sent."], 2)
    }
    superseded = old
  }
  // First the accessibility value, then accessibility text insertion,
  // then typing: after each method ChatGPT's editor does not register, our
  // text is removed and the composer re-confirmed empty before the next.
  attempt = enter(method)
  var tried: [String] = []
  for next in ["accessibility text insertion", "keyboard events to Chrome"] where !attempt.ok {
    tried.append("\(method): \(attempt.why)")
    let cleared = clearOwnText()
    let again = snapshot(window, web, testMessage: testMessage)
    let empty = composerEmpty(again)
    guard cleared, empty.0, again.dialogs.isEmpty else {
      out(["ok": false, "stage": "enter_text", "submitted": false, "own_text_left": leftover(),
           "error": "Entering failed (\(tried.joined(separator: "; "))) and the composer did not read as empty after removing the Bridge's text (\(empty.1)); stopped without sending."], 2)
    }
    method = next
    attempt = enter(method)
  }
  if !attempt.ok {
    attempt.why = (tried + ["\(method): \(attempt.why)"]).joined(separator: "; ") + " [\(editableFields())]"
  }
}
guard attempt.ok, let sendNow = attempt.snap.send else {
  let cleared = clearOwnText()
  out(["ok": false, "stage": "enter_text", "method": method, "submitted": false,
       "own_text_left": cleared ? NSNull() : leftover(),
       "error": "\(attempt.why); \(cleared ? "the Bridge's text was removed" : "the Bridge's text could not be removed") and nothing was sent."], 2)
}
let recheck = attempt.snap
if let closed = gateClosed() {
  let cleared = clearOwnText()
  out(["ok": false, "stage": "gate", "submitted": false, "own_text_left": cleared ? NSNull() : leftover(),
       "error": "Not sent: \(closed); the text was \(cleared ? "removed" : "not removable")."], 2)
}
guard AXUIElementPerformAction(sendNow, kAXPressAction as CFString) == .success else {
  let cleared = clearOwnText()
  out(["ok": false, "stage": "send", "own_text_left": cleared ? NSNull() : leftover(),
       "error": "The Send control did not respond; the message was \(cleared ? "cleared" : "not removable")."], 2)
}
let sentAt = Date()

// submit: confirm our message was posted (its marker appears once more)
// and observe the response start and finish through the Stop control,
// without reading the response.
if command == "submit" {
  var confirmed = false
  var started = false
  var s = snapshot(window, web, testMessage: testMessage)
  while Date().timeIntervalSince(sentAt) < timeout {
    usleep(1_500_000)
    s = snapshot(window, web, testMessage: testMessage)
    if s.markerCount > markersBefore { confirmed = true }
    if s.stopButton { started = true }
    if !s.dialogs.isEmpty {
      out(["ok": false, "submitted": true, "message_confirmed": confirmed,
           "error": "A dialog appeared after sending: \(s.dialogs.joined(separator: ", "))"], 2)
    }
    if confirmed && started && !s.stopButton { break }
    // The response is tracked through the bridge, not here: once the
    // message is confirmed, wait briefly for the reply to start, no more.
    if confirmed && !started && Date().timeIntervalSince(sentAt) > 20 { break }
  }
  out([
    "ok": confirmed, "submitted": true, "method": method, "superseded": superseded,
    "message_confirmed": confirmed, "response_started": started,
    "response_finished": started && !s.stopButton,
    "seconds": Int(Date().timeIntervalSince(sentAt)),
  ], confirmed ? 0 : 2)
}

// Verify: the test message appears in the conversation, and a new
// assistant response that is exactly HANDOFF_OK appears after it and
// finishes streaming.
var last = recheck
var sawMessage = false
while Date().timeIntervalSince(sentAt) < timeout {
  usleep(1_500_000)
  last = snapshot(window, web, testMessage: testMessage)
  if last.testMessageSeen > 0 { sawMessage = true }
  if !last.dialogs.isEmpty {
    out(["ok": false, "stage": "await_response", "submitted": true,
         "error": "A dialog appeared after sending: \(last.dialogs.joined(separator: ", "))"], 2)
  }
  if last.handoffOk > before && !last.stopButton {
    out([
      "ok": true, "submitted": true, "method": method,
      "user_message_seen": sawMessage,
      "handoff_ok_before": before, "handoff_ok_after": last.handoffOk,
      "seconds": Int(Date().timeIntervalSince(sentAt)),
    ], 0)
  }
}
out([
  "ok": false, "stage": "await_response", "submitted": true, "user_message_seen": sawMessage,
  "error": "No new assistant response exactly \"HANDOFF_OK\" within \(Int(timeout)) s.",
  "handoff_ok_before": before, "handoff_ok_after": last.handoffOk, "still_generating": last.stopButton,
], 2)
