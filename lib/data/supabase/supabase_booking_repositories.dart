import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/errors/app_failure.dart';
import '../../core/money/money.dart';
import '../../domain/enums.dart';
import '../../domain/models/booking.dart';
import '../../domain/models/payment_refund.dart';
import '../../domain/models/promo_social.dart';
import '../../domain/models/user.dart';
import '../../domain/repositories/booking_repositories.dart';
import '../../domain/services/discount_service.dart';
import '../../domain/services/pricing_service.dart';
import 'supabase_mappers.dart';

/// Like [_guard], then tells the app to refresh (every data provider watches dbVersionProvider).
Future<T> _write<T>(void Function()? onChange, Future<T> Function() run) async {
  final out = await _guard(run);
  onChange?.call();
  return out;
}

Future<T> _guard<T>(Future<T> Function() run) async {
  try {
    return await run();
  } catch (e) {
    throw mapBackendError(e);
  }
}

const _bookingSelect = '*, customer:profiles!bookings_customer_id_fkey(full_name), booking_items(*), '
    'booking_events(at, title, actor_label, note), '
    'booking_notes(id, text, created_at, author:profiles!booking_notes_author_id_fkey(full_name))';

DateTime _d(Object? v) => DateTime.parse(v as String).toUtc();
Money _m(Object? v) => Money.fromMinor((v as num).toInt());

/// Row of `bookings` with embeds -> [Booking]. [images] maps space id -> first image for list thumbnails.
Booking bookingFromRow(Map<String, dynamic> r, {Map<String, String> images = const {}}) {
  final items = [
    for (final i in (r['booking_items'] as List? ?? const []).cast<Map<String, dynamic>>())
      BookingItem(
        id: i['id'] as String,
        spaceId: i['space_id'] as String,
        spaceCode: i['space_code'] as String,
        spaceName: i['space_name'] as String,
        studioId: i['studio_id'] as String,
        studioName: i['studio_name'] as String,
        schedule: BookingSchedule(start: _d(i['starts_at']), end: _d(i['ends_at'])),
        hourlyRate: _m(i['hourly_rate']),
        spaceDiscountBp: i['space_discount_bp'] as int? ?? 0,
        notes: i['notes'] as String? ?? '',
        imageUrl: images[i['space_id']],
      ),
  ]..sort((a, b) => a.schedule.start.compareTo(b.schedule.start));
  final rawItems = {for (final i in (r['booking_items'] as List? ?? const []).cast<Map<String, dynamic>>()) i['id'] as String: i};
  final lines = [
    for (final it in items)
      PricingLine(
        itemId: it.id,
        label: it.spaceName,
        minutes: it.schedule.minutes,
        gross: _m(rawItems[it.id]!['line_gross']),
        spaceDiscount: _m(rawItems[it.id]!['line_space_discount']),
      ),
  ];
  final events = [...(r['booking_events'] as List? ?? const []).cast<Map<String, dynamic>>()]
    ..sort((a, b) => (a['at'] as String).compareTo(b['at'] as String));
  final notes = [...(r['booking_notes'] as List? ?? const []).cast<Map<String, dynamic>>()]
    ..sort((a, b) => (a['created_at'] as String).compareTo(b['created_at'] as String));
  return Booking(
    id: r['id'] as String,
    reference: r['reference'] as String,
    customerId: r['customer_id'] as String,
    customerName: (r['customer'] as Map?)?['full_name'] as String? ?? 'Customer',
    items: items,
    pricing: BookingPricingSnapshot(
      lines: lines,
      subtotal: _m(r['subtotal']),
      spaceDiscount: _m(r['space_discount']),
      customerDiscount: _m(r['customer_discount']),
      couponDiscount: _m(r['coupon_discount']),
      fees: _m(r['fees']),
      total: _m(r['total']),
      advanceRequired: _m(r['advance_required']),
    ),
    status: BookingStatus.values.byName(camel(r['status'] as String)),
    paymentStatus: PaymentStatus.values.byName(camel(r['payment_status'] as String)),
    notes: r['notes'] as String? ?? '',
    internalNotes: [
      for (final n in notes)
        InternalNote(
          id: n['id'] as String,
          authorName: (n['author'] as Map?)?['full_name'] as String? ?? 'Staff',
          text: n['text'] as String,
          at: _d(n['created_at']),
        ),
    ],
    timeline: [
      for (final e in events)
        TimelineEvent(at: _d(e['at']), title: e['title'] as String, actor: e['actor_label'] as String? ?? 'System', note: e['note'] as String?),
    ],
    holdExpiresAt: r['hold_expires_at'] == null ? null : _d(r['hold_expires_at']),
    cancelReason: r['cancel_reason'] as String?,
    createdAt: _d(r['created_at']),
    updatedAt: _d(r['updated_at']),
  );
}

