String? savedProject() => null;
void saveProject(String id) {}
Duration? requestBoundOverride() => null;

// Outside a browser (tests) dismissals last until cleared.
final _dismissed = <String>{};
Set<String> dismissedNotices() => {..._dismissed};
void dismissNotice(String id) => _dismissed.add(id);
void clearDismissedNotices() => _dismissed.clear();
