import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/config/app_env.dart';
import '../../core/di/providers.dart';

/// Turns Supabase Realtime change events into refresh signals: every data provider
/// watches [dbVersionProvider], so a chat message or status change re-fetches the
/// authoritative rows (RLS still decides what each user may see).
final realtimeBridgeProvider = Provider<void>((ref) {
  if (!AppEnv.useSupabase) return;
  final client = Supabase.instance.client;
  void bump(PostgresChangePayload _) => ref.read(dbVersionProvider.notifier).bump();
  final channel = client.channel('lavenga-changes');
  for (final table in const ['support_messages', 'support_tickets', 'notifications', 'bookings', 'refund_requests']) {
    channel.onPostgresChanges(event: PostgresChangeEvent.all, schema: 'public', table: table, callback: bump);
  }
  channel.subscribe();
  ref.onDispose(() => client.removeChannel(channel));
});
