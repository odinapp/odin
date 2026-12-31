import 'share_code.dart';

enum OdinFailureReason {
  unknown,

  /// Bad input: no files, an unreadable path, or a malformed code.
  invalidRequest,

  /// The id exists but the secret does not open its manifest.
  wrongCode,

  /// 404: the id is unknown, still uploading, expired, or deleted.
  notFound,

  /// 413: the upload is over the tier's size limit.
  tooLarge,

  /// 426: this app version is below the server's minimum. The user must update.
  updateRequired,

  /// 429: too many requests from this address.
  rateLimited,

  /// 429 `daily_limit`: this network used up today's free allowance. It starts
  /// again after [OdinFailure.retryAfter] (midnight UTC); paid uploads go on.
  dailyLimit,

  /// 503 `billing_unavailable`: the server could not check the subscription
  /// and the upload needs a paid tier. Nothing was created; retry the same job
  /// after [OdinFailure.retryAfter].
  billingUnavailable,

  /// The source file changed since the upload started; it was aborted.
  sourceChanged,

  /// The picked file (or the temp zip made from it) is no longer on this
  /// device, for example after the app cache was cleared. The upload was
  /// aborted; the user has to pick the files again.
  sourceMissing,

  /// This device ran out of storage (ENOSPC) while writing: zipping a
  /// selection, or saving a download. A download keeps its `.odin-part` and
  /// resumes once space is freed.
  diskFull,

  cancelled,

  /// The selection holds more files than one share may (`maxShareEntries`).
  tooManyFiles,

  /// The payload or archive failed authentication or is unsafe to extract.
  corrupted,

  /// 404 `used`: the link was for one download, and someone has it.
  linkUsed,

  /// 429 `in_use`: the link is for one download, and someone else is
  /// downloading. It is free again if they stop for a while.
  linkInUse,

  /// This server can't make a one-download link. Nothing was sent.
  oneDownloadUnavailable,
}

/// What the server tells the sender about a link: yes or no, never who, when
/// or how often.
enum LinkActivity { notOpened, opened, downloaded }

final class OdinFailure {
  const OdinFailure(
    this.reason, {
    this.message,
    this.statusCode,
    this.retryAfter,
  });

  final OdinFailureReason reason;
  final String? message;
  final int? statusCode;
  final Duration? retryAfter;

  @override
  String toString() => message ?? reason.name;
}

final class UploadResult {
  const UploadResult({
    required this.code,
    required this.ownerSecret,
    required this.expiresAt,
    this.once = false,
  });

  final ShareCode code;

  /// Deletes the file before it expires. Never leaves this device.
  final String ownerSecret;
  final DateTime expiresAt;

  /// The link closes after one download.
  final bool once;

  @override
  String toString() => 'UploadResult(${code.id})';
}

/// What `GET /api/v3/config` says that the app acts on.
final class RemoteConfig {
  const RemoteConfig({
    this.minAppVersion,
    this.freeMaxBytes,
    this.oneDownload = false,
    this.v4 = false,
    this.v4PartSize,
    this.cutThrough = false,
    this.splitKey = false,
    this.oprf = false,
  });

  /// Semver like `2.0.1`. Null: no minimum.
  final String? minAppVersion;

  /// The largest free share right now, in bytes. Null: the server didn't say.
  final int? freeMaxBytes;

  /// The server can make links that close after one download.
  final bool oneDownload;

  /// The server supports v4 independent 32 MiB parts and raw-extent shares.
  final bool v4;

  /// Per-part ciphertext size in bytes for v4 shares (default 32 MiB).
  final int? v4PartSize;

  /// The server supports live cut-through opening/downloading while uploading.
  final bool cutThrough;

  /// The server supports 128-bit `#fragment` split-key links (0 ms KDF).
  final bool splitKey;

  /// The server supports per-share rate-limited P-256 OPRF for spoken codes.
  final bool oprf;
}

enum ReportReason { illegal, csam, malware, copyright, harassment, other }