class SupabaseBookingRepository implements BookingRepository {
  SupabaseBookingRepository(this._db, {this.onChange});
  final SupabaseClient _db;
  final void Function()? onChange;
  final void Function()? onChange;
  final void Function()? onChange;

  List<Map<String, dynamic>> _linesJson(List<CartLine> lines) => [
        for (final l in lines)
          {
            'space_id': l.spaceId,
            'starts_at': l.schedule.start.toUtc().toIso8601String(),
            'ends_at': l.schedule.end.toUtc().toIso8601String(),
            if (l.notes.isNotEmpty) 'notes': l.notes,
          },
      ];

  Future<Map<String, String>> _images(Iterable<String> spaceIds) async {
    final ids = spaceIds.toSet().toList();
    if (ids.isEmpty) return const {};
    final rows = await _db.from('spaces').select('id, images').inFilter('id', ids);
    final out = <String, String>{};
    for (final r in rows) {
      final imgs = r['images'] as List? ?? const [];
      if (imgs.isNotEmpty) {
        final first = imgs.first;
        out[r['id'] as String] = first is Map ? first['url'] as String : first as String;
      }
    }
    return out;
  }

  Future<List<Booking>> _map(List<Map<String, dynamic>> rows) async {
    final images = await _images([
      for (final r in rows) for (final i in (r['booking_items'] as List? ?? const [])) (i as Map)['space_id'] as String,
    ]);
    return [for (final r in rows) bookingFromRow(r, images: images)];
  }

