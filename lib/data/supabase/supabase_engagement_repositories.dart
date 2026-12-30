import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/errors/app_failure.dart';
import '../../core/money/money.dart';
import '../../domain/enums.dart';
import '../../domain/models/booking.dart';
import '../../domain/models/payment_refund.dart';
import '../../domain/models/promo_social.dart';
import '../../domain/models/user.dart';
import '../../domain/repositories/booking_repositories.dart';
import '../../domain/repositories/engagement_repositories.dart';
import '../../domain/services/policies.dart';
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

class SupabaseRefundRepository implements RefundRepository {
  SupabaseRefundRepository(this._db, {this.onChange});
  final SupabaseClient _db;
  final void Function()? onChange;

  /// Customers read a view that hides internal notes; staff see them. Both are enforced by the database.
  Future<List<RefundRequest>> _load(Future<List<Map<String, dynamic>>> Function() query) async {
    final rows = await query();
    if (rows.isEmpty) return const [];
    final ids = [for (final r in rows) r['id'] as String];
    final bookingIds = {for (final r in rows) r['booking_id'] as String}.toList();
    final customerIds = {for (final r in rows) r['customer_id'] as String}.toList();
    final events = await _db.from('refund_events').select('refund_id, at, title, note, actor:profiles!refund_events_actor_id_fkey(full_name)').inFilter('refund_id', ids);
    final txs = await _db.from('refund_transactions').select().inFilter('refund_id', ids);
    final bookings = await _db.from('bookings').select('id, reference').inFilter('id', bookingIds);
    final people = await _db.from('profiles').select('id, full_name').inFilter('id', customerIds);
    final ref = {for (final b in bookings) b['id'] as String: b['reference'] as String};
    final name = {for (final p in people) p['id'] as String: p['full_name'] as String};
    return [
      for (final r in rows)
        RefundRequest(
          id: r['id'] as String,
          bookingId: r['booking_id'] as String,
          bookingRef: ref[r['booking_id']] ?? '',
          customerId: r['customer_id'] as String,
          customerName: name[r['customer_id']] ?? 'Customer',
          reason: r['reason'] as String,
          requested: _m(r['requested_amount']),
          approved: r['approved_amount'] == null ? null : _m(r['approved_amount']),
          status: RefundStatus.values.byName(camel(r['status'] as String)),
          managerNote: r['manager_note'] as String?,
          adminNote: r['admin_note'] as String?,
          customerNote: r['customer_note'] as String?,
          timeline: [
            for (final e in (events.where((x) => x['refund_id'] == r['id']).toList()
              ..sort((a, b) => (a['at'] as String).compareTo(b['at'] as String))))
              TimelineEvent(at: _d(e['at']), title: e['title'] as String, actor: (e['actor'] as Map?)?['full_name'] as String? ?? 'System', note: e['note'] as String?),
          ],
          transactions: [
            for (final t in txs.where((x) => x['refund_id'] == r['id']))
              RefundTransaction(
                id: t['id'] as String,
                refundId: r['id'] as String,
                amount: _m(t['amount']),
                status: TransactionStatus.values.byName(camel(t['status'] as String)),
                gatewayRef: t['gateway_ref'] as String? ?? t['id'] as String,
                at: _d(t['created_at']),
              ),
          ],
          createdAt: _d(r['created_at']),
          updatedAt: _d(r['updated_at']),
        ),
    ];
  }

  @override
  Future<RefundRequest> request({
    required String bookingId,
    required Money amount,
    required String reason,
    required AppUser actor,
  }) =>
      _write(onChange, () async {
        final id = await _db.rpc('request_refund', params: {'p_booking': bookingId, 'p_amount': amount.minor, 'p_reason': reason}) as String;
        return getRefund(id);
      });

  @override
  Future<RefundRequest> getRefund(String id) => _guard(() async {
        final list = await _load(() async => await _db.from('refund_requests_visible').select().eq('id', id));
        if (list.isEmpty) throw const NotFoundFailure('refund request');
        return list.first;
      });

  @override
  Future<List<RefundRequest>> listForCustomer(String customerId) => _guard(() => _load(() async =>
      await _db.from('refund_requests_visible').select().eq('customer_id', customerId).order('created_at', ascending: false)));

  @override
  Future<List<RefundRequest>> listForStaff({required AppUser actor}) => _guard(() => _load(() async =>
      await _db.from('refund_requests_visible').select().order('created_at', ascending: false).limit(500)));

