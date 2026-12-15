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

  /// 429: too many requests from this address.
  rateLimited,

  /// The source file changed since the upload started; it was aborted.
  sourceChanged,

  cancelled,

  /// The payload or archive failed authentication or is unsafe to extract.
  corrupted,
}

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
  });

  final ShareCode code;

  /// Deletes the file before it expires. Never leaves this device.
  final String ownerSecret;
  final DateTime expiresAt;

  @override
  String toString() => 'UploadResult(${code.id})';
}
