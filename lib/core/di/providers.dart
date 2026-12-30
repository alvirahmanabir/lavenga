import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/local/local_store.dart';
import '../../data/mock/mock_account_repositories.dart';
import '../../data/mock/mock_booking_repository.dart';
import '../../data/mock/mock_catalogue_repositories.dart';
import '../../data/mock/mock_context.dart';
import '../../data/mock/mock_database.dart';
import '../../data/mock/mock_engagement_repositories.dart';
import '../../data/mock/mock_payment_refund_repositories.dart';
import '../../data/mock/mock_stats_repositories.dart';
import '../../data/supabase/image_upload_service.dart';
import '../../data/supabase/supabase_account_repositories.dart';
import '../../data/supabase/supabase_auth_repository.dart';
import '../../data/supabase/supabase_engagement_repositories.dart';
import '../../data/supabase/supabase_booking_repositories.dart';
import '../../data/supabase/supabase_catalogue_repositories.dart';
import '../../data/supabase/supabase_support_repository.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../config/app_env.dart';
import '../../domain/repositories/account_repositories.dart';
import '../../domain/repositories/booking_repositories.dart';
import '../../domain/repositories/catalogue_repositories.dart';
import '../../domain/repositories/engagement_repositories.dart';
import '../clock/clock.dart';

/// Overridden in main() / tests with real instances.
final localStoreProvider = Provider<LocalStore>((ref) => MemoryLocalStore());
final databaseProvider = Provider<MockDatabase>(
  (ref) => throw UnimplementedError('databaseProvider must be overridden'),
);

/// Simulated network latency; tests override with Duration.zero.
final mockLatencyProvider = Provider<Duration>((ref) => const Duration(milliseconds: 80));

/// Bumped after every mock mutation. Data providers watch it so every screen
/// refreshes. With Supabase, Realtime events become refresh signals the same
/// way (re-fetch authoritative records after an event).
class DbVersionNotifier extends Notifier<int> {
  @override
  int build() => 0;
  void bump() => state++;
}

final dbVersionProvider = NotifierProvider<DbVersionNotifier, int>(DbVersionNotifier.new);

final mockContextProvider = Provider<MockContext>((ref) => MockContext(
      db: ref.watch(databaseProvider),
      clock: ref.watch(clockProvider),
      latency: ref.watch(mockLatencyProvider),
      onChange: () => ref.read(dbVersionProvider.notifier).bump(),
    ));

// ---- Repository bindings: the ONE place mocks are chosen. ---------------
// Swap each for a Supabase-backed implementation later; UI is unaffected.
// Auth, complaints/chat and image upload use Supabase when SUPABASE_URL/ANON_KEY are
// provided; everything else is still mock data (see docs/IMPLEMENTATION_REPORT.md).
final authRepositoryProvider = Provider<AuthRepository>((ref) => AppEnv.useSupabase
    ? SupabaseAuthRepository(Supabase.instance.client)
    : MockAuthRepository(ref.watch(mockContextProvider)));
final imageUploadServiceProvider = Provider<ImageUploadService>((ref) =>
    AppEnv.useSupabase ? SupabaseImageUploadService(Supabase.instance.client) : MockImageUploadService());
final userRepositoryProvider = Provider<UserRepository>((ref) => AppEnv.useSupabase
    ? SupabaseUserRepository(Supabase.instance.client, onChange: () => ref.read(dbVersionProvider.notifier).bump())
    : MockUserRepository(ref.watch(mockContextProvider)));
final studioRepositoryProvider = Provider<StudioRepository>((ref) => AppEnv.useSupabase
    ? SupabaseStudioRepository(Supabase.instance.client, onChange: () => ref.read(dbVersionProvider.notifier).bump())
    : MockStudioRepository(ref.watch(mockContextProvider)));
