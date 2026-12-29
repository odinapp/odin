import '../responses.dart';
import '../share_code.dart';
import 'upload_job.dart';

/// An upload this device started. A finished one has [code] and
/// [ownerSecret]; an unfinished one has [job] (and, after init, both of the
/// others too).
class PendingUpload {
  PendingUpload({
    required this.id,
    required this.expiresAt,
    required this.createdAt,
    this.code,
    this.ownerSecret,
    this.fileSummary,
    this.size,
    this.job,
    this.once = false,
    this.activity,
    this.sources,
  });

  final String id;
  final ShareCode? code;
  final String? ownerSecret;
  final DateTime expiresAt;
  final DateTime createdAt;
  final String? fileSummary;

  /// Bytes sent. Null for uploads finished before this field existed.
  final int? size;
  final UploadJob? job;

  /// The link closes after one download.
  final bool once;

  /// Null until the server has said.
  final LinkActivity? activity;

  PendingUpload withActivity(LinkActivity activity) => PendingUpload(
    id: id,
    code: code,
    ownerSecret: ownerSecret,
    expiresAt: expiresAt,
    createdAt: createdAt,
    fileSummary: fileSummary,
    size: size,
    job: job,
    once: once,
    activity: activity,
    sources: sources,
  );

  /// The sender's own files and folders, to send them again. Null when Odin
  /// only had copies of them (phones).
  final List<String>? sources;

  bool get isFinished => job == null;

  Map<String, dynamic> toJson() => {
    'id': id,
    'code': ?code?.typed,
    'ownerSecret': ?ownerSecret,
    'expiresAt': expiresAt.millisecondsSinceEpoch,
    'createdAt': createdAt.millisecondsSinceEpoch,
    'fileSummary': ?fileSummary,
    'size': ?size,
    'job': ?job?.toJson(),
    if (once) 'once': true,
    'activity': ?activity?.name,
    'sources': ?sources,
  };

  factory PendingUpload.fromJson(Map<String, dynamic> j) {
    final code = j['code'] as String?;
    final job = j['job'] as Map?;
    final rawSources = j['sources'];
    return PendingUpload(
      id: j['id'] as String,
      code: code == null ? null : ShareCode.restore(j['id'] as String, code),
      ownerSecret: j['ownerSecret'] as String?,
      expiresAt: DateTime.fromMillisecondsSinceEpoch(j['expiresAt'] as int),
      createdAt: DateTime.fromMillisecondsSinceEpoch(j['createdAt'] as int),
      fileSummary: j['fileSummary'] as String?,
      size: j['size'] as int?,
      job: job == null ? null : UploadJob.fromJson(job.cast<String, dynamic>()),
      once: j['once'] == true,
      activity: LinkActivity.values.asNameMap()[j['activity']],
      sources: rawSources is List
          ? rawSources.whereType<String>().toList()
          : null,
    );
  }

  @override
  String toString() => 'PendingUpload($id)';
}
