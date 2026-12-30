import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/clock/clock.dart';
import '../../core/errors/app_failure.dart';
import '../../core/money/money.dart';
import '../../domain/enums.dart';
import '../../domain/models/promo_social.dart';
import '../../domain/models/user.dart';
import '../../domain/repositories/account_repositories.dart';
import '../../domain/repositories/booking_repositories.dart';
import '../../domain/repositories/catalogue_repositories.dart';
import '../../domain/repositories/engagement_repositories.dart';
import '../local/local_store.dart';
import '../mock/mock_context.dart';
import '../mock/mock_database.dart';
import '../mock/mock_stats_repositories.dart';
import 'supabase_mappers.dart';

Future<T> _guard<T>(Future<T> Function() run) async {
  try {
    return await run();
  } catch (e) {
    throw mapBackendError(e);
  }
}

Future<T> _write<T>(void Function()? onChange, Future<T> Function() run) async {
  final out = await _guard(run);
  onChange?.call();
  return out;
}

DateTime _d(Object? v) => DateTime.parse(v as String).toUtc();
Money _m(Object? v) => Money.fromMinor((v as num).toInt());

class SupabaseUserRepository implements UserRepository {
  SupabaseUserRepository(this._db, {this.onChange});
  final SupabaseClient _db;
  final void Function()? onChange;

  Future<AppUser> _hydrate(Map<String, dynamic> p) async {
    final id = p['id'] as String;
    final role = p['role'] as String;
    Map<String, dynamic>? customer;
    Map<String, dynamic>? mgr;
    var studios = <String>[];
    if (role == 'customer') {
      customer = await _db.from('staff_customer_profiles').select().eq('user_id', id).maybeSingle();
      customer ??= id == _db.auth.currentUser?.id ? await _db.from('my_customer_profile').select().maybeSingle() : null;
    } else if (role == 'manager') {
      mgr = await _db.from('manager_profiles').select().eq('user_id', id).maybeSingle();
      if (mgr != null) {
        studios = [for (final r in await _db.from('manager_studios').select('studio_id').eq('user_id', id)) r['studio_id'] as String];
      }
    }
    return userFromRows(p, customer: customer, manager: mgr, studioIds: studios);
  }

  @override
  Future<AppUser> getUser(String id) => _guard(() async {
        final p = await _db.from('profiles').select().eq('id', id).maybeSingle();
        if (p == null) throw const NotFoundFailure('account');
        return _hydrate(p);
      });

  @override
  Future<List<AppUser>> listUsers({UserRole? role, String? query}) => _guard(() async {
        var q = _db.from('profiles').select();
        if (role != null) q = q.eq('role', role.name);
        final rows = await q.order('created_at', ascending: false).limit(500);
        final users = [for (final r in rows) await _hydrate(r)];
        final text = (query ?? '').trim().toLowerCase();
        if (text.isEmpty) return users;
        return users
            .where((u) => [u.fullName, u.email ?? '', u.phone ?? ''].join(' ').toLowerCase().contains(text))
            .toList();
      });

  @override
  Future<AppUser> updateCustomerProfile(
    String userId, {
    String? fullName,
    String? extraContact,
    String? address,
    Gender? gender,
    DateTime? dateOfBirth,
    String? avatarUrl,
  }) =>
      _write(onChange, () async {
        await _db.rpc('update_my_profile', params: {
          'p_full_name': fullName,
          'p_extra_contact': extraContact,
          'p_address': address,
          'p_gender': gender?.name,
          'p_dob': dateOfBirth == null ? null : dateOfBirth.toIso8601String().substring(0, 10),
          'p_avatar_url': avatarUrl,
        });
        return getUser(userId);
      });

  /// Supabase Auth owns the password. The current one is re-checked by signing in again.
  @override
  Future<void> changePassword(String userId, {required String current, required String next}) => _guard(() async {
        if (next.length < 8) throw const ValidationFailure('Password must be at least 8 characters');
        final me = _db.auth.currentUser;
        if (me == null) throw const SessionExpired();
        final ident = me.email ?? me.phone;
        if (ident == null) throw const ValidationFailure('This account has no sign-in identifier');
        try {
          await _db.auth.signInWithPassword(email: me.email, phone: me.email == null ? me.phone : null, password: current);
        } on AuthException {
          throw const ValidationFailure('Your current password is incorrect', field: 'current');
        }
        await _db.auth.updateUser(UserAttributes(password: next));
      });