  /// Indicative only; the server recomputes the real price when the order is created.
  @override
  Future<QuoteResult> quote({required String customerId, required List<CartLine> lines, String? couponCode}) =>
      _guard(() async {
        final q = Map<String, dynamic>.from(await _db.rpc('quote_order', params: {
          'p_lines': _linesJson(lines),
          'p_coupon': (couponCode ?? '').trim().isEmpty ? null : couponCode!.trim(),
        }) as Map);
        final names = await _db.from('spaces').select('id, name').inFilter('id', {for (final l in lines) l.spaceId}.toList());
        final nameById = {for (final n in names) n['id'] as String: n['name'] as String};
        final qLines = (q['lines'] as List).cast<Map<String, dynamic>>();
        final pricing = BookingPricingSnapshot(
          lines: [
            for (var i = 0; i < qLines.length; i++)
              PricingLine(
                itemId: lines[i].id,
                label: nameById[qLines[i]['space_id']] ?? 'Space',
                minutes: qLines[i]['minutes'] as int,
                gross: _m(qLines[i]['line_gross']),
                spaceDiscount: _m(qLines[i]['line_space_discount']),
              ),
          ],
          subtotal: _m(q['subtotal']),
          spaceDiscount: _m(q['space_discount']),
          customerDiscount: _m(q['customer_discount']),
          couponDiscount: _m(q['coupon_discount']),
          couponCode: (couponCode ?? '').trim().isEmpty ? null : couponCode!.trim().toUpperCase(),
          fees: _m(q['fees']),
          total: _m(q['total']),
          advanceRequired: _m(q['advance_required']),
        );
        CouponResult? coupon;
        if ((couponCode ?? '').trim().isNotEmpty) {
          if (q['coupon_valid'] == true) {
            coupon = CouponResult.ok(
              coupon: Coupon(id: q['coupon_id'] as String? ?? '', code: pricing.couponCode!, discountId: ''),
              discount: Discount(
                id: '', name: 'Coupon', kind: DiscountKind.fixed, value: 0, scope: DiscountScope.global,
                startsAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true), endsAt: DateTime.utc(2100),
              ),
              amount: pricing.couponDiscount,
            );
          } else {
            coupon = CouponResult.invalid(q['coupon_message'] as String? ?? 'This coupon cannot be used');
          }
        }
        return QuoteResult(pricing: pricing, coupon: coupon);
      });

  @override
  Future<Booking> createOrder({
    required AppUser customer,
    required List<CartLine> lines,
    String? couponCode,
    String notes = '',
  }) =>
      _write(onChange, () async {
        final id = await _db.rpc('create_order', params: {
          'p_lines': _linesJson(lines),
          'p_coupon': (couponCode ?? '').trim().isEmpty ? null : couponCode!.trim(),
          'p_notes': notes.isEmpty ? null : notes,
          'p_expected_total': null,
          'p_idem': null,
        }) as String;
        return getBooking(id);
      });

  @override
  Future<Booking> getBooking(String id) => _guard(() async {
        final r = await _db.from('bookings').select(_bookingSelect).eq('id', id).maybeSingle();
        if (r == null) throw const NotFoundFailure('booking');
        return (await _map([r])).first;
      });

  @override
  Future<List<Booking>> listForCustomer(String customerId) => _guard(() async {
        final rows = await _db.from('bookings').select(_bookingSelect).eq('customer_id', customerId).order('created_at', ascending: false);
        return _map(rows);
      });

  /// Rows are already limited by RLS to the staff member's studios; the filter only narrows further.
  @override
  Future<List<Booking>> search(BookingFilter f, {required AppUser actor}) => _guard(() async {
        var q = _db.from('bookings').select(_bookingSelect);
        if (f.customerId != null) q = q.eq('customer_id', f.customerId!);
        final rows = await q.order('created_at', ascending: false).limit(500);
        final text = f.text.trim().toLowerCase();
        return (await _map(rows)).where((b) {
          if (f.statuses.isNotEmpty && !f.statuses.contains(b.status)) return false;
          if (f.paymentStatuses.isNotEmpty && !f.paymentStatuses.contains(b.paymentStatus)) return false;
          if (f.from != null && b.lastEnd.isBefore(f.from!)) return false;
          if (f.to != null && b.firstStart.isAfter(f.to!)) return false;
          if (text.isNotEmpty) {
            final hay = [b.reference, b.customerName, for (final i in b.items) ...[i.spaceName, i.spaceCode, i.studioName]].join(' ').toLowerCase();
            if (!hay.contains(text)) return false;
          }
          return true;
        }).toList();
      });

  @override
  Future<Booking> cancelByCustomer(String bookingId, {required AppUser actor}) => _write(onChange, () async {
        await _db.rpc('cancel_booking', params: {'p_id': bookingId});
        return getBooking(bookingId);
      });

  @override
  Future<Booking> updateStatus(String bookingId, BookingStatus to, {required AppUser actor, String? reason}) =>
      _write(onChange, () async {
        await _db.rpc('transition_booking', params: {'p_id': bookingId, 'p_to': snake(to.name), 'p_reason': reason});
        return getBooking(bookingId);
      });

  @override
  Future<Booking> addInternalNote(String bookingId, String text, {required AppUser actor}) => _write(onChange, () async {
        await _db.rpc('add_booking_note', params: {'p_id': bookingId, 'p_text': text});
        return getBooking(bookingId);
      });

  /// Not implemented in the backend yet (needs an admin RPC that revalidates availability and price).
  @override
  Future<Booking> rescheduleItem(String bookingId, String itemId, BookingSchedule schedule, {required AppUser actor}) =>
      throw const ValidationFailure('Rescheduling is not available yet. Cancel and rebook instead.');

  @override
  Future<int> expireHolds() => _write(onChange, () async => (await _db.rpc('expire_holds')) as int);
}

class SupabasePaymentRepository implements PaymentRepository {
  SupabasePaymentRepository(this._db, {this.onChange});
  final SupabaseClient _db;

