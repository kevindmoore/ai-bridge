// bridge_launcher: the program launchd starts for the ChatGPT handoff
// agent. macOS attributes the privacy permissions of a launchd job
// (Accessibility, Automation of Chrome) to the job's own program, so this
// tiny, rarely rebuilt binary is what the user grants once. It runs the
// given command as a child (which inherits that attribution), forwards
// SIGTERM / SIGINT / SIGHUP to it, and exits with the child's status. It
// never touches the user interface itself.
//
//   bridge_launcher <program> [args...]
import Foundation

let argv = CommandLine.arguments
guard argv.count >= 2 else {
  FileHandle.standardError.write("usage: bridge_launcher <program> [args...]\n".data(using: .utf8)!)
  exit(64)
}

var child: pid_t = 0
var attrs: posix_spawnattr_t? = nil
posix_spawnattr_init(&attrs)
// The child gets the default signal handling and mask.
var defaults = sigset_t()
sigfillset(&defaults)
posix_spawnattr_setsigdefault(&attrs, &defaults)
var empty = sigset_t()
sigemptyset(&empty)
posix_spawnattr_setsigmask(&attrs, &empty)
posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))

let cArgs: [UnsafeMutablePointer<CChar>?] = argv.dropFirst().map { strdup($0) } + [nil]
let rc = posix_spawn(&child, argv[1], nil, &attrs, cArgs, environ)
guard rc == 0 else {
  FileHandle.standardError.write("bridge_launcher: cannot start \(argv[1]): \(String(cString: strerror(rc)))\n".data(using: .utf8)!)
  exit(70)
}

for sig in [SIGTERM, SIGINT, SIGHUP] {
  signal(sig, SIG_IGN)
  let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
  source.setEventHandler { kill(child, sig) }
  source.resume()
  // Keep the source alive for the life of the process.
  _ = Unmanaged.passRetained(source as AnyObject)
}

DispatchQueue.global().async {
  var status: Int32 = 0
  while waitpid(child, &status, 0) == -1 && errno == EINTR {}
  // WIFEXITED / WEXITSTATUS / WTERMSIG are macros unavailable in Swift.
  let low = status & 0x7f
  let code: Int32 = low == 0 ? (status >> 8) & 0xff : 128 + low
  exit(code)
}
dispatchMain()