  @override
  Future<void> setNotificationPrefs(String userId, Map<String, bool> prefs) =>
      _write(onChange, () async => _db.from('profiles').update({'notification_prefs': prefs}).eq('id', userId));

  /// Creating or editing a login needs the Auth admin API, so it runs in the admin-users Edge Function.
  @override
  Future<AppUser> saveUser(AppUser user, {required AppUser actor}) => _write(onChange, () async {
        final exists = user.id != 'new' && await _db.from('profiles').select('id').eq('id', user.id).maybeSingle() != null;
        final res = await _db.functions.invoke('admin-users', body: exists
            ? {'action': 'update', 'user_id': user.id, 'full_name': user.fullName, 'email': user.email, 'phone': user.phone}
            : {
                'action': 'create',
                'full_name': user.fullName,
                'email': user.email,
                'phone': user.phone,
                'password': user.password,
                'studio_ids': user.manager?.studioIds ?? const <String>[],
                'permissions': [for (final p in user.manager?.permissions ?? const <StaffPermission>{}) snake(p.name)],
              });
        final id = exists ? user.id : (res.data as Map)['user_id'] as String;
        return getUser(id);
      });

  @override
  Future<AppUser> setAccountStatus(String userId, AccountStatus status, {required AppUser actor, String? reason}) =>
      _write(onChange, () async {
        await _db.rpc('admin_set_account_status', params: {'p_user': userId, 'p_status': snake(status.name), 'p_reason': reason});
        return getUser(userId);
      });

  @override
  Future<AppUser> setCustomerDiscount(String userId, int basisPoints, {required AppUser actor}) => _write(onChange, () async {
        await _db.rpc('admin_set_customer_discount', params: {'p_user': userId, 'p_bp': basisPoints});
        return getUser(userId);
      });

  @override
  Future<AppUser> setManagerAccess(
    String userId, {
    required List<String> studioIds,
    required Set<StaffPermission> permissions,
    required AppUser actor,
  }) =>
      _write(onChange, () async {
        await _db.rpc('admin_set_manager_access', params: {
          'p_user': userId,
          'p_studios': studioIds,
          'p_permissions': [for (final p in permissions) snake(p.name)],
        });
        return getUser(userId);
      });

  @override
  Future<CustomerSummary> customerSummary(String userId) => _guard(() async {
        final bookings = await _db.from('bookings').select('id, status, total').eq('customer_id', userId);
        final pays = await _db.from('payments').select('id, booking_id').eq('customer_id', userId);
        final payIds = [for (final p in pays) p['id'] as String];
        final txs = payIds.isEmpty
            ? <Map<String, dynamic>>[]
            : await _db.from('payment_transactions_safe').select('payment_id, amount, status').inFilter('payment_id', payIds);
        final bookingOfPayment = {for (final p in pays) p['id'] as String: p['booking_id'] as String};
        final paidByBooking = <String, Money>{};
        var paid = Money.zero;
        for (final t in txs.where((t) => t['status'] == 'verified')) {
          paid += _m(t['amount']);
          final b = bookingOfPayment[t['payment_id']]!;
          paidByBooking[b] = (paidByBooking[b] ?? Money.zero) + _m(t['amount']);
        }
        final bookingIds = [for (final b in bookings) b['id'] as String];
        final refunds = bookingIds.isEmpty
            ? <Map<String, dynamic>>[]
            : await _db.from('refund_requests_visible').select('id').inFilter('booking_id', bookingIds);
        final refundIds = [for (final r in refunds) r['id'] as String];
        final rtx = refundIds.isEmpty
            ? <Map<String, dynamic>>[]
            : await _db.from('refund_transactions').select('amount, status').inFilter('refund_id', refundIds);
        var refunded = Money.zero;
        for (final t in rtx.where((t) => t['status'] == 'verified')) {
          refunded += _m(t['amount']);
        }
        var outstanding = Money.zero;
        for (final b in bookings) {
          if (const {'cancelled', 'rejected', 'expired'}.contains(b['status'])) continue;
          final due = _m(b['total']) - (paidByBooking[b['id']] ?? Money.zero);
          if (due.isPositive) outstanding += due;
        }
        final reviews = await _db.from('public_reviews').select('id').eq('customer_id', userId);
        final tickets = await _db.from('support_tickets').select('id').eq('customer_id', userId);
        return CustomerSummary(
          bookings: bookings.length,
          lifetimeSpend: (paid - refunded).clampMin(Money.zero),
          refunded: refunded,
          outstanding: outstanding,
          reviews: reviews.length,
          tickets: tickets.length,
        );
      });
}

