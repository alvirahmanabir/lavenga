import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/clock/clock.dart';
import '../../core/errors/app_failure.dart';
import '../../domain/enums.dart';
import '../../domain/models/booking.dart';
import '../../domain/models/catalogue.dart';
import '../../domain/models/user.dart';
import '../../domain/repositories/catalogue_repositories.dart';
import '../../domain/repositories/engagement_repositories.dart';
import '../../domain/services/availability_service.dart';
import 'supabase_mappers.dart';

/// Like [_guard], then tells the app to refresh (every data provider watches dbVersionProvider).
Future<T> _write<T>(void Function()? onChange, Future<T> Function() run) async {
  final out = await _guard(run);
  onChange?.call();
  return out;
}

Future<T> _guard<T>(Future<T> Function() run) async {
  try {
    return await run();
  } catch (e) {
    throw mapBackendError(e);
  }
}

Studio studioFromRow(Map<String, dynamic> r) => Studio.fromJson({
      'id': r['id'],
      'name': r['name'],
      'description': r['description'] ?? '',
      'address': r['address'] ?? '',
      'area': r['area'] ?? '',
      'city': r['city'] ?? 'Dhaka',
      'image_url': r['image_url'] ?? '',
      'created_at': r['created_at'],
      'archived': r['archived'] ?? false,
      'utc_offset_minutes': r['utc_offset_minutes'] ?? 360,
    });

SpaceCategory categoryFromRow(Map<String, dynamic> r) => SpaceCategory.fromJson({
      'id': r['id'],
      'name': r['name'],
      'icon': r['icon'] ?? 'camera',
      'active': r['active'] ?? true,
    });

/// DB row -> StudioSpace. `images` is stored as [{url, public_id}] so Cloudinary assets can be removed later.
StudioSpace spaceFromRow(Map<String, dynamic> r) => StudioSpace.fromJson({
      'id': r['id'],
      'code': r['code'],
      'studio_id': r['studio_id'],
      'name': r['name'],
      'category_id': r['category_id'],
      'description': r['description'] ?? '',
      'images': [
        for (final i in (r['images'] as List? ?? const []))
          if (i is Map) i['url'] as String else i as String,
      ],
      'video_url': r['video_url'],
      'facilities': r['facilities'] ?? const <String>[],
      'equipment': r['equipment'] ?? const <String>[],
      'rules': r['rules'] ?? const <String>[],
      'capacity': r['capacity'],
      'dimensions': r['dimensions'] ?? '',
      'hourly_rate_minor': (r['hourly_rate'] as num).toInt(),
      'discount_bp': r['discount_bp'],
      'hours': {
        'open_minute': r['open_minute'],
        'close_minute': r['close_minute'],
        'closed_weekdays': r['closed_weekdays'] ?? const <int>[],
      },
      'min_minutes': r['min_minutes'],
      'max_minutes': r['max_minutes'],
      'buffer_minutes': r['buffer_minutes'],
      'status': r['status'],
      'rating_avg': r['rating_avg'] ?? 0,
      'rating_count': r['rating_count'] ?? 0,
      'popularity': r['popularity'] ?? 0,
      'created_at': r['created_at'],
    });

class SupabaseStudioRepository implements StudioRepository {
  SupabaseStudioRepository(this._db, {this.onChange});
  final SupabaseClient _db;
  final void Function()? onChange;
  final void Function()? onChange;

  @override
  Future<List<Studio>> listStudios({bool includeArchived = false}) => _guard(() async {
        final rows = await _db.from('studios').select().order('name');
        final all = [for (final r in rows) studioFromRow(r)];
        return includeArchived ? all : all.where((s) => !s.archived).toList();
      });

  @override
  Future<Studio> getStudio(String id) => _guard(() async {
        final r = await _db.from('studios').select().eq('id', id).maybeSingle();
        if (r == null) throw const NotFoundFailure('studio');
        return studioFromRow(r);
      });

