import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:lavenga/core/errors/app_failure.dart';
import 'package:lavenga/data/supabase/image_upload_service.dart';
import 'package:lavenga/data/supabase/supabase_mappers.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

void main() {
  test('camel/snake round trip for DB enums', () {
    expect(camel('pending_review'), 'pendingReview');
    expect(camel('under_manager_review'), 'underManagerReview');
    expect(snake('awaitingCustomer'), 'awaiting_customer');
    expect(snake(camel('forwarded_to_admin')), 'forwarded_to_admin');
  });

  test('backend error codes map to typed failures', () {
    expect(mapBackendError(const PostgrestException(message: 'x', code: 'LV403')), isA<Forbidden>());
    expect(mapBackendError(const PostgrestException(message: 'x', code: 'LV401')), isA<SessionExpired>());
    expect(mapBackendError(const PostgrestException(message: 'x', code: 'LV409', hint: 'slot_conflict')), isA<SlotConflict>());
    expect(mapBackendError(const PostgrestException(message: 'x', code: 'LV409', hint: 'hold_expired')), isA<HoldExpired>());
    expect(mapBackendError(const PostgrestException(message: 'bad', code: 'LV422')), isA<ValidationFailure>());
    expect(mapBackendError(const PostgrestException(message: 'boom', code: 'XX000')), isA<UnknownFailure>());
  });

  test('image validation: type and size', () {
    expect(validateImage(1000, 'image/png'), isNull);
    expect(validateImage(1000, 'application/pdf'), isNotNull);
    expect(validateImage(kMaxUploadBytes + 1, 'image/jpeg'), isNotNull);
    expect(validateImage(0, 'image/jpeg'), isNotNull);
  });

  test('mock upload rejects invalid files and accepts valid ones', () async {
    final svc = MockImageUploadService();
    expect(
      () => svc.upload(bytes: Uint8List(10), filename: 'a.gif', mimeType: 'image/gif', entityType: 'avatar'),
      throwsA(isA<ValidationFailure>()),
    );
    final ok = await svc.upload(bytes: Uint8List(10), filename: 'a.png', mimeType: 'image/png', entityType: 'avatar', entityId: 'u1');
    expect(ok.url, startsWith('https://'));
  });
}
