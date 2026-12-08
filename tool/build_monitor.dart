// Builds the Flutter Monitor (frontend/) into web/monitor_flutter, which the
// Bridge serves at /monitor. Static files only: never starts services or tasks.
//
//   dart run tool/build_monitor.dart
//
// Set FLUTTER_BIN when `flutter` is not on PATH. `./bridge check`, `serve` and
// `up` run this automatically when the build is missing or older than frontend/.
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'deploy_provenance.dart';

Future<void> main(List<String> args) async {
  final root=File.fromUri(Platform.script).parent.parent;
  final refusal=canonicalProblem(root.path);
  if(refusal!=null){stderr.writeln(refusal);exitCode=1;return;}
  final flutter=Platform.environment['FLUTTER_BIN'] ?? 'flutter';
  if(!await _flutterAvailable(flutter)){
    stderr.writeln('Flutter is required to build the AI Bridge Monitor, but "$flutter" could not be run.\n'
        'Install Flutter (https://docs.flutter.dev/get-started/install) and put it on PATH, or set FLUTTER_BIN to the '
        'flutter executable, then run: dart run tool/build_monitor.dart');
    exitCode=69;return;
  }
  final app=Directory('${root.path}/frontend');
  for(final command in [<String>['pub','get'],<String>['test'],<String>['analyze'],<String>['build','web','--release','--csp','--no-web-resources-cdn','--base-href','/monitor/']]){
    final result=await Process.start(flutter,command,workingDirectory:app.path,mode:ProcessStartMode.inheritStdio);
    final code=await result.exitCode;
    if(code!=0){stderr.writeln('Monitor build stopped: flutter ${command.join(' ')} failed (exit $code).');exitCode=code;return;}
  }
  final source=Directory('${app.path}/build/web');
  final stamp=DateTime.now().toUtc().microsecondsSinceEpoch;
  final next=Directory('${root.path}/build/monitor-release-$stamp')..createSync(recursive:true);
  final manifest=<Map<String,Object?>>[];
  for(final entry in source.listSync(recursive:true,followLinks:false)){
    final relative=entry.path.substring(source.path.length+1);
    if(entry is Link)throw StateError('Release assets must not contain symlinks.');
    if(entry is Directory){Directory('${next.path}/$relative').createSync(recursive:true);continue;}
    if(entry is File){final target=File('${next.path}/$relative')..parent.createSync(recursive:true);entry.copySync(target.path);manifest.add({'file':relative,'sha256':sha256.convert(entry.readAsBytesSync()).toString()});}
  }
  File('${next.path}/release-manifest.json').writeAsStringSync('${const JsonEncoder.withIndent('  ').convert(manifest)}\n');
  final target=Directory('${root.path}/web/monitor_flutter');
  if(FileSystemEntity.typeSync(target.path,followLinks:false)==FileSystemEntityType.link)throw StateError('Refuse a symlinked release root.');
  Directory? retired;
  if(target.existsSync()){retired=Directory('${root.path}/build/monitor-retired-$stamp');target.renameSync(retired.path);}
  next.renameSync(target.path);
  if(retired!=null&&retired.existsSync())retired.deleteSync(recursive:true);
  recordArtifact(root.path,'monitor_bundle','${target.path}/main.dart.js','monitor');
  stdout.writeln('Verified Monitor build staged at web/monitor_flutter (served at /monitor). No services or workflow state touched.');
}

/// Whether [flutter] runs at all (a missing executable throws rather than exiting non-zero).
Future<bool> _flutterAvailable(String flutter) async {
  try {
    return (await Process.run(flutter,['--version'])).exitCode==0;
  } on ProcessException {
    return false;
  }
}
