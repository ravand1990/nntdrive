import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Presentation only. The listing owns the draft, admission token and write.
class InlineRenameEditor extends StatelessWidget {
  const InlineRenameEditor({
    super.key,
    required this.controller,
    required this.focus,
    required this.saving,
    required this.error,
    required this.onSave,
    required this.onCancel,
  });
  final TextEditingController controller;
  final FocusNode focus;
  final bool saving;
  final String? error;
  final VoidCallback onSave, onCancel;

  @override
  Widget build(BuildContext context) => Focus(
    onKeyEvent: (_, event) {
      if (event is KeyDownEvent &&
          event.logicalKey == LogicalKeyboardKey.escape) {
        onCancel();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    },
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          key: const ValueKey('inline-rename-name'),
          controller: controller,
          focusNode: focus,
          autofocus: true,
          enabled: !saving,
          textInputAction: TextInputAction.done,
          decoration: const InputDecoration(
            labelText: 'Name',
            border: OutlineInputBorder(),
          ),
          onSubmitted: (_) => onSave(),
        ),
        if (error != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Semantics(
              liveRegion: true,
              child: Text(
                error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
          ),
        Wrap(
          spacing: 8,
          children: [
            TextButton(
              onPressed: saving ? null : onSave,
              style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
              child: Text(saving ? 'Saving…' : 'Save'),
            ),
            TextButton(
              onPressed: onCancel,
              style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
              child: const Text('Cancel'),
            ),
          ],
        ),
      ],
    ),
  );
}