/// Dashboards and reports are computed from the rows the signed-in staff member is allowed to read
/// (row-level security does the scoping), using the same calculation engine as the demo mode.
/// Limit: the most recent 500 bookings/payments/refunds are considered.
class StatsSnapshot {
  const StatsSnapshot({
    required this.bookings,
    required this.payments,
    required this.refunds,
    required this.support,
    required this.spaces,
    required this.studios,
    required this.users,
    required this.clock,
  });
  final BookingRepository bookings;
  final PaymentRepository payments;
  final RefundRepository refunds;
  final SupportRepository support;
  final SpaceRepository spaces;
  final StudioRepository studios;
  final UserRepository users;
  final Clock clock;

  Future<MockContext> load(AppUser actor) async {
    final db = MockDatabase(MemoryLocalStore());
    db.bookings = await bookings.search(const BookingFilter(), actor: actor);
    db.payments = await payments.listForStaff(actor: actor);
    db.refunds = await refunds.listForStaff(actor: actor);
    db.tickets = await support.listForStaff(actor: actor);
    db.spaces = await spaces.listSpaces(const SpaceQuery(includeInactive: true));
    db.studios = await studios.listStudios(includeArchived: true);
    db.users = actor.isAdmin ? await users.listUsers() : [actor];
    if (!db.users.any((u) => u.id == actor.id)) db.users = [...db.users, actor];
    return MockContext(db: db, clock: clock, onChange: () {}, latency: Duration.zero);
  }
}

class SupabaseManagerRepository implements ManagerRepository {
  SupabaseManagerRepository(this._snap);
  final StatsSnapshot _snap;

  @override
  Future<DashboardStats> dashboard(AppUser actor, {DateTime? from, DateTime? to}) => _guard(() async =>
      MockManagerRepository(await _snap.load(actor)).dashboard(actor, from: from, to: to));

  @override
  Future<ReportData> report(AppUser actor, ReportKind kind, {DateTime? from, DateTime? to}) => _guard(() async =>
      MockManagerRepository(await _snap.load(actor)).report(actor, kind, from: from, to: to));
}

class SupabaseAdminRepository implements AdminRepository {
  SupabaseAdminRepository(this._db, this._snap, {this.onChange});
  final SupabaseClient _db;
  final StatsSnapshot _snap;
  final void Function()? onChange;

  @override
  Future<DashboardStats> dashboard(AppUser actor, {DateTime? from, DateTime? to}) => _guard(() async =>
      MockAdminRepository(await _snap.load(actor)).dashboard(actor, from: from, to: to));

  @override
  Future<ReportData> report(AppUser actor, ReportKind kind, {DateTime? from, DateTime? to}) => _guard(() async =>
      MockAdminRepository(await _snap.load(actor)).report(actor, kind, from: from, to: to));

  @override
  Future<List<AuditLog>> auditLogs({bool sensitiveOnly = false, UserRole? role, bool loginsOnly = false}) => _guard(() async {
        var q = _db.from('audit_logs').select();
        if (sensitiveOnly) q = q.eq('sensitive', true);
        if (role != null) q = q.eq('actor_role', role.name);
        q = loginsOnly ? q.eq('action', 'login') : q.neq('action', 'login');
        final rows = await q.order('at', ascending: false).limit(300);
        return [
          for (final r in rows)
            AuditLog(
              id: '${r['id']}',
              actorId: r['actor_id'] as String? ?? '',
              actorName: r['actor_name'] as String? ?? 'System',
              actorRole: UserRole.values.asNameMap()[r['actor_role']] ?? UserRole.admin,
              action: r['action'] as String,
              target: r['target'] as String? ?? '',
              detail: r['detail'] as String?,
              sensitive: r['sensitive'] as bool? ?? false,
              at: _d(r['at']),
            ),
        ];
      });

