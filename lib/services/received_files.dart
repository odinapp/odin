import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class ReceivedFile {
  const ReceivedFile({
    required this.name,
    required this.path,
    required this.extracted,
    required this.size,
    required this.fileCount,
    required this.at,
  });

  final String name;
  final String path;
  final bool extracted;
  final int size;
  final int fileCount;
  final DateTime at;

  factory ReceivedFile.fromJson(Map<String, dynamic> json) {
    final name = json['name'];
    final path = json['path'];
    final extracted = json['extracted'];
    final size = json['size'];
    final fileCount = json['fileCount'];
    final at = json['at'];
    if (name is! String ||
        path is! String ||
        path.isEmpty ||
        extracted is! bool ||
        size is! int ||
        fileCount is! int ||
        at is! String) {
      throw const FormatException('Invalid ReceivedFile entry');
    }
    return ReceivedFile(
      name: name,
      path: path,
      extracted: extracted,
      size: size,
      fileCount: fileCount,
      at: DateTime.parse(at),
    );
  }

  Map<String, dynamic> toJson() => {
    'name': name,
    'path': path,
    'extracted': extracted,
    'size': size,
    'fileCount': fileCount,
    'at': at.toUtc().toIso8601String(),
  };

  ReceivedFile _withPath(String path) => ReceivedFile(
    name: name,
    path: path,
    extracted: extracted,
    size: size,
    fileCount: fileCount,
    at: at,
  );
}

class ReceivedFiles extends ValueNotifier<List<ReceivedFile>> {
  ReceivedFiles({Future<String?> Function()? baseDir})
    : _baseDir = baseDir,
      super(const []);

  static var instance = ReceivedFiles();

  static const _storageKey = 'received_files_v1';
  static const _maxEntries = 50;

  final Future<String?> Function()? _baseDir;
  Future<void>? _loadFuture;
  Future<void> _writeChain = Future.value();

  Future<void> load() => _loadFuture ??= _read();

  Future<void> add(core.DownloadResult r) => _enqueueWrite(() async {
    await load();
    final entry = ReceivedFile(
      name: _lastSegment(r.path),
      path: r.path,
      extracted: r.extracted,
      size: r.info.size,
      fileCount: r.info.fileCount,
      at: DateTime.now().toUtc(),
    );
    final next = [
      entry,
      for (final item in value)
        if (item.path != entry.path) item,
    ].take(_maxEntries).toList();
    value = List.unmodifiable(next);
    await _persist(next);
  });

  Future<void> remove(ReceivedFile f) => _enqueueWrite(() async {
    await load();
    final next = [
      for (final item in value)
        if (item.path != f.path) item,
    ];
    if (next.length == value.length) return;
    value = List.unmodifiable(next);
    await _persist(next);
  });

  Future<void> clear() => _enqueueWrite(() async {
    await load();
    value = const [];
    await _persist(const []);
  });

  Future<void> _enqueueWrite(Future<void> Function() action) {
    final next = _writeChain.then((_) => action());
    _writeChain = next.catchError((_) {});
    return next;
  }

  Future<String?> _resolveBaseDir() async {
    final custom = _baseDir;
    if (custom != null) {
      try {
        return await custom();
      } on Object {
        return null;
      }
    }
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.iOS) return null;
    try {
      return (await getApplicationDocumentsDirectory()).path;
    } on Object {
      return null;
    }
  }

  Future<void> _read() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_storageKey);
      if (raw == null || raw.isEmpty) return;
      final Object? decoded = jsonDecode(raw);
      if (decoded is! List) return;
      final base = await _resolveBaseDir();
      final items = <ReceivedFile>[];
      for (final entry in decoded) {
        if (entry is! Map) continue;
        try {
          final parsed = ReceivedFile.fromJson(
            Map<String, dynamic>.from(entry),
          );
          final resolvedPath = _toAbsolute(parsed.path, base);
          items.add(
            resolvedPath == parsed.path
                ? parsed
                : parsed._withPath(resolvedPath),
          );
        } on Object {
          // Skip corrupted or incompatible entries.
        }
      }
      items.sort((a, b) => b.at.compareTo(a.at));
      value = List.unmodifiable(items.take(_maxEntries).toList());
    } on Object {
      value = const [];
    }
  }

  Future<void> _persist(List<ReceivedFile> items) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (items.isEmpty) {
        await prefs.remove(_storageKey);
        return;
      }
      final base = await _resolveBaseDir();
      final encoded = jsonEncode([
        for (final item in items)
          item._withPath(_toStored(item.path, base)).toJson(),
      ]);
      await prefs.setString(_storageKey, encoded);
    } on Object {
      // Never throw to callers when storage is unavailable.
    }
  }

  static String _toStored(String path, String? base) {
    if (base != null && base.isNotEmpty && p.isWithin(base, path)) {
      return p.relative(path, from: base);
    }
    return path;
  }

  static String _toAbsolute(String path, String? base) {
    if (base != null && base.isNotEmpty && p.isRelative(path)) {
      return p.join(base, path);
    }
    return path;
  }

  static String _lastSegment(String path) => path
      .split(RegExp(r'[/\\]'))
      .lastWhere((s) => s.isNotEmpty, orElse: () => path);
}
