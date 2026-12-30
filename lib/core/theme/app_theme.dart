import 'package:material_ui/material_ui.dart';

import 'app_tokens.dart';

abstract final class AppTheme {
  static ThemeData light() {
    const scheme = ColorScheme.light(
      primary: AppColors.ink,
      onPrimary: AppColors.paper,
      secondary: AppColors.terracotta,
      onSecondary: Colors.white,
      surface: AppColors.card,
      onSurface: AppColors.ink,
      error: AppColors.error,
      onError: Colors.white,
      outline: AppColors.line,
      outlineVariant: AppColors.line,
    );

    final textTheme = _textTheme();

    OutlineInputBorder border(Color color, [double width = 1]) =>
        OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadii.field),
          borderSide: BorderSide(color: color, width: width),
        );

    return ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      scaffoldBackgroundColor: AppColors.paper,
      textTheme: textTheme,
      fontFamily: AppFonts.body,
      extensions: const [LavengaStatusColors.light],
      appBarTheme: AppBarTheme(
        backgroundColor: AppColors.paper,
        foregroundColor: AppColors.ink,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleTextStyle: textTheme.titleLarge,
      ),
      cardTheme: CardThemeData(
        color: AppColors.card,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadii.card),
          side: const BorderSide(color: AppColors.line),
        ),
      ),
      dividerTheme: const DividerThemeData(color: AppColors.line, space: 1),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: AppColors.card,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.lg,
          vertical: AppSpacing.md,
        ),
        border: border(AppColors.line),
        enabledBorder: border(AppColors.line),
        focusedBorder: border(AppColors.ink, 1.5),
        errorBorder: border(AppColors.error),
        focusedErrorBorder: border(AppColors.error, 1.5),
      ),
      listTileTheme: const ListTileThemeData(textColor: AppColors.ink, iconColor: AppColors.ink),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: AppColors.card,
        indicatorColor: AppColors.ink.withValues(alpha: 0.08),
        labelTextStyle: WidgetStatePropertyAll(textTheme.labelMedium),
      ),
      // Root cause of the "black filter" bug: selected chips were filled with
      // ink but kept the default (dark) label and check colours, so the text
      // vanished. Every state now sets its own readable foreground.
      chipTheme: ChipThemeData(
        shape: const StadiumBorder(side: BorderSide(color: AppColors.line)),
        backgroundColor: AppColors.card,
        selectedColor: AppColors.ink,
        disabledColor: AppColors.line.withValues(alpha: 0.5),
        checkmarkColor: AppColors.paper,
        iconTheme: const IconThemeData(size: 18),
        labelStyle: WidgetStateTextStyle.resolveWith((states) {
          final base = textTheme.labelLarge!;
          if (states.contains(WidgetState.disabled)) {
            return base.copyWith(color: AppColors.mutedText);
          }
          if (states.contains(WidgetState.selected)) {
            return base.copyWith(color: AppColors.paper);
          }
          return base.copyWith(color: AppColors.ink);
        }),
        secondaryLabelStyle: textTheme.labelLarge!.copyWith(color: AppColors.paper),
        side: const BorderSide(color: AppColors.line),
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: ButtonStyle(
          backgroundColor: WidgetStateProperty.resolveWith((states) =>
              states.contains(WidgetState.selected) ? AppColors.ink : AppColors.card),
          foregroundColor: WidgetStateProperty.resolveWith((states) =>
              states.contains(WidgetState.selected) ? AppColors.paper : AppColors.ink),
          side: const WidgetStatePropertyAll(BorderSide(color: AppColors.line)),
        ),
      ),
      dropdownMenuTheme: DropdownMenuThemeData(
        textStyle: textTheme.bodyLarge,
        menuStyle: const MenuStyle(
          backgroundColor: WidgetStatePropertyAll(AppColors.card),
          surfaceTintColor: WidgetStatePropertyAll(Colors.transparent),
        ),
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: AppColors.card,
        surfaceTintColor: Colors.transparent,
        textStyle: textTheme.bodyLarge,
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: AppColors.ink,
        contentTextStyle: textTheme.bodyMedium?.copyWith(color: AppColors.paper),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadii.field),
        ),
      ),
    );
  }

  static TextTheme _textTheme() {
    TextStyle display(double size, double height) => TextStyle(
          fontFamily: AppFonts.display,
          fontSize: size,
          height: height / size,
          fontWeight: FontWeight.w600,
          color: AppColors.ink,
        );
    TextStyle body(double size, double height,
            {FontWeight weight = FontWeight.w400, Color? color}) =>
        TextStyle(
          fontFamily: AppFonts.body,
          fontSize: size,
          height: height / size,
          fontWeight: weight,
          color: color ?? AppColors.ink,
        );

    return TextTheme(
      displaySmall: display(32, 40),
      headlineMedium: display(24, 32),
      headlineSmall: display(20, 28),
      titleLarge: display(20, 28),
      titleMedium: body(16, 24, weight: FontWeight.w600),
      bodyLarge: body(16, 24),
      bodyMedium: body(14, 20),
      bodySmall: body(12, 16, color: AppColors.mutedText),
      labelLarge: body(14, 20, weight: FontWeight.w600),
      labelMedium: body(12, 16, weight: FontWeight.w600),
    );
  }
}
