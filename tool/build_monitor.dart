// Builds/stages static preview assets only. Never starts services or tasks.
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'deploy_provenance.dart';

Future<void> main(List<String> args) async {
  final root=File.fromUri(Platform.script).parent.parent;
  final refusal=canonicalProblem(root.path);
  if(refusal!=null){stderr.writeln(refusal);exitCode=1;return;}
  final flutter=Platform.environment['FLUTTER_BIN'] ?? 'flutter';
  final app=Directory('${root.path}/frontend');
  for(final command in [<String>['pub','get'],<String>['test'],<String>['analyze'],<String>['build','web','--release','--csp','--no-web-resources-cdn','--base-href','/monitor/preview/']]){
    final result=await Process.start(flutter,command,workingDirectory:app.path,mode:ProcessStartMode.inheritStdio);
    final code=await result.exitCode;
    if(code!=0){exitCode=code;return;}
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
  if(target.existsSync())target.renameSync('${root.path}/build/monitor-retired-$stamp');
  next.renameSync(target.path);
  recordArtifact(root.path,'monitor_bundle','${target.path}/main.dart.js','monitor');
  stdout.writeln('Verified release staged at web/monitor_flutter. Default selection unchanged; no services or workflow state touched.');
}
