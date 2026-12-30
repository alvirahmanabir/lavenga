import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'core/router/app_router.dart';
import 'data/supabase/realtime_bridge.dart';
import 'core/theme/app_theme.dart';
import 'core/theme/responsive_text.dart';

class LavengaApp extends ConsumerWidget {
  const LavengaApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(realtimeBridgeProvider);
    return MaterialApp.router(
      title: 'Lavenga',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light(),
      routerConfig: ref.watch(routerProvider),
      builder: (context, child) => FluidText(child: child ?? const SizedBox.shrink()),
    );
  }
}
