import '../security/redact.dart';

/// Optional owner-facing prose, separate from the raw review and action scope.
/// It cannot define actions, change option IDs or authorize an operation.
///
/// Every field is optional. Beyond the title, explanation, evidence and
/// options it carries the reviewer's `recommendation` (always presented
/// apart from verified facts), what each option `consequence` is and
/// `authorizes`, what stays `blocked` and what `may_continue`, `references`
/// to the records behind the decision, and `separate_issues` that must not
/// be bundled into the choice.
Map<String,Object?>? validateDecisionSummary(Object? value) {
  if (value==null) return null;
  if (value is! Map) throw ArgumentError('decision_summary must be an object.');
  String field(Map item,String key) {
    final text=item[key];
    if (text!=null && text is! String) throw ArgumentError('decision_summary.$key must be text.');
    return redact((text as String? ?? '').trim());
  }
  final evidence=value['evidence'] ?? const [], options=value['options'] ?? const [];
  if (evidence is! List || evidence.any((x)=>x is! String) || options is! List || options.any((x)=>x is! Map)) throw ArgumentError('decision_summary needs evidence sentences and structured options.');
  List<Map> objects(String key) {
    final v=value[key] ?? const [];
    if (v is! List || v.any((x)=>x is! Map)) throw ArgumentError('decision_summary.$key must be a list of objects.');
    return v.cast<Map>();
  }
  Map<String,Object?>? recommendation;
  final rec=value['recommendation'];
  if (rec is String) {
    recommendation={'text':redact(rec.trim())};
  } else if (rec is Map) {
    recommendation={'text':field(rec,'text'),if(rec['option_id']!=null)'option_id':field(rec,'option_id')};
  } else if (rec!=null) {
    throw ArgumentError('decision_summary.recommendation must be text or an object.');
  }
  if (recommendation!=null && '${recommendation['text']}'.isEmpty) recommendation=null;
  return {
    'title':field(value,'title'),'explanation':field(value,'explanation'),
    'evidence':[for(final sentence in evidence) redact((sentence as String).trim())],
    'options':[for(final option in options.cast<Map>()) {for(final key in ['id','title','description','button_label','consequence','authorizes']) key:field(option,key)}],
    'recommendation':?recommendation,
    'blocked':field(value,'blocked'),'may_continue':field(value,'may_continue'),
    'references':[for(final r in objects('references')) {for(final key in ['label','kind','id']) key:field(r,key)}],
    'separate_issues':[for(final r in objects('separate_issues')) {for(final key in ['title','text']) key:field(r,key)}],
  };
}

