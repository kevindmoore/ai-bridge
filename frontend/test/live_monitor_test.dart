import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:signals_flutter/signals_flutter.dart';
import 'package:bridge_monitor/data/models.dart';
import 'package:bridge_monitor/state/monitor_controller.dart';
import 'package:bridge_monitor/ui/dashboard.dart';
import 'package:bridge_monitor/ui/live_log.dart';
import 'support.dart' as fixture;

void main(){
 testWidgets('live logs deduplicate replay and support filters, search and disposal',(tester)async{
  final api=fixture.FakeApi(),events=fixture.FakeEvents();final c=MonitorController(api,events);
  final snapshot={'events':[{'seq':100,'kind':'tool','title':'Stored command','cat':'bash'}],'complete':true};
  Widget view(String query)=>MaterialApp(home:Scaffold(body:SingleChildScrollView(child:LiveLog(c:c,executionId:'e1',snapshot:snapshot,query:query,onOutput:(_){ }))));
  await tester.pumpWidget(view(''));await tester.pumpAndSettle();
  final command={'seq':200,'id':'tool-200','kind':'tool','cat':'bash','parent':'agent-a','title':'Incoming command'};
  events.send('executions/e1/stream','log',command);events.send('executions/e1/stream','log',command);
  events.send('executions/e1/stream','log',{'seq':201,'kind':'result','ref':'tool-200','title':'Command result','status':'error','parent':'agent-a'});await tester.pumpAndSettle();
  expect(find.text('#200 Incoming command'),findsOneWidget);expect(find.text('#201 Command result'),findsOneWidget);
  await tester.tap(find.text('Problems'));await tester.pumpAndSettle();expect(find.text('#201 Command result'),findsOneWidget);expect(find.text('#100 Stored command'),findsNothing);
  await tester.tap(find.text('All'));await tester.pumpAndSettle();await tester.pumpWidget(view('Incoming command'));await tester.pumpAndSettle();expect(find.text('#200 Incoming command'),findsOneWidget);expect(find.text('#100 Stored command'),findsNothing);
  expect(api.posted,isEmpty);await tester.pumpWidget(const SizedBox());expect(events.connections['executions/e1/stream']!.single.closed,true);await c.dispose();
 });
 testWidgets('log pages merge with events arriving during the read and keep following paused',(tester)async{
  final api=fixture.FakeApi(),events=fixture.FakeEvents();final c=MonitorController(api,events);final held=Completer<Json>();api.handlers['executions/e1/events?before=200']=()=>held.future;
  await tester.pumpWidget(MaterialApp(home:Scaffold(body:SingleChildScrollView(child:LiveLog(c:c,executionId:'e1',snapshot:{'events':[{'seq':200,'title':'Stored second'}],'complete':false},query:'',onOutput:(_){ })))));await tester.pumpAndSettle();
  await tester.tap(find.text('Load earlier events'));await tester.pump();events.send('executions/e1/stream','log',{'seq':300,'title':'Live third'});
  held.complete({'events':[{'seq':100,'title':'Earlier first'},{'seq':200,'title':'Stored second'}],'complete':true});await tester.pumpAndSettle();
  expect(find.text('#100 Earlier first'),findsOneWidget);expect(find.text('#200 Stored second'),findsOneWidget);expect(find.text('#300 Live third'),findsOneWidget);expect(find.text('Following paused'),findsOneWidget);
  expect(api.posted,isEmpty);await tester.pumpWidget(const SizedBox());await c.dispose();
 });
 testWidgets('log reset fences an outstanding read and reconnects to the same execution',(tester)async{
  final api=fixture.FakeApi(),events=fixture.FakeEvents();final c=MonitorController(api,events);final old=Completer<Json>();api.handlers['executions/e1/events?before=200']=()=>old.future;api.handlers['executions/e1/events']=()async=>{'events':[{'seq':100,'title':'Rebuilt stream'}],'complete':true};
  await tester.pumpWidget(MaterialApp(home:Scaffold(body:SingleChildScrollView(child:LiveLog(c:c,executionId:'e1',snapshot:{'events':[{'seq':200,'title':'Old stream'}],'complete':false},query:'',onOutput:(_){ })))));await tester.pumpAndSettle();
  await tester.tap(find.text('Load earlier events'));await tester.pump();events.send('executions/e1/stream','reset',{});await tester.pumpAndSettle();old.complete({'events':[{'seq':50,'title':'Stale response'}],'complete':true});await tester.pumpAndSettle();
  expect(find.text('#100 Rebuilt stream'),findsOneWidget);expect(find.text('#50 Stale response'),findsNothing);expect(find.text('#200 Old stream'),findsNothing);expect(events.connections['executions/e1/stream'],hasLength(2));expect(events.connections['executions/e1/stream']!.first.closed,true);
  await tester.pumpWidget(const SizedBox());await c.dispose();
 });
 testWidgets('reconnect gaps remain pageable between retained and new events',(tester)async{
  final api=fixture.FakeApi(),events=fixture.FakeEvents();final c=MonitorController(api,events);
  api.handlers['executions/e1/events?before=500']=()async=>{'events':[{'seq':200,'title':'Missing middle'},{'seq':100,'title':'Original event'}],'complete':true};
  await tester.pumpWidget(MaterialApp(home:Scaffold(body:SingleChildScrollView(child:LiveLog(c:c,executionId:'e1',snapshot:{'events':[{'seq':100,'title':'Original event'}],'complete':true},query:'',onOutput:(_){ })))));await tester.pumpAndSettle();
  events.send('executions/e1/stream','error',{});await tester.pump();expect(find.textContaining('Log connection recovering'),findsOneWidget);
  events.send('executions/e1/stream','gap',{'after':100,'before':500});events.send('executions/e1/stream','log',{'seq':500,'title':'Reconnected event'});await tester.pumpAndSettle();
  await tester.tap(find.text('Load earlier events'));await tester.pumpAndSettle();expect(find.text('#200 Missing middle'),findsOneWidget);expect(find.text('#100 Original event'),findsOneWidget);expect(find.text('#500 Reconnected event'),findsOneWidget);expect(find.text('Load earlier events'),findsNothing);
  await tester.pumpWidget(const SizedBox());await c.dispose();
 });
 testWidgets('scrolling away pauses following until the owner resumes',(tester)async{
  tester.view.physicalSize=const Size(1400,1200);tester.view.devicePixelRatio=1;addTearDown(tester.view.resetPhysicalSize);addTearDown(tester.view.resetDevicePixelRatio);
  final api=fixture.FakeApi(),events=fixture.FakeEvents();final c=MonitorController(api,events);
  await tester.pumpWidget(MaterialApp(home:Scaffold(body:SingleChildScrollView(child:LiveLog(c:c,executionId:'e1',snapshot:{'events':[for(var i=0;i<40;i++){'seq':i,'title':'Event $i'}],'complete':true},query:'',onOutput:(_){ })))));await tester.pumpAndSettle();
  final list=find.byKey(const Key('live-log-list'));await tester.drag(list,const Offset(0,250));await tester.pumpAndSettle();expect(find.text('Following paused'),findsOneWidget);
  final scroll=tester.widget<ListView>(list).controller!;final offset=scroll.offset;events.send('executions/e1/stream','log',{'seq':40,'title':'New live event'});await tester.pumpAndSettle();expect(scroll.offset,offset);
  await tester.tap(find.text('Resume following'));await tester.pumpAndSettle();expect(scroll.offset,scroll.position.maxScrollExtent);
  await tester.pumpWidget(const SizedBox());await c.dispose();
 });
 testWidgets('activity-only summary changes update current work and measured evidence',(tester)async{
  tester.view.physicalSize=const Size(1400,1800);tester.view.devicePixelRatio=1;addTearDown(tester.view.resetPhysicalSize);addTearDown(tester.view.resetDevicePixelRatio);
  final api=fixture.FakeApi()..current=fixture.overview(active:true),events=fixture.FakeEvents();final c=MonitorController(api,events);await c.start();await tester.pump();
  // Work evidence renders in the Details "Progress" tab from the controller's live progress; mirror that wiring.
  Widget progress()=>MaterialApp(home:Scaffold(body:SingleChildScrollView(child:SignalBuilder(builder:(context)=>Column(children:workEvidence(c.progress.value))))));
  await tester.pumpWidget(progress());await tester.pump();
  final summary={'execution':{'id':'running'},'activity':{'title':'Running parser tests','target':'flutter test parser_test.dart'},'subagents':[{'id':'agent-a','description':'Check source evidence','status':'running','last_activity':'Reading fixture'}],'engineering':{'total':3,'completed':1,'current_phase':'Measure results','current_basis':'order','counts':{'completed':1,'failed':1,'pending':1},'remaining_criteria':['No new failures'],'evaluation':{'available':true,'completed':4,'total':12,'groups':{'parser':4},'group_by':'family','basis':'Persisted evaluation records'},'milestones':[{'id':'tests','title':'Parser regression','state':'failed','detail':'A verified assertion failed','reopened':true}]}};
  events.send('executions/running/stream','summary',summary);await tester.pump();expect(find.textContaining('Running parser tests'),findsOneWidget);expect(find.textContaining('4 / 12 completed'),findsOneWidget);expect(find.textContaining('no evidence for it yet'),findsOneWidget);expect(find.textContaining('Parser regression · Failed (reopened)'),findsOneWidget);
  events.send('executions/running/stream','summary',{...summary,'activity':{'title':'Collecting results'}});await tester.pump();expect(find.textContaining('Collecting results'),findsOneWidget);expect(find.textContaining('Running parser tests'),findsNothing);expect(api.posted,isEmpty);
  await tester.pumpWidget(const SizedBox());unawaited(c.dispose());await tester.pump();
 });
 testWidgets('delivery distinguishes uncertain receipt, authorization, confirmed receipt and review',(tester)async{
  Widget view(List<Json> stages)=>MaterialApp(home:Scaffold(body:SingleChildScrollView(child:Column(children:deliveryEvidence({'stages':stages,'blocker':'Waiting for confirmation','note':'Delivery is separate from review.'})))));
  await tester.pumpWidget(view([{'id':'delivered','label':'Conversation delivery','state':'uncertain','at':'2026-11-01T10:00:00Z'},{'id':'review','label':'Independent review','state':'pending'},{'id':'next','label':'Next assignment','state':'authorized'}]));
  expect(find.text('Receipt of the completion message is not confirmed.'),findsOneWidget);expect(find.text('Next assignment · Authority permits a successor; none proposed or running'),findsOneWidget);expect(find.textContaining('2026-11-01T10:00:00Z'),findsOneWidget);
  await tester.pumpWidget(view([{'id':'delivered','label':'Conversation delivery','state':'done'},{'id':'review','label':'Independent review','state':'pending'}]));expect(find.text('The completion message is confirmed in the ChatGPT conversation.'),findsOneWidget);
  await tester.pumpWidget(view([{'id':'review','label':'Independent review','state':'correction'}]));expect(find.text('An independent review is recorded; notification delivery is separate.'),findsOneWidget);expect(find.text('Independent review · Correction requested'),findsOneWidget);
 });
 test('latest completion delivery remains available with active work and stale reads are fenced',()async{
  final api=fixture.FakeApi()..current=fixture.overview(active:true),events=fixture.FakeEvents();final c=MonitorController(api,events);
  api.handlers['executions/e1']=()async=>{'execution':{'id':'e1'},'delivery':{'blocker':'Waiting for receipt'}};await c.start();await fixture.flush();expect(object(c.resultSummary.peek()['delivery'])['blocker'],'Waiting for receipt');
  final held=Completer<Json>();api.handlers['executions/e1']=()=>held.future;final refresh=c.refresh();await fixture.flush();c.acceptOverview(fixture.overview(latest:'e2',active:true));held.complete({'execution':{'id':'e1'},'delivery':{'blocker':'Obsolete blocker'}});await refresh;await fixture.flush();expect(object(c.resultSummary.peek()['delivery'])['blocker'],isNot('Obsolete blocker'));
  expect(api.posted,isEmpty);await c.dispose();
 });
 test('delivery read failure leaves scope and decisions available',()async{
  final api=fixture.FakeApi();api.handlers['executions/e1']=()async=>throw StateError('Offline evidence');final c=MonitorController(api,fixture.FakeEvents());await c.start();await fixture.flush();
  expect(c.scope.peek()?.project,'demo');expect(c.automation.peek()?.project,'demo');expect(c.notice.peek(),contains('Completion delivery could not be refreshed'));expect(api.posted,isEmpty);await c.dispose();
 });

}
