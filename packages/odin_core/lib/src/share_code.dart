import 'dart:math';

const _alphabet = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';
final _id = RegExp('^[$_alphabet]{8}\$');
final _secret = RegExp('^[$_alphabet]{20}\$');

final class ShareCode {
  ShareCode(this.id, this.secret) {
    if (!_id.hasMatch(id)) {
      throw const FormatException('That code is not valid.');
    }
    if (!_secret.hasMatch(secret)) {
      throw const FormatException('That code is not valid.');
    }
  }

  final String id;
  final String secret;

  static String newSecret() {
    final random = Random.secure();
    return String.fromCharCodes(
      List.generate(20, (_) => _alphabet.codeUnitAt(random.nextInt(256) & 31)),
    );
  }

  static ShareCode parse(String input) {
    final marker = RegExp('/d/', caseSensitive: false).firstMatch(input);
    if (marker != null) {
      final rest = input.substring(marker.end).trim();
      final hash = rest.indexOf('#');
      if (hash < 0) {
        throw const FormatException('That link is missing its secret.');
      }
      final id = rest.substring(0, hash).split(RegExp('[/?]')).first;
      return _fromSymbols(_normalize(id), _normalize(rest.substring(hash + 1)));
    }
    final symbols = _normalize(input);
    if (symbols.length != 28) {
      throw const FormatException('A code has 28 letters and numbers.');
    }
    return _fromSymbols(symbols.substring(0, 8), symbols.substring(8));
  }

  static ShareCode _fromSymbols(String id, String secret) {
    if (id.length != 8 || secret.length != 20) {
      throw const FormatException('That link is not valid.');
    }
    return ShareCode(id, secret);
  }

  static String _normalize(String s) {
    // Strip before uppercasing: 'ß' and 'ı' uppercase into ASCII letters, and
    // Dart and JavaScript disagree on which ones do.
    final out = s
        .replaceAll(RegExp('[^0-9A-Za-z]'), '')
        .toUpperCase()
        .replaceAll('O', '0')
        .replaceAll(RegExp('[IL]'), '1');
    if (out.contains('U')) {
      throw const FormatException('Codes never contain the letter U.');
    }
    return out;
  }

  String get typed {
    final groups = [for (var i = 0; i < 20; i += 4) secret.substring(i, i + 4)];
    return '$id-${groups.join('-')}';
  }

  Uri link(Uri base) => base.replace(path: '/d/$id', fragment: secret);

  @override
  bool operator ==(Object other) =>
      other is ShareCode && other.id == id && other.secret == secret;

  @override
  int get hashCode => Object.hash(id, secret);

  @override
  String toString() => 'ShareCode($id)';
}
