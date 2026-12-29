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
}
