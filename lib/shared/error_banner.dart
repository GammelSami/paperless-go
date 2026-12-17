import 'package:flutter/material.dart';

int _bannerSeq = 0;

/// Fork: errors show at the top of the screen, away from the thumb zone.
/// Success needs no message at all. Hides itself after a few seconds without
/// letting an older banner's timer dismiss a newer banner.
void showErrorBanner(
  BuildContext context,
  String message, {
  String? actionLabel,
  VoidCallback? onAction,
}) {
  final seq = ++_bannerSeq;
  final messenger = ScaffoldMessenger.of(context);
  messenger
    ..hideCurrentMaterialBanner()
    ..showMaterialBanner(
      MaterialBanner(
        content: Text(message),
        leading: Icon(
          Icons.error_outline,
          color: Theme.of(context).colorScheme.error,
        ),
        actions: [
          if (actionLabel != null && onAction != null)
            TextButton(
              onPressed: () {
                messenger.hideCurrentMaterialBanner();
                onAction();
              },
              child: Text(actionLabel),
            ),
          TextButton(
            onPressed: messenger.hideCurrentMaterialBanner,
            child: const Text('OK'),
          ),
        ],
      ),
    );
  Future.delayed(const Duration(seconds: 6), () {
    if (_bannerSeq == seq && messenger.mounted) {
      messenger.hideCurrentMaterialBanner();
    }
  });
}
