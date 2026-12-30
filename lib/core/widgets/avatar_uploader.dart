import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';

import '../../data/supabase/image_upload_service.dart';
import '../config/app_env.dart';
import '../di/providers.dart';
import '../session/session.dart';
import '../theme/app_tokens.dart';
import 'app_button.dart';
import 'app_image.dart';
import 'feedback.dart';

String? _sniffMime(Uint8List b) {
  if (b.length >= 3 && b[0] == 0xff && b[1] == 0xd8 && b[2] == 0xff) return 'image/jpeg';
  if (b.length >= 4 && b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4e && b[3] == 0x47) return 'image/png';
  if (b.length >= 12 && b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46) return 'image/webp';
  return null;
}

/// Profile photo with a "Change photo" action. Upload goes through the backend
/// (Cloudinary) in live mode; the stored URL is what the UI then displays.
class AvatarUploader extends ConsumerStatefulWidget {
  const AvatarUploader({super.key});
  @override
  ConsumerState<AvatarUploader> createState() => _AvatarUploaderState();
}

class _AvatarUploaderState extends ConsumerState<AvatarUploader> {
  bool _busy = false;

  Future<void> _pick() async {
    final user = ref.read(currentUserProvider);
    final picked = await ImagePicker().pickImage(source: ImageSource.gallery, maxWidth: 1600, imageQuality: 88);
    if (picked == null || !mounted) return;
    setState(() => _busy = true);
    final ok = await runGuarded(context, () async {
      final bytes = await picked.readAsBytes();
      final mime = _sniffMime(bytes) ?? '';
      final uploaded = await ref.read(imageUploadServiceProvider).upload(
            bytes: bytes, filename: picked.name, mimeType: mime, entityType: 'avatar', entityId: user.id);
      // Live mode: the Edge Function already saved the URL in Supabase. Demo mode saves it locally.
      if (!AppEnv.useSupabase) {
        await ref.read(userRepositoryProvider).updateCustomerProfile(user.id, avatarUrl: uploaded.url);
      }
      ref.read(dbVersionProvider.notifier).bump();
    });
    if (mounted) {
      setState(() => _busy = false);
      if (ok) showAppSnack(context, 'Profile photo updated');
    }
  }

  @override
  Widget build(BuildContext context) {
    final u = ref.watch(currentUserProvider);
    return Column(mainAxisSize: MainAxisSize.min, children: [
      UserAvatar(name: u.fullName, url: u.customer?.avatarUrl, radius: 44),
      const SizedBox(height: AppSpacing.md),
      AppButton(
        label: _busy ? 'Uploading…' : 'Change photo',
        icon: Icons.photo_camera_outlined,
        kind: AppButtonKind.secondary,
        expand: false,
        onPressed: _busy ? null : _pick,
      ),
    ]);
  }
}
