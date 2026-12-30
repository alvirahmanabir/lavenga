import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'dart:convert';

import '../../core/config/app_env.dart';
import '../../core/errors/app_failure.dart';

class UploadedImage {
  const UploadedImage({required this.url, required this.publicId});
  final String url;
  final String publicId;
}

/// Sends an image to the `upload-image` Edge Function, which validates it, uploads it to
/// Cloudinary with server-side credentials and stores the URL in Supabase.
/// The app never sees any Cloudinary secret.
abstract class ImageUploadService {
  /// [entityType]: avatar | studio | space | banner | support.
  Future<UploadedImage> upload({
    required Uint8List bytes,
    required String filename,
    required String mimeType,
    required String entityType,
    String? entityId,
  });
}

const kMaxUploadBytes = 5 * 1024 * 1024;
const kAllowedImageTypes = {'image/jpeg', 'image/png', 'image/webp'};

/// Client-side pre-checks give instant feedback; the server repeats them authoritatively.
String? validateImage(int bytes, String mimeType) {
  if (!kAllowedImageTypes.contains(mimeType)) return 'Only JPEG, PNG or WebP images are allowed';
  if (bytes <= 0) return 'That file is empty';
  if (bytes > kMaxUploadBytes) return 'Images must be under 5 MB';
  return null;
}

class SupabaseImageUploadService implements ImageUploadService {
  SupabaseImageUploadService(this._db, {http.Client? client}) : _http = client ?? http.Client();
  final SupabaseClient _db;
  final http.Client _http;

  @override
  Future<UploadedImage> upload({
    required Uint8List bytes,
    required String filename,
    required String mimeType,
    required String entityType,
    String? entityId,
  }) async {
    final problem = validateImage(bytes.length, mimeType);
    if (problem != null) throw ValidationFailure(problem, field: 'file');
    final token = _db.auth.currentSession?.accessToken;
    if (token == null) throw const SessionExpired();
    final req = http.MultipartRequest('POST', Uri.parse('${AppEnv.supabaseUrl}/functions/v1/upload-image'))
      ..headers['Authorization'] = 'Bearer $token'
      ..headers['apikey'] = AppEnv.supabaseAnonKey
      ..fields['entity_type'] = entityType
      ..fields['entity_id'] = entityId ?? ''
      ..files.add(http.MultipartFile.fromBytes('file', bytes, filename: filename, contentType: MediaType.parse(mimeType)));
    try {
      final res = await http.Response.fromStream(await _http.send(req).timeout(const Duration(seconds: 60)));
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      if (res.statusCode == 200) return UploadedImage(url: body['url'] as String, publicId: body['public_id'] as String);
      final err = (body['error'] as Map?) ?? const {};
      final msg = err['message'] as String? ?? 'Upload failed. Please try again.';
      switch (res.statusCode) {
        case 401:
          throw const SessionExpired();
        case 403:
          throw Forbidden(msg);
        case 422:
          throw ValidationFailure(msg, field: err['field'] as String?);
        default:
          throw const NetworkFailure();
      }
    } on AppFailure {
      rethrow;
    } catch (_) {
      throw const NetworkFailure();
    }
  }
}

/// Demo mode: no network, returns a deterministic placeholder so screens still work offline.
class MockImageUploadService implements ImageUploadService {
  @override
  Future<UploadedImage> upload({
    required Uint8List bytes,
    required String filename,
    required String mimeType,
    required String entityType,
    String? entityId,
  }) async {
    final problem = validateImage(bytes.length, mimeType);
    if (problem != null) throw ValidationFailure(problem, field: 'file');
    final seed = Object.hash(entityType, entityId, bytes.length).abs();
    return UploadedImage(url: 'https://picsum.photos/seed/up$seed/600/600', publicId: 'mock/$seed');
  }
}
