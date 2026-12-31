import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/theme.dart';
import '../data/providers.dart';
import 'widgets/common.dart';

/// Stands in for the app while a kept session is checked with the server, and
/// says so when the server cannot be reached. No screen is built before that.
class SessionCheck extends ConsumerWidget {
  const SessionCheck({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final kept = ref.watch(sessionProvider.select((s) => s.kept));
    if (kept == null) return child;
    return AmbientBackground(
      child: Scaffold(
        body: SafeArea(
          child: Center(child: kept == KeptSession.unreachable ? const _Unreachable() : const Loading()),
        ),
      ),
    );
  }
}

class _Unreachable extends ConsumerWidget {
  const _Unreachable();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final session = ref.read(sessionProvider.notifier);
    return SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.wifi_off_rounded, size: 48, color: Brand.txt3),
          const SizedBox(height: 14),
          Text('Cannot reach the server', textAlign: TextAlign.center, style: display(size: 22)),
          const SizedBox(height: 8),
          Text(
            'You are still signed in. The app opens by itself once the server answers.',
            textAlign: TextAlign.center,
            style: body(size: 13.5, color: Brand.txt3),
          ),
          const SizedBox(height: 22),
          RibbonButton(label: 'Try again', icon: Icons.refresh_rounded, onPressed: session.retryRestore),
          const SizedBox(height: 10),
          TextButton(onPressed: session.signOut, child: const Text('Sign in as someone else')),
        ]),
      ),
    );
  }
}
