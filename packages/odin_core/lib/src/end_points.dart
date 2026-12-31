/// Paths relative to `OdinClientConfig.baseUrl` (`<API_URL>api/v3/`).
abstract final class OdinEndPoint {
  static const String config = 'config';
  static const String reports = 'reports';
  static const String uploads = 'uploads';
  static const String singleUpload = 'uploads/single';
  static String part(String id, int n) => 'uploads/$id/parts/$n';
  static String complete(String id) => 'uploads/$id/complete';
  static String upload(String id) => 'uploads/$id';
  static String info(String id) => 'files/$id';
  static String payload(String id) => 'files/$id/payload';
  static String received(String id) => 'files/$id/received';

  // Odin v4 independent-part & cut-through endpoints (sibling of /api/v3/).
  static const String v4Shares = '../v4/shares';
  static String v4Share(String id) => '../v4/shares/$id';
  static String v4Part(String id, int partIndex) =>
      '../v4/shares/$id/parts/$partIndex';
  static String v4PartAck(String id, int partIndex) =>
      '../v4/shares/$id/parts/$partIndex/ack';
  static String v4Manifest(String id) => '../v4/shares/$id/manifest';
  static String v4Oprf(String id) => '../v4/shares/$id/oprf';
}
