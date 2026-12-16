final _versionPattern = RegExp(
  r'^(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$',
);
final _digitsOnly = RegExp(r'^\d+$');
final _leadingZeros = RegExp(r'^0+');

(List<int>, List<String>)? _parse(String? raw) {
  final m = _versionPattern.firstMatch((raw ?? '').trim());
  if (m == null) return null;
  final major = int.tryParse(m[1]!);
  final minor = int.tryParse(m[2]!);
  final patch = int.tryParse(m[3]!);
  if (major == null || minor == null || patch == null) return null;
  if (major == 0 && minor == 0 && patch == 0) return null;
  final pre = m[4];
  return ([major, minor, patch], pre == null ? const [] : pre.split('.'));
}

String _stripLeadingZeros(String s) {
  final stripped = s.replaceFirst(_leadingZeros, '');
  return stripped.isEmpty ? '0' : stripped;
}

/// "2.0.1", "2.0.1-rc.1", or "2.0.1+9" to [2, 0, 1]; null when it is not a
/// version or is the uninitialized 0.0.0 placeholder.
List<int>? parseAppVersion(String? raw) => _parse(raw)?.$1;

/// True only when both parse and [version] is lower than [min] by SemVer 2.0.0
/// precedence. Build metadata is ignored; unparseable input never counts as
/// lower, so the app never blocks on a bad value.
bool isVersionBelow(String? version, String? min) {
  final v = _parse(version);
  final lo = _parse(min);
  if (v == null || lo == null) return false;
  final (vCore, vPre) = v;
  final (loCore, loPre) = lo;
  for (var i = 0; i < 3; i++) {
    if (vCore[i] != loCore[i]) return vCore[i] < loCore[i];
  }
  if (vPre.isEmpty) return false;
  if (loPre.isEmpty) return true;
  final len = vPre.length < loPre.length ? vPre.length : loPre.length;
  for (var i = 0; i < len; i++) {
    final a = vPre[i];
    final b = loPre[i];
    final aNum = _digitsOnly.hasMatch(a);
    final bNum = _digitsOnly.hasMatch(b);
    if (aNum && bNum) {
      final na = _stripLeadingZeros(a);
      final nb = _stripLeadingZeros(b);
      if (na.length != nb.length) return na.length < nb.length;
      final cmp = na.compareTo(nb);
      if (cmp != 0) return cmp < 0;
    } else if (aNum != bNum) {
      return aNum;
    } else {
      final cmp = a.compareTo(b);
      if (cmp != 0) return cmp < 0;
    }
  }
  return vPre.length < loPre.length;
}
