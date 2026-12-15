import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:odin_core/odin_core.dart';
import 'package:path/path.dart' as p;

/// Adds a finished upload to the front of the pending list, drops expired
/// ones, and returns the live list.
Future<List<PendingUpload>> recordPendingUpload(
  OdinStorage storage,
  UploadResult upload,
  String? fileSummary,
) async {
  await storage.init();
  final now = DateTime.now();
  final list = [
    PendingUpload(
      id: upload.code.id,
      code: upload.code,
      ownerSecret: upload.ownerSecret,
      expiresAt: upload.expiresAt,
      createdAt: now,
      fileSummary: fileSummary,
    ),
    for (final u in await storage.loadPendingUploads())
      if (u.expiresAt.isAfter(now) && u.id != upload.code.id) u,
  ];
  await storage.savePendingUploads(list);
  return list;
}

/// JSON file under `~/.odin/pending_uploads.json` (or `%USERPROFILE%\.odin\` on Windows).
final class CliOdinStorage implements OdinStorage {
  CliOdinStorage({Directory? homeDir, Map<String, String>? environment})
    : _homeDir = homeDir,
      _environment = environment;

  final Directory? _homeDir;
  final Map<String, String>? _environment;
  File? _file;
  bool _inited = false;

  String? _resolveHome() {
    if (_homeDir != null) return _homeDir.path;
    final env = _environment ?? Platform.environment;
    final home = env['HOME']?.trim();
    if (home != null && home.isNotEmpty) return home;
    final profile = env['USERPROFILE']?.trim();
    if (profile != null && profile.isNotEmpty) return profile;
    return null;
  }

  void _chmod(String path, String mode) {
    if (Platform.isWindows) return;
    try {
      Process.runSync('chmod', <String>[mode, path]);
    } on ProcessException {
      // Best-effort on platforms where chmod is unavailable.
    }
  }

  File _pendingFile() {
    final home = _resolveHome();
    if (home == null) {
      throw const FileSystemException(
        'Cannot determine home directory for pending uploads',
      );
    }
    final dir = Directory(p.join(home, '.odin'));
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
    _chmod(dir.path, '700');
    return File(p.join(dir.path, 'pending_uploads.json'));
  }

  @override
  Future<void> init() async {
    if (_inited) return;
    _file = _pendingFile();
    _inited = true;
  }

  @override
  Future<List<PendingUpload>> loadPendingUploads() async {
    await init();
    final f = _file!;
    if (!f.existsSync()) return [];
    try {
      final raw = await f.readAsString();
      if (raw.trim().isEmpty) return [];
      final decoded = jsonDecode(raw);
      if (decoded is! List) return [];
      final items = <PendingUpload>[];
      for (final entry in decoded) {
        if (entry is! Map) continue;
        try {
          items.add(PendingUpload.fromJson(Map<String, dynamic>.from(entry)));
        } on Object {
          // Skip corrupted or legacy entries while preserving valid ones.
        }
      }
      return items;
    } on Object {
      return [];
    }
  }

  @override
  Future<void> savePendingUploads(List<PendingUpload> list) async {
    await init();
    final target = _file!;
    if (!target.parent.existsSync()) {
      target.parent.createSync(recursive: true);
      _chmod(target.parent.path, '700');
    }
    final rand = Random.secure().nextInt(1 << 32).toRadixString(16);
    final tmp = File('${target.path}.$pid.$rand.tmp');
    final payload = jsonEncode(list.map((e) => e.toJson()).toList());
    try {
      await tmp.create(exclusive: true);
      _chmod(tmp.path, '600');
      await tmp.writeAsString(payload, flush: true);
      await tmp.rename(target.path);
    } catch (_) {
      if (tmp.existsSync()) {
        try {
          await tmp.delete();
        } on FileSystemException {
          // Best-effort cleanup of temp file.
        }
      }
      rethrow;
    }
  }
}
