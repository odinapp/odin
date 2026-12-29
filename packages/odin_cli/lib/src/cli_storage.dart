import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';

import 'package:odin_core/odin_core.dart';
import 'package:path/path.dart' as p;

typedef _ChmodDarwinNative = Int32 Function(Pointer<Uint8> path, Uint16 mode);
typedef _ChmodLinuxNative = Int32 Function(Pointer<Uint8> path, Uint32 mode);
typedef _ChmodDart = int Function(Pointer<Uint8> path, int mode);
typedef _MallocNative = Pointer<Uint8> Function(Size size);
typedef _MallocDart = Pointer<Uint8> Function(int size);
typedef _FreeNative = Void Function(Pointer<Uint8> ptr);
typedef _FreeDart = void Function(Pointer<Uint8> ptr);

final _PosixChmod? _posixChmod = _PosixChmod.tryLoad();

final class _PosixChmod {
  _PosixChmod(this._chmod, this._malloc, this._free);

  final _ChmodDart _chmod;
  final _MallocDart _malloc;
  final _FreeDart _free;

  static _PosixChmod? tryLoad() {
    if (!Platform.isMacOS && !Platform.isLinux) return null;
    try {
      final libc = DynamicLibrary.process();
      final chmod = Platform.isMacOS
          ? libc.lookupFunction<_ChmodDarwinNative, _ChmodDart>('chmod')
          : libc.lookupFunction<_ChmodLinuxNative, _ChmodDart>('chmod');
      final malloc = libc.lookupFunction<_MallocNative, _MallocDart>('malloc');
      final free = libc.lookupFunction<_FreeNative, _FreeDart>('free');
      return _PosixChmod(chmod, malloc, free);
    } on Object {
      return null;
    }
  }

  bool call(String path, int mode) {
    final bytes = utf8.encode(path);
    final ptr = _malloc(bytes.length + 1);
    if (ptr == nullptr) return false;
    try {
      final buf = ptr.asTypedList(bytes.length + 1);
      buf.setAll(0, bytes);
      buf[bytes.length] = 0;
      return _chmod(ptr, mode) == 0;
    } finally {
      _free(ptr);
    }
  }
}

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
      once: upload.once,
    ),
    for (final u in await storage.loadPendingUploads())
      if (u.expiresAt.isAfter(now) && u.id != upload.code.id) u,
  ];
  await storage.savePendingUploads(list);
  return list;
}

/// The key behind this machine's one-download tokens, made on first use. Null
/// when it can't be saved: a restarted download then has to wait 2 minutes.
List<int>? loadDeviceKey() {
  try {
    return CliOdinStorage()._deviceKey();
  } on Object {
    return null;
  }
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

  void _chmod(String path, int mode) {
    if (Platform.isWindows) return;
    final ffi = _posixChmod;
    if (ffi != null) {
      ffi(path, mode);
      return;
    }
    try {
      Process.runSync('chmod', <String>[mode.toRadixString(8), path]);
    } on ProcessException {
      // Best-effort on platforms where chmod is unavailable.
    }
  }

  void _ensurePrivateDir(Directory dir) {
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
      _chmod(dir.path, 0x1c0);
      return;
    }
    if (!Platform.isWindows && (dir.statSync().mode & 0x1ff) != 0x1c0) {
      _chmod(dir.path, 0x1c0);
    }
  }

  List<int> _deviceKey() {
    final file = File(p.join(_pendingFile().parent.path, 'download_key'));
    if (file.existsSync()) {
      final saved = file.readAsBytesSync();
      if (saved.length == 32) return saved;
    }
    final random = Random.secure();
    final key = [for (var i = 0; i < 32; i++) random.nextInt(256)];
    file.writeAsBytesSync(key, flush: true);
    _chmod(file.path, 0x180);
    return key;
  }

  File _pendingFile() {
    final home = _resolveHome();
    if (home == null) {
      throw const FileSystemException(
        'Cannot determine home directory for pending uploads',
      );
    }
    final dir = Directory(p.join(home, '.odin'));
    _ensurePrivateDir(dir);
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
      _chmod(target.parent.path, 0x1c0);
    }
    final rand = Random.secure().nextInt(1 << 32).toRadixString(16);
    final tmp = File('${target.path}.$pid.$rand.tmp');
    final payload = jsonEncode(list.map((e) => e.toJson()).toList());
    try {
      await tmp.create(exclusive: true);
      _chmod(tmp.path, 0x180);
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