  Future<List<Payment>> _map(List<Map<String, dynamic>> rows) async {
    if (rows.isEmpty) return const [];
    final tx = await _db.from('payment_transactions_safe').select().inFilter('payment_id', [for (final r in rows) r['id'] as String]);
    return [
      for (final r in rows)
        Payment(
          id: r['id'] as String,
          bookingId: r['booking_id'] as String,
          bookingRef: (r['booking'] as Map?)?['reference'] as String? ?? '',
          customerId: r['customer_id'] as String,
          kind: PaymentKind.values.byName(r['kind'] as String),
          amount: _m(r['amount']),
          createdAt: _d(r['created_at']),
          transactions: [
            for (final t in (tx.where((x) => x['payment_id'] == r['id']).toList()
              ..sort((a, b) => (a['created_at'] as String).compareTo(b['created_at'] as String))))
              PaymentTransaction(
                id: t['id'] as String,
                paymentId: t['payment_id'] as String,
                amount: _m(t['amount']),
                method: PaymentMethod.values.byName((t['method'] as String?) ?? 'card'),
                status: TransactionStatus.values.byName(camel(t['status'] as String)),
                gatewayRef: t['id'] as String,
                at: _d(t['updated_at'] ?? t['created_at']),
                failureReason: t['failure_reason'] as String?,
              ),
          ],
        ),
    ];
  }

  static const _sel = '*, booking:bookings(reference)';

  /// The amount is computed by the server. The gateway URL comes back from the Edge Function;
  /// the payment only becomes verified after the gateway's own validation API confirms it.
  @override
  Future<Payment> startPayment({
    required String bookingId,
    required PaymentKind kind,
    required PaymentMethod method,
    required AppUser actor,
  }) =>
      _write(onChange, () async {
        final res = await _db.functions.invoke('payments-initiate', body: {
          'booking_id': bookingId,
          'kind': kind.name,
          'method': method.name,
        });
        final data = Map<String, dynamic>.from(res.data as Map);
        final p = await getPayment(data['payment_id'] as String);
        return p.copyWith(gatewayUrl: data['gateway_url'] as String?);
      });

  /// Mock-only API; the real gateway result arrives from the server, never from the client.
  @override
  Future<Payment> simulateGateway(String paymentId, GatewayOutcome outcome) =>
      throw const ValidationFailure('Payments are verified by the server in this mode.');

  @override
  Future<Payment> retry(String paymentId, PaymentMethod method) => _guard(() async {
        final old = await getPayment(paymentId);
        final me = _db.auth.currentUser;
        if (me == null) throw const SessionExpired();
        return startPayment(
          bookingId: old.bookingId,
          kind: old.kind == PaymentKind.advance ? PaymentKind.advance : PaymentKind.balance,
          method: method,
          actor: AppUser(id: me.id, role: UserRole.customer, fullName: '', createdAt: DateTime.now().toUtc()),
        );
      });

  @override
  Future<Payment> getPayment(String id) => _guard(() async {
        final r = await _db.from('payments').select(_sel).eq('id', id).maybeSingle();
        if (r == null) throw const NotFoundFailure('payment');
        return (await _map([r])).first;
      });

  @override
  Future<List<Payment>> listForBooking(String bookingId) => _guard(() async =>
      _map(await _db.from('payments').select(_sel).eq('booking_id', bookingId).order('created_at')));

  @override
  Future<List<Payment>> listForCustomer(String customerId) => _guard(() async =>
      _map(await _db.from('payments').select(_sel).eq('customer_id', customerId).order('created_at', ascending: false)));

  @override
  Future<List<Payment>> listForStaff({required AppUser actor, String query = ''}) => _guard(() async {
        final all = await _map(await _db.from('payments').select(_sel).order('created_at', ascending: false).limit(500));
        final q = query.trim().toLowerCase();
        if (q.isEmpty) return all;
        return all.where((p) => p.bookingRef.toLowerCase().contains(q) || p.id.toLowerCase().contains(q)).toList();
      });

  @override
  Future<Payment> reconcile(String paymentId, {required bool verified, required AppUser actor}) => _write(onChange, () async {
        final p = await getPayment(paymentId);
        final tx = p.latest;
        if (tx == null) throw const ValidationFailure('This payment has no transaction to reconcile');
        await _db.rpc('reconcile_payment', params: {'p_tx': tx.id, 'p_verified': verified});
        return getPayment(paymentId);
      });
}

