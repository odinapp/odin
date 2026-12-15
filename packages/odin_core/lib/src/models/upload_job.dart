import 'dart:convert';

/// Everything needed to start or resume one upload. The caller persists
/// [toJson] after every `onJobUpdate`, so a killed app can resume it.
///
/// Holds the share secret and owner secret: keep it in private app storage.
final class UploadJob {
  UploadJob({
    required this.sourcePath,
    required this.isTempZip,
    required this.sourceSize,
    required this.sourceMtimeMs,
    required this.secret,
    required this.salt,
    required this.expiryDays,
    required this.ctSize,
    required this.partCount,
    required this.manifest,
    this.fileSummary,
    this.createdAt,
    this.id,
    this.ownerSecret,
    this.uploadToken,
    Map<int, String>? etags,
  }) : etags = etags ?? <int, String>{};

  // Source.
  final String sourcePath;
  final bool isTempZip;
  final int sourceSize;
  final int sourceMtimeMs;

  // Crypto.
  final String secret;
  final List<int> salt;
  final int expiryDays;
  final int ctSize;
  final int partCount;

  /// The plaintext manifest, sealed at init. Kept so init can run on resume.
  final Map<String, Object?> manifest;
  final String? fileSummary;

  /// When the job was prepared or initialized on the server. Null on jobs
  /// saved before this field existed.
  DateTime? createdAt;

  // Set after init.
  String? id;
  String? ownerSecret;
  String? uploadToken;

  bool abortedOnServer = false;
  bool skipNotFoundRetry = false;

  /// Part number (1-based) to the etag the worker returned for it.
  final Map<int, String> etags;

  Map<String, Object?> toJson() => {
    'sourcePath': sourcePath,
    'isTempZip': isTempZip,
    'sourceSize': sourceSize,
    'sourceMtimeMs': sourceMtimeMs,
    'secret': secret,
    'salt': base64Url.encode(salt),
    'expiryDays': expiryDays,
    'ctSize': ctSize,
    'partCount': partCount,
    'manifest': manifest,
    'fileSummary': ?fileSummary,
    'createdAt': ?createdAt?.millisecondsSinceEpoch,
    'id': ?id,
    'ownerSecret': ?ownerSecret,
    'uploadToken': ?uploadToken,
    'etags': {for (final e in etags.entries) '${e.key}': e.value},
  };

  factory UploadJob.fromJson(Map<String, dynamic> j) => UploadJob(
    sourcePath: j['sourcePath'] as String,
    isTempZip: j['isTempZip'] as bool,
    sourceSize: j['sourceSize'] as int,
    sourceMtimeMs: j['sourceMtimeMs'] as int,
    secret: j['secret'] as String,
    salt: base64Url.decode(base64Url.normalize(j['salt'] as String)),
    expiryDays: j['expiryDays'] as int,
    ctSize: j['ctSize'] as int,
    partCount: j['partCount'] as int,
    manifest: (j['manifest'] as Map).cast<String, Object?>(),
    fileSummary: j['fileSummary'] as String?,
    createdAt: switch (j['createdAt']) {
      final int ms => DateTime.fromMillisecondsSinceEpoch(ms),
      _ => null,
    },
    id: j['id'] as String?,
    ownerSecret: j['ownerSecret'] as String?,
    uploadToken: j['uploadToken'] as String?,
    etags: {
      for (final e in (j['etags'] as Map? ?? const {}).entries)
        int.parse(e.key as String): e.value as String,
    },
  );

  @override
  String toString() => 'UploadJob($id)';
}
