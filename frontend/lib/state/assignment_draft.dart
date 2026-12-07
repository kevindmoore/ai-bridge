class AssignmentDraft {
  const AssignmentDraft(this.objective, this.criteria, this.reasons);
  final String objective, criteria;
  final Map<String, String> reasons;
  static String label(String s) => s
      .replaceFirst(RegExp(r'^\d+[.)]\s*'), '')
      .replaceAll('**', '')
      .replaceFirst(RegExp(r':\s*$'), '')
      .trim()
      .toLowerCase();
  static String? kind(String s) {
    final name = label(s)
        .replaceFirst(
          RegExp(r'^workstream\s+[a-z0-9]+\s*[—–:-]\s*', caseSensitive: false),
          '',
        )
        .replaceFirst(RegExp(r'^final(?: milestone)?\s+'), '');
    if (RegExp(r'^(primary )?objective$').hasMatch(name)) return 'objective';
    if (RegExp(
      r'^(?:(?:measurable )?acceptance[ _-]criteria|acceptance (?:and rollback|requirements)|success criteria|definition of done|completion criteria|exit criteria)$',
    ).hasMatch(name)) {
      return 'criteria';
    }
    return null;
  }

  static List<String> requirements(String value) {
    final result = <String>[];
    final item = RegExp(r'^\s*(?:[-*+]|\d+[.)])\s+(?:\[[ xX]\]\s*)?');
    for (final line in value.split('\n')) {
      if (line.trim().isEmpty ||
          RegExp(
            r'^Acceptance requires:\s*$',
            caseSensitive: false,
          ).hasMatch(line)) {
        continue;
      }
      if (RegExp(r'^\S').hasMatch(line) && item.hasMatch(line)) {
        result.add(line.replaceFirst(item, ''));
      } else {
        return [];
      }
    }
    return result;
  }

  static AssignmentDraft extract(String value) {
    final found = <String, List<_Section>>{'objective': [], 'criteria': []};
    _Section? section;
    String? fence;
    final headings = <(int, bool)>[];
    final seen = <String>{};
    void save() {
      if (section != null) {
        section!.value = section!.lines.join('\n').trim();
        if (section!.value.isNotEmpty &&
            !RegExp(
              r'^(?:tbd|tbc|to be (?:determined|defined))\.?$',
              caseSensitive: false,
            ).hasMatch(section!.value)) {
          found[section!.key]!.add(section!);
        }
      }
      section = null;
    }

    for (final line in value.replaceAll(RegExp(r'\r\n?'), '\n').split('\n')) {
      final fm = RegExp(r'^\s{0,3}(`{3,}|~{3,})').firstMatch(line);
      if (fm != null) {
        final code = fm[1]!;
        if (fence == null) {
          fence = code;
        } else if (code[0] == fence[0] && code.length >= fence.length) {
          fence = null;
        }
        section?.lines.add(line);
        continue;
      }
      if (fence != null) {
        section?.lines.add(line);
        continue;
      }
      final h = RegExp(r'^\s{0,3}(#{1,6})\s+(.+?)\s*#*\s*$').firstMatch(line);
      if (h != null) {
        final depth = h[1]!.length, name = label(h[2]!);
        while (headings.isNotEmpty && headings.last.$1 >= depth) {
          headings.removeLast();
        }
        final scoped =
            RegExp(
              r'^workstream\s+[a-z0-9]+\s*[—–:-]\s*',
              caseSensitive: false,
            ).hasMatch(name) ||
            headings.any((h) => h.$2);
        headings.add((depth, scoped));
        final key = kind(name);
        if (section?.key == 'criteria' &&
            section!.depth > 0 &&
            key == 'criteria' &&
            depth > section!.depth) {
          section!.lines.add(line);
          continue;
        }
        if (section != null &&
            (section!.depth == 0 ||
                depth <= section!.depth ||
                section!.key == 'criteria' &&
                    RegExp(
                      r'^(?:restrictions|constraints|deliverables|rollback(?: plan| conditions)?|non-goals)$',
                    ).hasMatch(name))) {
          save();
        }
        if (key != null) {
          save();
          seen.add(key);
          section = _Section(
            key,
            depth,
            scoped: scoped,
            heading: true,
            canonical: RegExp(
              r'^(?:final(?: milestone)? )?(?:measurable )?acceptance[ _-]criteria$',
            ).hasMatch(name),
            finalSection: RegExp(r'^final(?: milestone)? ').hasMatch(name),
          );
        } else {
          section?.lines.add(line);
        }
        continue;
      }
      final inline = RegExp(
        r'^\s*(?:[-*]\s+)?(?:\*\*)?([^:]+?)(?:\*\*)?\s*:(?:\*\*)?\s*(.*)$',
      ).firstMatch(line);
      final key = inline == null ? null : kind(inline[1]!);
      if (key != null) {
        save();
        seen.add(key);
        final v = inline![2]!.trim();
        section = _Section(key, 0);
        if (!['|', '>'].contains(v)) section!.lines.add(v);
        if (key == 'objective' && v.isNotEmpty) save();
      } else if (section?.depth == 0 &&
          RegExp(r'^[A-Za-z][A-Za-z _-]*:\s*.*$').hasMatch(line)) {
        save();
      } else {
        section?.lines.add(line);
      }
    }
    save();
    final selected = <String, String>{};
    final reasons = <String, String>{};
    for (final key in found.keys) {
      final entries = found[key]!;
      final distinct = {for (final e in entries) e.value: e}.values.toList();
      _Section? chosen = distinct.length == 1 ? distinct.first : null;
      if (key == 'criteria' && distinct.length > 1) {
        final last = entries.last, items = requirements(entries.last.value);
        if (items.isNotEmpty &&
            distinct.where((e) => e.value != last.value).every((e) {
              final prior = requirements(e.value);
              var index = 0;
              for (final item in prior) {
                final at = items.indexOf(item, index);
                if (at < 0) return false;
                index = at + 1;
              }
              final same =
                  prior.length == items.length &&
                  List.generate(
                    prior.length,
                    (i) => prior[i] == items[i],
                  ).every((v) => v);
              return prior.isNotEmpty &&
                  (same ||
                      last.heading &&
                          last.canonical &&
                          !last.scoped &&
                          e.heading &&
                          (last.finalSection ||
                              e.scoped ||
                              e.depth > last.depth));
            })) {
          chosen = last;
        }
      }
      selected[key] = chosen?.value ?? '';
      if (chosen == null) {
        reasons[key] = distinct.length > 1
            ? 'Conflicting $key sections need your choice; no requirement was dropped.'
            : seen.contains(key)
            ? 'The $key section is empty or undecided.'
            : 'No recognized $key heading was found.';
      }
    }
    return AssignmentDraft(
      selected['objective']!,
      selected['criteria']!,
      reasons,
    );
  }
}

class _Section {
  _Section(
    this.key,
    this.depth, {
    this.scoped = false,
    this.heading = false,
    this.canonical = false,
    this.finalSection = false,
  });
  final String key;
  final int depth;
  final bool scoped, heading, canonical, finalSection;
  final lines = <String>[];
  String value = '';
}
