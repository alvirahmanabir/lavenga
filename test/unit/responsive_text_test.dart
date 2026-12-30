import 'package:flutter_test/flutter_test.dart';
import 'package:lavenga/core/theme/responsive_text.dart';

void main() {
  test('fluid text scale is clamped and monotonic', () {
    expect(fluidTextScale(280), 0.92);
    expect(fluidTextScale(2000), 1.15);
    expect(fluidTextScale(390), lessThan(fluidTextScale(768)));
    expect(fluidTextScale(390), closeTo(1.0, 0.001));
  });
}
