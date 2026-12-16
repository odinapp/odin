/// "2.0.1" or "2.0.1+9" to [2, 0, 1]; null when it is not a version.
List<int>? parseAppVersion(String? raw) {
  final m = RegExp(
    r'^(\d+)\.(\d+)\.(\d+)(?:\+\d+)?$',
  ).firstMatch((raw ?? '').trim());
  return m == null ? null : [for (var i = 1; i <= 3; i++) int.parse(m[i]!)];
}

/// True only when both parse and [version] is lower than [min]. The build
/// number is ignored. Unparseable input never counts as lower, so the app
/// never blocks on a bad value.
bool isVersionBelow(String? version, String? min) {
  final v = parseAppVersion(version);
  final lo = parseAppVersion(min);
  if (v == null || lo == null) return false;
  for (var i = 0; i < 3; i++) {
    if (v[i] != lo[i]) return v[i] < lo[i];
  }
  return false;
}