class SupabaseDiscountRepository implements DiscountRepository {
  SupabaseDiscountRepository(this._db, {this.onChange});
  final SupabaseClient _db;

  Discount _discount(Map<String, dynamic> r) => Discount(
        id: r['id'] as String,
        name: r['name'] as String,
        kind: DiscountKind.values.byName(r['kind'] as String),
        value: (r['value'] as num).toInt(),
        scope: DiscountScope.values.byName(r['scope'] as String),
        targetIds: [for (final t in (r['target_ids'] as List? ?? const [])) t as String],
        minBooking: _m(r['min_booking'] ?? 0),
        maxDiscount: r['max_discount'] == null ? null : _m(r['max_discount']),
        startsAt: r['starts_at'] == null ? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true) : _d(r['starts_at']),
        endsAt: r['ends_at'] == null ? DateTime.utc(2100) : _d(r['ends_at']),
        active: r['active'] as bool? ?? true,
      );

  Coupon _coupon(Map<String, dynamic> r) => Coupon(
        id: r['id'] as String,
        code: r['code'] as String,
        discountId: r['discount_id'] as String,
        usageLimit: r['usage_limit'] as int?,
        perCustomerLimit: r['per_customer_limit'] as int? ?? 1,
        active: r['active'] as bool? ?? true,
      );

  @override
  Future<List<Discount>> listDiscounts() => _guard(() async {
        final rows = await _db.from('discounts').select().order('created_at', ascending: false);
        return [for (final r in rows) _discount(r)];
      });

  @override
  Future<List<Coupon>> listCoupons() => _guard(() async {
        final rows = await _db.from('coupons').select().order('created_at', ascending: false);
        return [for (final r in rows) _coupon(r)];
      });

  /// Administrators only (RLS).
  @override
  Future<Discount> saveDiscount(Discount d, {required AppUser actor}) => _write(onChange, () async {
        final existing = await _db.from('discounts').select('id').eq('id', d.id).maybeSingle();
        final row = {
          'name': d.name,
          'kind': d.kind.name,
          'value': d.value,
          'scope': d.scope.name,
          'target_ids': d.targetIds,
          'min_booking': d.minBooking.minor,
          'max_discount': d.maxDiscount?.minor,
          'starts_at': d.startsAt.toUtc().toIso8601String(),
          'ends_at': d.endsAt.toUtc().toIso8601String(),
          'active': d.active,
        };
        final saved = existing == null
            ? await _db.from('discounts').insert(row).select().single()
            : await _db.from('discounts').update(row).eq('id', d.id).select().single();
        return _discount(saved);
      });

  @override
  Future<Coupon> saveCoupon(Coupon c, {required AppUser actor}) => _write(onChange, () async {
        final existing = await _db.from('coupons').select('id').eq('id', c.id).maybeSingle();
        final row = {
          'code': c.code.trim().toUpperCase(),
          'discount_id': c.discountId,
          'usage_limit': c.usageLimit,
          'per_customer_limit': c.perCustomerLimit,
          'active': c.active,
        };
        try {
          final saved = existing == null
              ? await _db.from('coupons').insert(row).select().single()
              : await _db.from('coupons').update(row).eq('id', c.id).select().single();
          return _coupon(saved);
        } on PostgrestException catch (e) {
          if (e.code == '23505') throw const ValidationFailure('That coupon code already exists');
          rethrow;
        }
      });

  @override
  Future<List<OfferView>> activeOffers() => _guard(() async {
        final rows = await _db.rpc('active_offers') as List;
        return [
          for (final r in rows.cast<Map<String, dynamic>>())
            OfferView(
              discount: _discount({
                'id': r['discount_id'], 'name': r['name'], 'kind': r['kind'], 'value': r['value'], 'scope': r['scope'],
                'target_ids': r['target_ids'], 'min_booking': r['min_booking'], 'max_discount': r['max_discount'],
                'starts_at': r['starts_at'], 'ends_at': r['ends_at'],
              }),
              coupon: r['code'] == null ? null : Coupon(id: r['coupon_id'] as String, code: r['code'] as String, discountId: r['discount_id'] as String),
            ),
        ];
      });
}
