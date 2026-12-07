import 'package:flutter/material.dart';

/// Renders the Markdown subset recorded reports use (headings, bullets, numbered items, fenced code,
/// **bold** and `code`) as readable, selectable text. Anything else is shown as ordinary text.
class MarkdownText extends StatelessWidget {
  const MarkdownText(this.source, {super.key});
  final String source;
  static final _inline = RegExp(r'\*\*(.+?)\*\*|`([^`]+)`');
  static TextSpan span(String s) {
    final spans = <InlineSpan>[];
    var at = 0;
    for (final m in _inline.allMatches(s)) {
      if (m.start > at) spans.add(TextSpan(text: s.substring(at, m.start)));
      if (m.group(1) != null) {
        spans.add(
          TextSpan(
            text: m.group(1),
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
        );
      } else {
        spans.add(
          TextSpan(
            text: m.group(2),
            style: const TextStyle(
              fontFamily: 'monospace',
              fontSize: 13,
              backgroundColor: Color(0xff25323a),
            ),
          ),
        );
      }
      at = m.end;
    }
    if (at < s.length) spans.add(TextSpan(text: s.substring(at)));
    return TextSpan(children: spans);
  }

  @override
  Widget build(BuildContext context) {
    final lines = source.replaceAll('\r\n', '\n').split('\n'),
        out = <Widget>[],
        para = <String>[];
    void flush() {
      if (para.isNotEmpty) {
        out.add(
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Text.rich(
              span(para.join(' ')),
              style: const TextStyle(height: 1.55),
            ),
          ),
        );
        para.clear();
      }
    }

    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      if (line.trimLeft().startsWith('```')) {
        flush();
        final code = <String>[];
        i++;
        while (i < lines.length && !lines[i].trimLeft().startsWith('```')) {
          code.add(lines[i]);
          i++;
        }
        out.add(
          Container(
            width: double.infinity,
            margin: const EdgeInsets.only(bottom: 10),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: const Color(0xff0f1519),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: const Color(0xff34414b)),
            ),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Text(
                code.join('\n'),
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 13,
                  height: 1.45,
                ),
              ),
            ),
          ),
        );
        continue;
      }
      final h = RegExp(r'^(#{1,6})\s+(.*)$').firstMatch(line),
          b = RegExp(r'^(\s*)([-*]|\d+[.)])\s+(.*)$').firstMatch(line);
      if (h != null) {
        flush();
        out.add(
          Padding(
            padding: const EdgeInsets.only(top: 6, bottom: 6),
            child: Text.rich(
              span(h.group(2)!),
              style: TextStyle(
                fontSize: h.group(1)!.length == 1
                    ? 20
                    : h.group(1)!.length == 2
                    ? 17
                    : 15,
                fontWeight: FontWeight.w700,
                height: 1.35,
              ),
            ),
          ),
        );
      } else if (b != null) {
        flush();
        final marker = b.group(2)!.length > 1 ? b.group(2)! : '•';
        out.add(
          Padding(
            padding: EdgeInsets.only(left: b.group(1)!.length * 8.0, bottom: 6),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 26,
                  child: Text(marker, style: const TextStyle(height: 1.55)),
                ),
                Expanded(
                  child: Text.rich(
                    span(b.group(3)!),
                    style: const TextStyle(height: 1.55),
                  ),
                ),
              ],
            ),
          ),
        );
      } else if (line.trim().isEmpty) {
        flush();
      } else {
        para.add(line.trim());
      }
    }
    flush();
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: out);
  }
}