  @override
  Future<RefundRequest> perform(
    String refundId,
    RefundAction action, {
    required AppUser actor,
    String? note,
    String? customerNote,
    Money? approvedAmount,
  }) =>
      _write(onChange, () async {
        await _db.rpc('refund_action', params: {
          'p_id': refundId,
          'p_action': snake(action.name),
          'p_note': note,
          'p_customer_note': customerNote,
          'p_amount': approvedAmount?.minor,
        });
        return getRefund(refundId);
      });

  @override
  Future<Money> refundableAmount(String bookingId) => _guard(() async =>
      _m(await _db.rpc('refundable_amount', params: {'p_booking': bookingId})));
}

class SupabaseReviewRepository implements ReviewRepository {
  SupabaseReviewRepository(this._db, this._bookings, {this.onChange});
  final SupabaseClient _db;
  final BookingRepository _bookings;
  final void Function()? onChange;

  Review _map(Map<String, dynamic> r) => Review(
        id: r['id'] as String,
        bookingId: r['booking_id'] as String,
        itemId: r['booking_item_id'] as String,
        spaceId: r['space_id'] as String,
        customerId: r['customer_id'] as String? ?? '',
        customerName: r['customer_name'] as String? ?? 'Customer',
        rating: r['rating'] as int,
        comment: r['comment'] as String,
        createdAt: _d(r['created_at']),
      );

  @override
  Future<List<Review>> forSpace(String spaceId) => _guard(() async {
        final rows = await _db.from('public_reviews').select().eq('space_id', spaceId).order('created_at', ascending: false);
        return [for (final r in rows) _map(r)];
      });

  @override
  Future<List<Review>> forCustomer(String customerId) => _guard(() async {
        final rows = await _db.from('public_reviews').select().eq('customer_id', customerId).order('created_at', ascending: false);
        return [for (final r in rows) _map(r)];
      });

  @override
  Future<List<Review>> listForStaff({required AppUser actor}) => _guard(() async {
        final rows = await _db.from('public_reviews').select().order('created_at', ascending: false).limit(500);
        final scope = actor.manager?.studioIds;
        return [
          for (final r in rows)
            if (actor.isAdmin || (scope != null && scope.contains(r['studio_id']))) _map(r),
        ];
      });

  @override
  Future<List<ReviewableItem>> eligibleItems(String customerId) => _guard(() async {
        final done = (await _bookings.listForCustomer(customerId)).where((b) => b.status == BookingStatus.completed).toList();
        final reviewed = {for (final r in await forCustomer(customerId)) r.itemId};
        return [
          for (final b in done)
            for (final i in b.items)
              if (!reviewed.contains(i.id)) ReviewableItem(b, i),
        ];
      });

  @override
  Future<Review> submit({
    required String bookingId,
    required String itemId,
    required int rating,
    required String comment,
    required AppUser actor,
  }) =>
      _write(onChange, () async {
        final id = await _db.rpc('submit_review', params: {'p_item': itemId, 'p_rating': rating, 'p_comment': comment}) as String;
        final row = await _db.from('public_reviews').select().eq('id', id).single();
        return _map(row);
      });
}

class SupabaseNotificationRepository implements NotificationRepository {
  SupabaseNotificationRepository(this._db, {this.onChange});
  final SupabaseClient _db;
  final void Function()? onChange;

  @override
  Future<List<AppNotification>> list(String userId) => _guard(() async {
        final rows = await _db.from('notifications').select().eq('user_id', userId).order('created_at', ascending: false).limit(100);
        return [
          for (final r in rows)
            AppNotification(
              id: r['id'] as String,
              userId: r['user_id'] as String,
              title: r['title'] as String,
              body: r['body'] as String,
              type: r['type'] as String,
              refId: r['ref_id'] as String?,
              read: r['read'] as bool? ?? false,
              createdAt: _d(r['created_at']),
            ),
        ];
      });

  @override
  Future<int> unreadCount(String userId) => _guard(() async {
        final rows = await _db.from('notifications').select('id').eq('user_id', userId).eq('read', false);
        return rows.length;
      });

  @override
  Future<void> markRead(String id) => _write(onChange, () async => _db.from('notifications').update({'read': true}).eq('id', id));

  @override
  Future<void> markAllRead(String userId) =>
      _write(onChange, () async => _db.from('notifications').update({'read': true}).eq('user_id', userId).eq('read', false));
}
