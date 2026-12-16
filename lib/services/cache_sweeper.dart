import 'dart:io';

import 'package:path/path.dart' as p;

/// How long cached copies live. Unfinished uploads expire on the server after
/// 24 hours, so nothing older can still be resumed.
const cacheMaxAge = Duration(days: 2);

/// Deletes files under [dir] last modified more than [maxAge] before [now].
/// Only files that pass [where] go. A recursive sweep also removes empty
/// subfolders that are older than [maxAge]; [dir] itself stays. Set
/// [recursive] to false for big shared folders (the user's Downloads, the
/// system temp folder). Errors are swallowed: a cache sweep must never break
/// boot. Returns how many files were deleted.
Future<int> sweepOldFiles(
  Directory dir, {
  Duration maxAge = cacheMaxAge,
  bool Function(File file)? where,
  bool recursive = true,
  DateTime? now,
}) async {
  final cutoff = (now ?? DateTime.now()).subtract(maxAge);
  var deleted = 0;
  final oldSubdirs = <Directory>[];
  final touchedParents = <String>{};
  try {
    if (!await dir.exists()) return 0;
    await for (final entity in dir.list(
      recursive: recursive,
      followLinks: false,
    )) {
      // Only recursive sweeps own their subfolders; the shared folders swept
      // flat (Downloads, temp) hold the user's and the system's own folders.
      if (recursive && entity is Directory) {
        final stat = await entity.stat();
        if (stat.type == FileSystemEntityType.directory &&
            stat.modified.isBefore(cutoff)) {
          oldSubdirs.add(entity);
        }
      }
      if (entity is! File || (where != null && !where(entity))) continue;
      try {
        if ((await entity.lastModified()).isBefore(cutoff)) {
          await entity.delete();
          deleted++;
          if (recursive) touchedParents.add(p.normalize(entity.parent.path));
        }
      } on FileSystemException {
        // Gone or locked; the next sweep tries again.
      }
    }
    // Deepest first, so a parent is empty once its children are gone.
    // Deleting a child updates its parent's mtime, so only untouched folders
    // are re-checked for age before deleting.
    oldSubdirs.sort((a, b) => b.path.length.compareTo(a.path.length));
    for (final sub in oldSubdirs) {
      try {
        if (await FileSystemEntity.type(sub.path, followLinks: false) !=
            FileSystemEntityType.directory) {
          continue;
        }
        if (!touchedParents.contains(p.normalize(sub.path))) {
          final stat = await sub.stat();
          if (stat.type != FileSystemEntityType.directory ||
              !stat.modified.isBefore(cutoff)) {
            continue;
          }
        }
        if (await sub.list(followLinks: false).isEmpty) {
          await sub.delete();
          touchedParents.add(p.normalize(sub.parent.path));
        }
      } on FileSystemException {
        // Not empty yet or locked; the next sweep tries again.
      }
    }
  } on FileSystemException {
    // Unreadable folder.
  }
  return deleted;
}

/// True when [path] is a copy the app made of a picked or shared file (so it
/// may be deleted), never a user's own file.
///
/// Files anywhere under [copyRoots] match (e.g. Android's `file_picker/` and
/// `shared/`). Only direct children of [directRoots] match (e.g. iOS `tmp/`,
/// where `file_picker` writes top-level files alongside OS subdirectories).
bool isCachedCopy(
  String path,
  List<String> copyRoots, {
  List<String> directRoots = const [],
}) {
  final normalized = p.normalize(path);
  if (copyRoots.any((root) => p.isWithin(p.normalize(root), normalized))) {
    return true;
  }
  final parent = p.dirname(normalized);
  return directRoots.any((root) {
    final normRoot = p.normalize(root);
    return p.isWithin(normRoot, normalized) && p.equals(parent, normRoot);
  });
}