final spaceRepositoryProvider = Provider<SpaceRepository>((ref) => AppEnv.useSupabase
    ? SupabaseSpaceRepository(Supabase.instance.client, ref.watch(clockProvider), onChange: () => ref.read(dbVersionProvider.notifier).bump())
    : MockSpaceRepository(ref.watch(mockContextProvider)));
final favoriteRepositoryProvider = Provider<FavoriteRepository>((ref) => AppEnv.useSupabase
    ? SupabaseFavoriteRepository(Supabase.instance.client, onChange: () => ref.read(dbVersionProvider.notifier).bump())
    : MockFavoriteRepository(ref.watch(mockContextProvider)));
final bookingRepositoryProvider = Provider<BookingRepository>((ref) => AppEnv.useSupabase
    ? SupabaseBookingRepository(Supabase.instance.client, onChange: () => ref.read(dbVersionProvider.notifier).bump())
    : MockBookingRepository(ref.watch(mockContextProvider)));
final paymentRepositoryProvider = Provider<PaymentRepository>((ref) => AppEnv.useSupabase
    ? SupabasePaymentRepository(Supabase.instance.client, onChange: () => ref.read(dbVersionProvider.notifier).bump())
    : MockPaymentRepository(ref.watch(mockContextProvider)));
final refundRepositoryProvider = Provider<RefundRepository>((ref) => AppEnv.useSupabase
    ? SupabaseRefundRepository(Supabase.instance.client, onChange: () => ref.read(dbVersionProvider.notifier).bump())
    : MockRefundRepository(ref.watch(mockContextProvider)));
final discountRepositoryProvider = Provider<DiscountRepository>((ref) => AppEnv.useSupabase
    ? SupabaseDiscountRepository(Supabase.instance.client, onChange: () => ref.read(dbVersionProvider.notifier).bump())
    : MockDiscountRepository(ref.watch(mockContextProvider)));
final reviewRepositoryProvider = Provider<ReviewRepository>((ref) => AppEnv.useSupabase
    ? SupabaseReviewRepository(Supabase.instance.client, ref.watch(bookingRepositoryProvider), onChange: () => ref.read(dbVersionProvider.notifier).bump())
    : MockReviewRepository(ref.watch(mockContextProvider)));
final supportRepositoryProvider = Provider<SupportRepository>((ref) => AppEnv.useSupabase
    ? SupabaseSupportRepository(Supabase.instance.client)
    : MockSupportRepository(ref.watch(mockContextProvider)));
final notificationRepositoryProvider = Provider<NotificationRepository>((ref) => AppEnv.useSupabase
    ? SupabaseNotificationRepository(Supabase.instance.client, onChange: () => ref.read(dbVersionProvider.notifier).bump())
    : MockNotificationRepository(ref.watch(mockContextProvider)));
final managerRepositoryProvider = Provider<ManagerRepository>((ref) => AppEnv.useSupabase
    ? SupabaseManagerRepository(ref.watch(statsSnapshotProvider))
    : MockManagerRepository(ref.watch(mockContextProvider)));
final adminRepositoryProvider = Provider<AdminRepository>((ref) => AppEnv.useSupabase
    ? SupabaseAdminRepository(Supabase.instance.client, ref.watch(statsSnapshotProvider), onChange: () => ref.read(dbVersionProvider.notifier).bump())
    : MockAdminRepository(ref.watch(mockContextProvider)));

/// Loader for dashboards/reports in backend mode (computed from rows the signed-in user may read).
final statsSnapshotProvider = Provider<StatsSnapshot>((ref) => StatsSnapshot(
      bookings: ref.watch(bookingRepositoryProvider),
      payments: ref.watch(paymentRepositoryProvider),
      refunds: ref.watch(refundRepositoryProvider),
      support: ref.watch(supportRepositoryProvider),
      spaces: ref.watch(spaceRepositoryProvider),
      studios: ref.watch(studioRepositoryProvider),
      users: ref.watch(userRepositoryProvider),
      clock: ref.watch(clockProvider),
    ));
