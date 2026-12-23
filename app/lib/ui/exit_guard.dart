/// Asks before Android's Back closes the app.
///
/// For the screens the app can be left from: the note list and onboarding.
/// Only Android has a system Back that ends an app, so everywhere else this
/// leaves Back as it was.
library;

import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, kIsWeb, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

class ExitGuard extends StatelessWidget {
  const ExitGuard({
    super.key,
    this.holdsBack = false,
    this.onBack,
    required this.child,
  });

  /// Whether Back means something on this screen right now, on every
  /// platform: a search to close, a selection to let go of.
  final bool holdsBack;

  /// Do what Back means here, and say whether it meant anything. Asked before
  /// the question about leaving, so that Back always undoes the last thing
  /// opened first.
  final bool Function()? onBack;

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final leavesApp =
        !kIsWeb &&
        defaultTargetPlatform == TargetPlatform.android &&
        (ModalRoute.of(context)?.isFirst ?? false);
    return PopScope(
      canPop: !holdsBack && !leavesApp,
      onPopInvokedWithResult: (didPop, result) async {
        if (didPop || (onBack?.call() ?? false) || !leavesApp) return;
        if (await _confirmExit(context)) await SystemNavigator.pop();
      },
      child: child,
    );
  }
}

Future<bool> _confirmExit(BuildContext context) async {
  final exit = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      key: const Key('exit-dialog'),
      title: const Text('Exit EasyNotes?'),
      content: const Text('Your notes are saved on this device.'),
      actions: [
        TextButton(
          key: const Key('exit-cancel'),
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          key: const Key('exit-confirm'),
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('Exit'),
        ),
      ],
    ),
  );
  return exit ?? false;
}
