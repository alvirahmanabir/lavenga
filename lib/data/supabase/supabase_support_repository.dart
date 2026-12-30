import 'package:supabase_flutter/supabase_flutter.dart';

import '../../domain/enums.dart';
import '../../domain/models/promo_social.dart';
import '../../domain/models/user.dart';
import '../../domain/repositories/engagement_repositories.dart';
import 'supabase_mappers.dart';

/// Complaints and chat. A ticket is a complaint thread; its messages are the conversation.
/// Reads go through RLS-protected tables; every write is an RPC that re-checks role and ownership.
class SupabaseSupportRepository implements SupportRepository {
  SupabaseSupportRepository(this._db);
  final SupabaseClient _db;

  static const _select = '*, customer:profiles!support_tickets_customer_id_fkey(full_name), '
      'booking:bookings(reference), '
      'support_messages(id, sender_id, sender_role, body, created_at, sender:profiles!support_messages_sender_id_fkey(full_name))';

  SupportTicket _map(Map<String, dynamic> r) {
    final msgs = [...(r['support_messages'] as List? ?? const [])]
      ..sort((a, b) => (a['created_at'] as String).compareTo(b['created_at'] as String));
    return SupportTicket.fromJson({
      'id': r['id'],
      'reference': r['reference'],
      'customer_id': r['customer_id'],
      'customer_name': (r['customer'] as Map?)?['full_name'] ?? 'Customer',
      'category': r['category'],
      'subject': r['subject'],
      'status': camel(r['status'] as String),
      'booking_id': r['booking_id'],
      'booking_ref': (r['booking'] as Map?)?['reference'],
      'unread_for_customer': r['unread_for_customer'] ?? false,
      'created_at': r['created_at'],
      'updated_at': r['updated_at'],
      'messages': [
        for (final m in msgs)
          {
            'id': m['id'],
            'sender_id': m['sender_id'],
            'sender_name': (m['sender'] as Map?)?['full_name'] ?? 'Support',
            'sender_role': camel(m['sender_role'] as String),
            'body': m['body'],
            'at': m['created_at'],
          },
      ],
    });
  }

  Future<T> _guard<T>(Future<T> Function() run) async {
    try {
      return await run();
    } catch (e) {
      throw mapBackendError(e);
    }
  }

  @override
  Future<List<SupportTicket>> listForCustomer(String customerId) => _guard(() async {
        final rows = await _db.from('support_tickets').select(_select).eq('customer_id', customerId).order('updated_at', ascending: false);
        return [for (final r in rows) _map(r)];
      });

  /// RLS already limits staff to tickets they may handle.
  @override
  Future<List<SupportTicket>> listForStaff({required AppUser actor}) => _guard(() async {
        final rows = await _db.from('support_tickets').select(_select).order('updated_at', ascending: false).limit(200);
        return [for (final r in rows) _map(r)];
      });

  @override
  Future<SupportTicket> get(String id) => _guard(() async => _map(await _db.from('support_tickets').select(_select).eq('id', id).single()));

  @override
  Future<SupportTicket> create({
    required AppUser customer,
    required String category,
    required String subject,
    required String body,
    String? bookingId,
  }) =>
      _guard(() async {
        final id = await _db.rpc('create_ticket', params: {
          'p_subject': subject, 'p_body': body, 'p_category': category, 'p_booking': bookingId,
        });
        return get(id as String);
      });

  @override
  Future<SupportTicket> reply(String ticketId, String body, {required AppUser actor}) => _guard(() async {
        await _db.rpc('reply_ticket', params: {'p_ticket': ticketId, 'p_body': body});
        return get(ticketId);
      });

  @override
  Future<SupportTicket> setStatus(String ticketId, TicketStatus status, {required AppUser actor}) => _guard(() async {
        await _db.rpc('set_ticket_status', params: {'p_ticket': ticketId, 'p_status': snake(status.name)});
        return get(ticketId);
      });

  @override
  Future<void> markRead(String ticketId) => _guard(() => _db.rpc('mark_ticket_read', params: {'p_ticket': ticketId}));
}
