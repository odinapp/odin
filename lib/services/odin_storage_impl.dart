import 'dart:convert';

import 'package:odin_core/odin_core.dart' as core;
import 'package:shared_preferences/shared_preferences.dart';

/// Flutter implementation of [core.OdinStorage] backed by [SharedPreferences].
class OdinStorageImpl implements core.OdinStorage {
  static const _pendingUploadsKey = 'pending_uploads_v3';

  SharedPreferences? _preferences;

  @override
  Future<void> init() async {
    _preferences ??= await SharedPreferences.getInstance();
  }

  @override
  Future<List<core.PendingUpload>> loadPendingUploads() async {
    final prefs = _preferences ?? await SharedPreferences.getInstance();
    _preferences = prefs;
    final raw = prefs.getString(_pendingUploadsKey);
    if (raw == null || raw.isEmpty) return [];
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on Object {
      return [];
    }
    if (decoded is! List) return [];
    final items = <core.PendingUpload>[];
    for (final entry in decoded) {
      if (entry is! Map) continue;
      try {
        items.add(
          core.PendingUpload.fromJson(Map<String, dynamic>.from(entry)),
        );
      } on Object {
        // Skip corrupted or incompatible entries.
      }
    }
    return items;
  }

  @override
  Future<void> savePendingUploads(List<core.PendingUpload> list) async {
    final prefs = _preferences ?? await SharedPreferences.getInstance();
    _preferences = prefs;
    await prefs.setString(
      _pendingUploadsKey,
      jsonEncode(list.map((e) => e.toJson()).toList()),
    );
  }
}
