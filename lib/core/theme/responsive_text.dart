import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

/// Fluid typography, the Flutter equivalent of CSS `clamp()`.
///
/// Scale is 1.0 at 390dp (a standard phone), shrinks gently on very small
/// phones (min 0.92) and grows on tablets/desktop (max 1.15). It multiplies
/// the user's own accessibility text scale, which is itself capped at 1.5 so
/// layouts cannot break.
double fluidTextScale(double width) {
  if (width <= 390) return (0.92 + (width - 320) * 0.08 / 70).clamp(0.92, 1.0);
  return (1.0 + (width - 390) * 0.15 / 710).clamp(1.0, 1.15);
}

class FluidText extends StatelessWidget {
  const FluidText({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    final user = mq.textScaler.scale(1.0);
    final total = math.min(user * fluidTextScale(mq.size.width), 1.5 * 1.15);
    return MediaQuery(
      data: mq.copyWith(textScaler: TextScaler.linear(total)),
      child: child,
    );
  }
}
