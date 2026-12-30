/// Build-time configuration. Provide with:
///   flutter run --dart-define=SUPABASE_URL=https://xxxx.supabase.co --dart-define=SUPABASE_ANON_KEY=eyJ...
/// Only the public anon key belongs here. The service-role key and the
/// Cloudinary / SSLCommerz secrets live in Edge Function secrets, never in the app.
abstract final class AppEnv {
  static const supabaseUrl = String.fromEnvironment('SUPABASE_URL');
  static const supabaseAnonKey = String.fromEnvironment('SUPABASE_ANON_KEY');

  /// Where Supabase email links (confirm email, reset password) send the user back to the app.
  /// Add this exact URL to Supabase > Authentication > URL Configuration > Redirect URLs.
  static const authRedirectUrl = 'lavenga://auth-callback';

  /// When false the app runs fully on local mock data (demo mode).
  static bool get useSupabase => supabaseUrl.isNotEmpty && supabaseAnonKey.isNotEmpty;
}
