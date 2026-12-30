import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/errors/app_failure.dart';
import '../../domain/models/user.dart';

/// DB enums are snake_case, the client's enums serialise as camelCase names.
String camel(String s) =>
    s.replaceAllMapped(RegExp(r'_([a-z])'), (m) => m[1]!.toUpperCase());
String snake(String s) =>
    s.replaceAllMapped(RegExp(r'[A-Z]'), (m) => '_${m[0]!.toLowerCase()}');

/// Maps backend errors (custom SQLSTATEs LV401..LV422 from the RPCs) to typed failures.
AppFailure mapBackendError(Object e) {
  if (e is AppFailure) return e;
  if (e is PostgrestException) {
    switch (e.code) {
      case 'LV401':
        return const SessionExpired();
      case 'LV403':
        return Forbidden(e.message);
      case 'LV404':
        return NotFoundFailure(e.message);
      case 'LV409':
        return switch (e.hint) {
          'hold_expired' => const HoldExpired(),
          'price_changed' => const PriceChanged(),
          'payment_pending' => const PaymentPending(),
          _ => SlotConflict(e.message),
        };
      case 'LV422':
        return ValidationFailure(e.message);
      case '42501': // permission denied by RLS or grants
        return const Forbidden();
      case 'PGRST301': // JWT expired
        return const SessionExpired();
    }
    return const UnknownFailure();
  }
  if (e is FunctionException) {
    final d = e.details;
    final err = d is Map ? d['error'] : null;
    final code = err is Map ? err['code'] as String? : null;
    final msg = err is Map ? (err['message'] as String? ?? '') : '';
    switch (e.status) {
      case 401:
        return const SessionExpired();
      case 403:
        return Forbidden(msg);
      case 404:
        return NotFoundFailure(msg);
      case 409:
        return switch (code) {
          'hold_expired' => const HoldExpired(),
          'price_changed' => const PriceChanged(),
          'payment_pending' => const PaymentPending(),
          _ => SlotConflict(msg),
        };
      case 422:
        return ValidationFailure(msg);
      case 429:
        return const ValidationFailure('Too many attempts. Please wait a moment and try again.');
      case 502:
        return const ValidationFailure('The payment gateway is unavailable. Please try again.');
    }
    return const UnknownFailure();
  }
  if (e is AuthException) {
    if (e.statusCode == '401') return const SessionExpired();
    return ValidationFailure(e.message);
  }
  return const UnknownFailure();
}

/// profiles (+ customer/manager rows) -> AppUser. Passwords never exist client-side.
AppUser userFromRows(Map<String, dynamic> profile,
    {Map<String, dynamic>? customer, Map<String, dynamic>? manager, List<String> studioIds = const []}) {
  return AppUser.fromJson({
    'id': profile['id'],
    'role': camel(profile['role'] as String),
    'full_name': profile['full_name'],
    'email': profile['email'],
    'phone': profile['phone'],
    'status': camel(profile['status'] as String),
    'verified': profile['verified'] ?? false,
    'created_at': profile['created_at'],
    'last_login_at': profile['last_login_at'],
    'notification_prefs': profile['notification_prefs'] ?? const <String, dynamic>{},
    'customer': customer,
    'manager': manager == null
        ? null
        : {
            'studio_ids': studioIds,
            'permissions': [for (final p in (manager['permissions'] as List)) camel(p as String)],
          },
  });
}