  /// Administrator only. The studios table policy rejects everyone else.
  @override
  Future<Studio> saveStudio(Studio studio, {required AppUser actor}) => _write(onChange, () async {
        if (studio.name.trim().isEmpty) throw const ValidationFailure('Studio name is required');
        final existing = await _db.from('studios').select('id').eq('id', studio.id).maybeSingle();
        final row = {
          'name': studio.name.trim(),
          'description': studio.description,
          'address': studio.address,
          'area': studio.area,
          'city': studio.city,
          if (studio.imageUrl.isNotEmpty) 'image_url': studio.imageUrl,
          'archived': studio.archived,
        };
        final saved = existing == null
            ? await _db.from('studios').insert(row).select().single()
            : await _db.from('studios').update(row).eq('id', studio.id).select().single();
        return studioFromRow(saved);
      });

  @override
  Future<void> archiveStudio(String id, {required AppUser actor}) => _write(onChange, () async {
        await _db.from('studios').update({'archived': true}).eq('id', id);
      });
}

class SupabaseSpaceRepository implements SpaceRepository {
  SupabaseSpaceRepository(this._db, this._clock, {this.onChange});
  final SupabaseClient _db;
  final Clock _clock;
  final void Function()? onChange;

  Future<Map<String, Studio>> _studios() async {
    final rows = await _db.from('studios').select();
    return {for (final r in rows) r['id'] as String: studioFromRow(r)};
  }

  Future<Map<String, SpaceCategory>> _cats() async {
    final rows = await _db.from('space_categories').select();
    return {for (final r in rows) r['id'] as String: categoryFromRow(r)};
  }

  @override
  Future<List<StudioSpace>> listSpaces(SpaceQuery q) => _guard(() async {
        final rows = await _db.from('spaces').select();
        final studios = await _studios();
        final cats = await _cats();
        final spaces = [for (final r in rows) spaceFromRow(r)];
        final tokens = q.text.toLowerCase().split(RegExp(r'\s+')).where((t) => t.isNotEmpty).toList();
        final now = _clock.now();

        bool basic(StudioSpace s) {
          final studio = studios[s.studioId];
          if (s.status == SpaceStatus.archived) return false;
          if (!q.includeInactive) {
            if (s.status != SpaceStatus.active) return false;
            if (studio == null || studio.archived) return false;
          }
          if (q.studioIds != null && !q.studioIds!.contains(s.studioId)) return false;
          if (q.studioId != null && s.studioId != q.studioId) return false;
          if (q.categoryId != null && s.categoryId != q.categoryId) return false;
          if (tokens.isNotEmpty) {
            final hay = [
              s.name, s.code, studio?.name ?? '', studio?.location ?? '', studio?.address ?? '',
              cats[s.categoryId]?.name ?? '', s.description, ...s.facilities, ...s.equipment,
            ].join(' ').toLowerCase();
            if (!tokens.every(hay.contains)) return false;
          }
          final rate = s.discountedRate;
          if (q.minPrice != null && rate < q.minPrice!) return false;
          if (q.maxPrice != null && rate > q.maxPrice!) return false;
          if (q.minRating > 0 && (s.ratingCount == 0 || s.ratingAvg < q.minRating)) return false;
          if (q.minCapacity != null && s.capacity < q.minCapacity!) return false;
          if (q.facilities.isNotEmpty && !q.facilities.every(s.facilities.contains)) return false;
          if (q.equipment.isNotEmpty && !q.equipment.every(s.equipment.contains)) return false;
          if (q.discountOnly && !s.hasDiscount) return false;
          return true;
        }

        var list = spaces.where(basic).toList();
        if (q.date != null) {
          final keep = <StudioSpace>[];
          for (final s in list) {
            final busy = await _busy(s.id);
            final slots = AvailabilityService.startSlots(space: s, dayStart: q.date!, busy: busy, now: now);
            if (q.startMinute != null) {
              final start = q.date!.add(Duration(minutes: q.startMinute!));
              final hit = slots.where((x) => x.start == start);
              if (hit.isNotEmpty && hit.first.state == SlotState.available) keep.add(s);
            } else if (slots.any((x) => x.state == SlotState.available)) {
              keep.add(s);
            }
          }
          list = keep;
        }

        final settings = await _db.from('platform_settings').select('featured_space_ids').maybeSingle();
        final featured = {for (final id in (settings?['featured_space_ids'] as List? ?? const [])) id as String};
        switch (q.sort) {
          case SpaceSort.recommended:
            double score(StudioSpace s) => s.popularity + s.ratingAvg * 8 + (featured.contains(s.id) ? 25 : 0);
            list.sort((a, b) => score(b).compareTo(score(a)));
          case SpaceSort.priceLow:
            list.sort((a, b) => a.discountedRate.compareTo(b.discountedRate));
          case SpaceSort.priceHigh:
            list.sort((a, b) => b.discountedRate.compareTo(a.discountedRate));
          case SpaceSort.rating:
            list.sort((a, b) {
              final byAvg = b.ratingAvg.compareTo(a.ratingAvg);
              return byAvg != 0 ? byAvg : b.ratingCount.compareTo(a.ratingCount);
            });
          case SpaceSort.popularity:
            list.sort((a, b) => b.popularity.compareTo(a.popularity));
          case SpaceSort.newest:
            list.sort((a, b) => b.createdAt.compareTo(a.createdAt));
        }
        return list;
      });

