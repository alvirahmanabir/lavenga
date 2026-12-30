import 'package:flutter_test/flutter_test.dart';
import 'package:lavenga/core/router/deep_links.dart';
import 'package:lavenga/domain/enums.dart';

void main() {
  String? r(String url, {UserRole? role}) => resolveDeepLink(Uri.parse(url), role: role);

  test('in-app paths are not translated', () {
    expect(r('/c/home'), isNull);
    expect(isExternalLink(Uri.parse('/c/home')), isFalse);
  });

  test('booking links are role aware', () {
    expect(r('lavenga://booking/bk_12', role: UserRole.customer), '/c/booking/bk_12');
    expect(r('lavenga://booking/bk_12', role: UserRole.manager), '/m/booking/bk_12');
    expect(r('https://lavenga.app/booking/bk_12', role: UserRole.admin), '/a/booking/bk_12');
  });

  test('payment return keeps the payment id and defaults to processing', () {
    expect(r('lavenga://pay/bk_1/processing?p=pay_9'), '/c/pay/bk_1/processing?p=pay_9');
    expect(r('lavenga://pay/bk_1?p=pay_9'), '/c/pay/bk_1/processing?p=pay_9');
    expect(r('lavenga://pay/bk_1/success?p=pay_9'), '/c/pay/bk_1/success?p=pay_9');
  });

  test('support, refund, offers and notifications', () {
    expect(r('lavenga://support/t1', role: UserRole.manager), '/m/support/t1');
    expect(r('lavenga://refund/rf1'), '/c/refund/rf1');
    expect(r('lavenga://offers'), '/c/offers');
    expect(r('lavenga://notifications', role: UserRole.admin), '/a/notifications');
  });

  test('auth callback, unknown and malicious links fall back to splash', () {
    expect(r('lavenga://auth-callback#access_token=x'), '/splash');
    expect(r('lavenga://unknown/thing'), '/splash');
    expect(r('lavenga://booking/../../etc'), '/splash');
    expect(r('lavenga://booking/a%2Fb'), '/splash');
    expect(r('https://evil.example/booking/1'), isNull);
  });
}