/// The owner-facing presentation of decision [d]: the reviewer's structured
/// summary when one was recorded, otherwise plain wording built from the
/// retained operation text, with its limitations stated.
Map<String,Object?> decisionSummary(Map d,Map? review,String category,List<Map> options,{String? retainedTitle}) {
  final Map supplied=review?['decision_summary'] is Map ? review!['decision_summary'] as Map : const {};
  String text(Object? value,String fallback)=>value is String && value.trim().isNotEmpty ? value.trim() : fallback;
  final project='${d['project_name'] ?? d['project']}';
  final choice=category=='judgment' && options.length>=2;
  final evidence=supplied['evidence'];
  final hasEvidence=evidence is List && evidence.whereType<String>().any((s)=>s.trim().isNotEmpty);
  final legacy=supplied.isEmpty;
  final operation='${d['operation'] ?? ''}'.trim();
  final rationale='${review?['note'] ?? ''}'.trim();
  final retained=legacy && operation.isNotEmpty;
  final title=text(supplied['title'],retained && (retainedTitle ?? '').trim().isNotEmpty?retainedTitle!.trim():choice?'Choose a technical direction for $project':'Decide on the proposed operation for $project');
  List<Map> listOf(String key)=>supplied[key] is List ? (supplied[key] as List).whereType<Map>().toList() : const [];
  final rec=supplied['recommendation'];
  return {
    'title':title,
    'explanation':text(supplied['explanation'],category=='protected_operation'?'The reviewer has requested your permission for an operation outside routine development authority.':'The reviewer has requested your choice before dependent work can proceed.'),
    'evidence':hasEvidence
      ? evidence.whereType<String>().where((s)=>s.trim().isNotEmpty).toList()
      : ['A concise evidence summary was not recorded for this decision. Review the original evidence in Technical details before choosing.'],
    'recommendation':rec is Map && '${rec['text'] ?? ''}'.trim().isNotEmpty ? rec : null,
    'options':supplied['options'] is List ? supplied['options'] : const [],
    'blocked':text(supplied['blocked'],''),
    'may_continue':text(supplied['may_continue'],''),
    'references':listOf('references'),
    'separate_issues':listOf('separate_issues'),
    'authorization':category=='judgment'
      ? 'Your choice records a technical direction. Deployment, database changes and other protected operations still require their applicable approval.'
      : 'Authorization applies only to the operation and limits in this decision. It does not mark the work complete or authorize other protected operations.',
    'legacy_fallback':legacy,
    // How the wording was produced, so the screen never presents a retained
    // wall of text as if the Bridge had analyzed it.
    'source':legacy?(retained?'retained_text':'minimal'):'structured',
    'limitations':[
      if(legacy)
        retained
          ? 'This decision was recorded without a structured summary, so the Bridge cannot separate verified facts from the reviewer\'s recommendation or state each choice\'s consequence. The reviewer\'s wording is shown unchanged below.'
          : 'This decision was recorded without a structured summary and without any operation text. Only the technical details are available.',
      if(!legacy && !hasEvidence)
        'The reviewer did not supply an evidence summary for this decision.',
    ],
    if(retained) 'retained':{'operation':operation,if(rationale.isNotEmpty && rationale!=operation) 'rationale':rationale},
  };
}

/// Decorate only actions the authoritative decision already offers. The
/// outcome, option, confirmation and decision version stay unchanged.
Map<String,Object?> decisionAction(Map<String,Object?> action,Map summary,List<Map> options,String category) {
  // Only a `choose` action names an option: an option id may equal an outcome
  // word, and the `defer` action must never inherit the `defer` option's text.
  final outcome=action['outcome'], id=outcome=='choose' ? action['option'] : null;
  final supplied=id==null?null:(summary['options'] as List).whereType<Map>().where((o)=>o['id']==id).firstOrNull;
  final original=id==null?null:options.where((o)=>o['id']==id).firstOrNull;
  String text(Object? value,String fallback)=>value is String && value.trim().isNotEmpty ? value.trim() : fallback;
  final title=switch(outcome) {
    'choose'=>text(original?['label'],'Recorded alternative $id'),
    'approve'=>category=='judgment'?'Accept this technical direction':'Authorize the stated operation',
    'reject'=>'Decline this proposal',
    'close'=>'No longer needed',
    _=>'Decide later',
  };
  return {...action,
    if(text(supplied?['consequence'],'').isNotEmpty) 'consequence':text(supplied?['consequence'],''),
    if(text(supplied?['authorizes'],'').isNotEmpty) 'authorizes':text(supplied?['authorizes'],''),
    'title':outcome=='defer'?'Decide later':text(supplied?['title'],title),
    'description':outcome=='defer'
      ? 'Leave this decision pending. Work that depends on it will wait; unrelated authorized work may continue.'
      : outcome=='close'
      ? 'Retire this decision. Nothing is approved, rejected, authorized or started; it moves to history and the record is kept.'
      : text(supplied?['description'],outcome=='choose' || outcome=='approve' && category=='judgment'?'This records your selection of this technical direction.':outcome=='approve'?'Permit only the operation stated in the original decision, within its recorded limits.':'Decline the stated proposal. Work that does not depend on it may continue.'),
    'label':outcome=='defer'?'Decide later':text(supplied?['button_label'],outcome=='choose'?'Choose: $title':title),
  };
}