  @override
  Future<StudioSpace> getSpace(String id) => _guard(() async {
        final r = await _db.from('spaces').select().eq('id', id).maybeSingle();
        if (r == null) throw const NotFoundFailure('space');
        return spaceFromRow(r);
      });

  Map<String, dynamic> _payload(StudioSpace s) => {
        'category_id': s.categoryId,
        'name': s.name,
        'description': s.description,
        'hourly_rate': s.hourlyRate.minor,
        'discount_bp': s.discountBp,
        'capacity': s.capacity,
        'dimensions': s.dimensions,
        'video_url': s.videoUrl,
        'facilities': s.facilities,
        'equipment': s.equipment,
        'rules': s.rules,
        'open_minute': s.hours.openMinute,
        'close_minute': s.hours.closeMinute,
        'closed_weekdays': s.hours.closedWeekdays,
        'min_minutes': s.minMinutes,
        'max_minutes': s.maxMinutes,
        'buffer_minutes': s.bufferMinutes,
        'status': s.status.name,
      };

  /// The RPC re-checks role, studio scope and the pricing/create permissions. Nothing here is trusted.
  @override
  Future<StudioSpace> saveSpace(StudioSpace space, {required AppUser actor}) => _write(onChange, () async {
        if (space.name.trim().isEmpty) throw const ValidationFailure('Space name is required');
        final existing = await _db.from('spaces').select('id').eq('id', space.id).maybeSingle();
        final String id;
        if (existing == null) {
          id = await _db.rpc('save_space', params: {
            'p_id': null,
            'p': {..._payload(space), 'studio_id': space.studioId, 'code': space.code},
          }) as String;
        } else {
          await _db.rpc('save_space', params: {'p_id': space.id, 'p': _payload(space)});
          id = space.id;
        }
        return getSpace(id);
      });

  @override
  Future<StudioSpace> setSpaceStatus(String id, SpaceStatus status, {required AppUser actor}) =>
      _write(onChange, () async {
        await _db.rpc('save_space', params: {'p_id': id, 'p': {'status': status.name}});
        return getSpace(id);
      });

  @override
  Future<String> nextSpaceCode(String studioId) => _guard(() async {
        final studio = await _db.from('studios').select('name').eq('id', studioId).maybeSingle();
        final letters = ((studio?['name'] as String?) ?? 'LV').replaceAll(RegExp(r'[^A-Za-z]'), '').toUpperCase();
        final prefix = 'LV-${letters.length >= 3 ? letters.substring(0, 3) : letters.padRight(3, 'X')}';
        final rows = await _db.from('spaces').select('code').like('code', '$prefix-%');
        var max = 0;
        for (final r in rows) {
          final n = int.tryParse((r['code'] as String).split('-').last) ?? 0;
          if (n > max) max = n;
        }
        return '$prefix-${(max + 1).toString().padLeft(2, '0')}';
      });

  @override
  Future<List<SpaceCategory>> listCategories({bool includeInactive = false}) => _guard(() async {
        final rows = await _db.from('space_categories').select().order('name');
        final all = [for (final r in rows) categoryFromRow(r)];
        return includeInactive ? all : all.where((c) => c.active).toList();
      });

