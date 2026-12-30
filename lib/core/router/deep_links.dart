import '../../domain/enums.dart';

/// Deep links used by notification taps, payment returns and emails.
///
///   lavenga://booking/<id>                     booking detail
///   lavenga://pay/<booking>/processing?p=<id>  payment result (also success | failure)
///   lavenga://refund/<id>   lavenga://support/<id>   lavenga://space/<id>   lavenga://studio/<id>
///   lavenga://offers        lavenga://notifications
///   lavenga://auth-callback                    Supabase email confirm / password reset
///   https://lavenga.app/<same paths>           verified web links from emails
///
/// Pure function so it is unit-tested. Returns an in-app location, or null when
/// [uri] is already an in-app path and needs no translation.
const deepLinkScheme = 'lavenga';
const deepLinkHosts = {'lavenga.app', 'www.lavenga.app'};

final _safeId = RegExp(r'^[A-Za-z0-9_-]{1,64}$');

bool isExternalLink(Uri uri) =>
    uri.scheme == deepLinkScheme || (uri.scheme == 'https' && deepLinkHosts.contains(uri.host));

String? resolveDeepLink(Uri uri, {UserRole? role}) {
  if (!isExternalLink(uri)) return null;
  final parts = uri.scheme == deepLinkScheme
      ? [if (uri.host.isNotEmpty) uri.host, ...uri.pathSegments]
      : [...uri.pathSegments];
  parts.removeWhere((s) => s.isEmpty);
  if (parts.isEmpty) return '/splash';

  final prefix = (role ?? UserRole.customer).prefix;
  bool ok(int i) => parts.length > i && _safeId.hasMatch(parts[i]);
  final query = uri.hasQuery ? '?${uri.query}' : '';

  switch (parts[0]) {
    case 'booking' when ok(1):
      return '$prefix/booking/${parts[1]}';
    case 'refund' when ok(1):
      return '$prefix/refund/${parts[1]}';
    case 'support' when ok(1):
      return '$prefix/support/${parts[1]}';
    case 'notifications':
      return '$prefix/notifications';
    case 'space' when ok(1):
      return '/c/space/${parts[1]}';
    case 'studio' when ok(1):
      return '/c/studio/${parts[1]}';
    case 'offers':
      return '/c/offers';
    case 'pay' when ok(1):
      final step = parts.length > 2 && {'processing', 'success', 'failure'}.contains(parts[2]) ? parts[2] : 'processing';
      return '/c/pay/${parts[1]}/$step$query';
    default:
      // auth-callback, verify, reset and anything unknown: let the splash/guard decide.
      return '/splash';
  }
}
