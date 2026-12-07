import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'common.dart';

/// The step only ChatGPT can take, which it does not take on its own: how
/// long it has been waiting and the words to send it. The elapsed time is
/// this page's own clock; nothing is fetched to update it.
class WaitingForChatGpt extends StatefulWidget {
  const WaitingForChatGpt({super.key, this.since, required this.prompt});
  final DateTime? since;
  final String prompt;

  @override
  State<WaitingForChatGpt> createState() => _WaitingForChatGptState();
}

class _WaitingForChatGptState extends State<WaitingForChatGpt> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    if (widget.since != null) {
      _tick = Timer.periodic(
        const Duration(seconds: 30),
        (_) => setState(() {}),
      );
    }
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  static String waited(Duration d) => d.inMinutes < 1
      ? 'less than a minute'
      : d.inMinutes == 1
      ? '1 minute'
      : d.inMinutes < 60
      ? '${d.inMinutes} minutes'
      : '${d.inHours} h ${d.inMinutes % 60} min';

  @override
  Widget build(BuildContext context) {
    final since = widget.since;
    return Column(
      key: const Key('waiting-for-chatgpt'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (since != null)
          paragraph(
            'Waiting for ChatGPT for ${waited(DateTime.now().toUtc().difference(since.toUtc()))}. This page updates by itself as soon as ChatGPT proposes.',
          ),
        if (widget.prompt.isNotEmpty) ...[
          const Text(
            'Send this to ChatGPT:',
            style: TextStyle(fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 4),
          SelectableText(
            widget.prompt,
            key: const Key('chatgpt-prompt'),
            style: const TextStyle(height: 1.4),
          ),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              key: const Key('copy-chatgpt-prompt'),
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: widget.prompt));
                if (!context.mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('Copied. Paste it into ChatGPT.')),
                );
              },
              icon: const Icon(Icons.copy, size: 16),
              label: const Text('Copy for ChatGPT'),
            ),
          ),
        ],
      ],
    );
  }
}