  @override
  Future<SpaceCategory> saveCategory(SpaceCategory category, {required AppUser actor}) => _write(onChange, () async {
        if (category.name.trim().isEmpty) throw const ValidationFailure('Category name is required');
        final existing = await _db.from('space_categories').select('id').eq('id', category.id).maybeSingle();
        final row = {'name': category.name.trim(), 'icon': category.icon, 'active': category.active};
        final saved = existing == null
            ? await _db.from('space_categories').insert(row).select().single()
            : await _db.from('space_categories').update(row).eq('id', category.id).select().single();
        return categoryFromRow(saved);
      });

  Future<List<BusyInterval>> _busy(String spaceId) async {
    final rows = await _db.rpc('space_busy', params: {'p_space': spaceId}) as List;
    return [
      for (final r in rows)
        BusyInterval(
          BookingSchedule(start: DateTime.parse(r['starts_at'] as String).toUtc(), end: DateTime.parse(r['ends_at'] as String).toUtc()),
          switch (r['state'] as String) {
            'confirmed' => SlotState.confirmed,
            'pending' => SlotState.pending,
            _ => SlotState.unavailable,
          },
        ),
    ];
  }

  @override
  Future<List<BusyInterval>> busyIntervals(String spaceId) => _guard(() => _busy(spaceId));

  @override
  Future<List<SpaceAvailability>> listBlocks(String spaceId) => _guard(() async {
        final rows = await _db.from('space_blocks').select().eq('space_id', spaceId).order('starts_at');
        return [
          for (final r in rows)
            SpaceAvailability.fromJson({
              'id': r['id'],
              'space_id': r['space_id'],
              'start': r['starts_at'],
              'end': r['ends_at'],
              'reason': r['reason'],
            }),
        ];
      });

  @override
  Future<SpaceAvailability> addBlock(String spaceId,
          {required DateTime start, required DateTime end, required String reason, required AppUser actor}) =>
      _write(onChange, () async {
        final id = await _db.rpc('add_space_block', params: {
          'p_space': spaceId,
          'p_start': start.toUtc().toIso8601String(),
          'p_end': end.toUtc().toIso8601String(),
          'p_reason': reason,
        }) as String;
        return SpaceAvailability(id: id, spaceId: spaceId, start: start.toUtc(), end: end.toUtc(), reason: reason.trim());
      });

  @override
  Future<void> removeBlock(String blockId, {required AppUser actor}) =>
      _write(onChange, () async => _db.rpc('remove_space_block', params: {'p_id': blockId}));
}

/// Favourites live in the database; "recently viewed" is a per-session convenience kept in memory.
class SupabaseFavoriteRepository implements FavoriteRepository {
  SupabaseFavoriteRepository(this._db, {this.onChange});
  final SupabaseClient _db;
  final List<String> _viewed = [];

  @override
  Future<Set<String>> favoriteIds(String userId) => _guard(() async {
        final rows = await _db.from('favorites').select('space_id').eq('user_id', userId);
        return {for (final r in rows) r['space_id'] as String};
      });

  @override
  Future<bool> toggle(String userId, String spaceId) => _write(onChange, () async {
        final has = await _db.from('favorites').select('space_id').eq('user_id', userId).eq('space_id', spaceId).maybeSingle();
        if (has != null) {
          await _db.from('favorites').delete().eq('user_id', userId).eq('space_id', spaceId);
          return false;
        }
        await _db.from('favorites').insert({'user_id': userId, 'space_id': spaceId});
        return true;
      });

  Future<List<StudioSpace>> _byIds(List<String> ids) async {
    if (ids.isEmpty) return const [];
    final rows = await _db.from('spaces').select().inFilter('id', ids);
    final map = {for (final r in rows) r['id'] as String: spaceFromRow(r)};
    return [for (final id in ids) if (map[id] != null) map[id]!];
  }

  @override
  Future<List<StudioSpace>> listFavorites(String userId) => _guard(() async {
        final rows = await _db.from('favorites').select('space_id').eq('user_id', userId).order('created_at', ascending: false);
        return _byIds([for (final r in rows) r['space_id'] as String]);
      });

  @override
  Future<List<StudioSpace>> recentlyViewed(String userId) => _guard(() => _byIds(_viewed.take(10).toList()));

  @override
  Future<void> markViewed(String userId, String spaceId) async {
    _viewed.remove(spaceId);
    _viewed.insert(0, spaceId);
  }
}
