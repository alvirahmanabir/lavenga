import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/config/app_env.dart';
import '../../core/errors/app_failure.dart';
import '../../domain/enums.dart';
import '../../domain/models/user.dart';
import '../../domain/repositories/account_repositories.dart';
import 'supabase_mappers.dart';

/// Supabase Auth implementation of [AuthRepository].
/// Passwords, hashing, sessions and refresh tokens are handled by Supabase Auth.
class SupabaseAuthRepository implements AuthRepository {
  SupabaseAuthRepository(this._db);
  final SupabaseClient _db;
  GoTrueClient get _auth => _db.auth;

  static final _phone = RegExp(r'^(?:\+?88)?(01[3-9]\d{8})$');

  /// Bangladesh mobile -> +8801XXXXXXXXX, otherwise null (treated as email).
  String? _asPhone(String id) {
    final m = _phone.firstMatch(id.replaceAll(RegExp(r'[\s-]'), ''));
    return m == null ? null : '+88${m[1]}';
  }

  Future<AppUser> loadProfile(String id) async {
    final p = await _db.from('profiles').select().eq('id', id).single();
    final customer = await _db.from('my_customer_profile').select().maybeSingle();
    final mgr = await _db.from('manager_profiles').select().eq('user_id', id).maybeSingle();
    final studios = mgr == null
        ? <String>[]
        : [for (final r in await _db.from('manager_studios').select('studio_id').eq('user_id', id)) r['studio_id'] as String];
    return userFromRows(p, customer: customer, manager: mgr, studioIds: studios);
  }

  @override
  Future<AppUser?> restoreSession() async {
    final s = _auth.currentSession;
    if (s == null) return null;
    try {
      return await loadProfile(s.user.id);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<AppUser> signIn({required String identifier, required String password}) async {
    final phone = _asPhone(identifier.trim());
    try {
      final res = phone != null
          ? await _auth.signInWithPassword(phone: phone, password: password)
          : await _auth.signInWithPassword(email: identifier.trim(), password: password);
      return await loadProfile(res.user!.id);
    } on AuthException {
      // One generic message: never reveal whether the account exists.
      throw const ValidationFailure('Incorrect email, phone or password');
    } catch (e) {
      throw mapBackendError(e);
    }
  }

  @override
  Future<AppUser> register({
    required String fullName,
    required String password,
    String? email,
    String? phone,
  }) async {
    final p = phone == null || phone.trim().isEmpty ? null : _asPhone(phone.trim());
    final e = email == null || email.trim().isEmpty ? null : email.trim();
    if (e == null && p == null) throw const ValidationFailure('Enter an email or a phone number');
    try {
      final res = await _auth.signUp(email: e, phone: e == null ? p : null, password: password, data: {'full_name': fullName.trim()}, emailRedirectTo: AppEnv.authRedirectUrl);
      final user = res.user;
      if (user == null) throw const UnknownFailure();
      // With "Confirm email" disabled Supabase returns a session; otherwise the user must verify first.
      if (res.session != null) return await loadProfile(user.id);
      return AppUser(
        id: user.id, role: UserRole.customer, fullName: fullName.trim(), email: e, phone: p,
        verified: false, createdAt: DateTime.now().toUtc(),
      );
    } on AuthException catch (ex) {
      final msg = ex.message.toLowerCase();
      if (msg.contains('already')) {
        throw ValidationFailure('An account with this ${e != null ? 'email' : 'phone number'} already exists',
            field: e != null ? 'email' : 'phone');
      }
      throw ValidationFailure(ex.message);
    }
  }

  @override
  Future<AppUser> verifyOtp({required String userId, required String code}) async {
    // `userId` carries the email for Supabase email OTPs (see register/resend).
    try {
      final res = await _auth.verifyOTP(type: OtpType.signup, email: userId, token: code.trim());
      return await loadProfile(res.user!.id);
    } on AuthException {
      throw const ValidationFailure('That code is incorrect or has expired. Please try again.');
    }
  }

  @override
  Future<void> resendOtp(String userId) async {
    try {
      await _auth.resend(type: OtpType.signup, email: userId);
    } on AuthException catch (e) {
      throw ValidationFailure(e.message);
    }
  }

  /// Returns the identifier itself (not a user id) so the response never reveals whether an account exists.
  @override
  Future<String> requestPasswordReset(String identifier) async {
    final id = identifier.trim();
    if (_asPhone(id) != null) throw const ValidationFailure('Password reset by SMS is not enabled yet. Please use your email.');
    try {
      await _auth.resetPasswordForEmail(id, redirectTo: AppEnv.authRedirectUrl);
    } on AuthException catch (_) {/* neutral response */}
    return id;
  }

  @override
  Future<void> resetPassword({required String userId, required String code, required String newPassword}) async {
    try {
      await _auth.verifyOTP(type: OtpType.recovery, email: userId, token: code.trim());
      await _auth.updateUser(UserAttributes(password: newPassword));
      await _auth.signOut();
    } on AuthException {
      throw const ValidationFailure('That code is incorrect or has expired. Please try again.');
    }
  }

  @override
  Future<void> signOut() => _auth.signOut();
}