  @override
  Future<PlatformSettings> getSettings() => _guard(() async {
        final s = await _db.from('platform_settings').select().single();
        final texts = Map<String, dynamic>.from(s['policy_texts'] as Map? ?? const {});
        const d = PlatformSettings();
        final banners = await _db.from('banners').select().order('sort');
        final tpl = Map<String, dynamic>.from(s['notification_templates'] as Map? ?? const {});
        return PlatformSettings(
          advanceBp: s['advance_bp'] as int,
          holdMinutes: s['hold_minutes'] as int,
          vatBp: s['vat_bp'] as int,
          refundTiers: [
            for (final t in (s['refund_tiers'] as List).cast<Map<String, dynamic>>()) RefundTier(t['hours_before'] as int, t['refund_bp'] as int),
          ],
          cancellationPolicy: texts['cancellation'] as String? ?? d.cancellationPolicy,
          refundPolicy: texts['refund'] as String? ?? d.refundPolicy,
          advancePolicy: texts['advance'] as String? ?? d.advancePolicy,
          terms: texts['terms'] as String? ?? d.terms,
          privacy: texts['privacy'] as String? ?? d.privacy,
          banners: [
            for (final b in banners)
              HomeBanner(
                id: b['id'] as String,
                title: b['title'] as String,
                subtitle: b['subtitle'] as String? ?? '',
                imageUrl: b['image_url'] as String? ?? '',
                active: b['active'] as bool? ?? true,
              ),
          ],
          featuredSpaceIds: [for (final id in (s['featured_space_ids'] as List? ?? const [])) id as String],
          notificationTemplates: tpl.isEmpty ? d.notificationTemplates : {for (final e in tpl.entries) e.key: e.value as String},
        );
      });

  @override
  Future<PlatformSettings> saveSettings(PlatformSettings s, {required AppUser actor}) => _write(onChange, () async {
        if (s.advanceBp < 0 || s.advanceBp > 10000) throw const ValidationFailure('Advance must be between 0% and 100%');
        if (s.holdMinutes < 1 || s.holdMinutes > 60) throw const ValidationFailure('Hold time must be 1 to 60 minutes');
        if (s.vatBp < 0 || s.vatBp > 3000) throw const ValidationFailure('Tax must be between 0% and 30%');
        await _db.from('platform_settings').update({
          'advance_bp': s.advanceBp,
          'hold_minutes': s.holdMinutes,
          'vat_bp': s.vatBp,
          'refund_tiers': [for (final t in s.refundTiers) {'hours_before': t.hoursBefore, 'refund_bp': t.refundBp}],
          'policy_texts': {
            'cancellation': s.cancellationPolicy,
            'refund': s.refundPolicy,
            'advance': s.advancePolicy,
            'terms': s.terms,
            'privacy': s.privacy,
          },
          'notification_templates': s.notificationTemplates,
          'featured_space_ids': s.featuredSpaceIds,
        }).eq('id', true);
        // Banners: upsert what is listed, remove what is not.
        final existing = [for (final r in await _db.from('banners').select('id')) r['id'] as String];
        final keep = <String>{};
        var sort = 0;
        for (final b in s.banners) {
          sort++;
          final row = {'title': b.title, 'subtitle': b.subtitle, 'image_url': b.imageUrl, 'active': b.active, 'sort': sort};
          if (existing.contains(b.id)) {
            await _db.from('banners').update(row).eq('id', b.id);
            keep.add(b.id);
          } else {
            final ins = await _db.from('banners').insert(row).select('id').single();
            keep.add(ins['id'] as String);
          }
        }
        for (final id in existing.where((id) => !keep.contains(id))) {
          await _db.from('banners').delete().eq('id', id);
        }
        return getSettings();
      });

  @override
  Future<void> resetDemoData() =>
      throw const ValidationFailure('Demo data reset is only available in offline demo mode.');
}
