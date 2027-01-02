import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';

import 'native_crypto.dart';
import 'words.dart';

const _alphabet = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';
final _id = RegExp('^[$_alphabet]{8}\$');
final _wordsId = RegExp('^[$_alphabet]{16}\$');
final _secret = RegExp('^[$_alphabet]{20}\$');
final _splitLinkSecret = RegExp(r'^[A-Za-z0-9_-]{21}[AQgw]$');
final _lowerAlpha = RegExp(r'^[a-z]+$');

/// Words in a share code: 5 from 1296 is 51.7 bits, stretched by Argon2id.
const shareWordCount = 5;
final _wordIndex = {for (final w in shareWords) w: true};

/// A share: the server id plus the secret the server never sees.
///
/// Two shapes. Words codes (current): [secret] is 5 words joined by `-`, and
/// [id] (16 symbols) is derived from them, so the words alone find the file.
/// v3 codes (older apps, still readable): an 8-symbol server id and a
/// 20-symbol random secret.
final class ShareCode {
  ShareCode(this.id, this.secret) {
    final ok = isWordsSecret(secret)
        ? _wordsId.hasMatch(id) && _isCanonicalWords(secret)
        : isSplitLinkSecret(secret)
        ? _id.hasMatch(id)
        : _id.hasMatch(id) && _secret.hasMatch(secret);
    if (!ok) throw const FormatException('That code is not valid.');
  }

  final String id;
  final String secret;

  bool get isWords => isWordsSecret(secret);
  bool get isSplitLink => isSplitLinkSecret(secret);

  static bool isWordsSecret(String secret) {
    final parts = secret.split('-');
    return parts.length == shareWordCount &&
        parts.every((w) => _lowerAlpha.hasMatch(w));
  }

  static bool isSplitLinkSecret(String secret) =>
      _splitLinkSecret.hasMatch(secret) && !isWordsSecret(secret);

  static String newWords() {
    final random = Random.secure();
    return List.generate(
      shareWordCount,
      (_) => shareWords[random.nextInt(shareWords.length)],
    ).join('-');
  }

  /// A v4 split-key link: 8-symbol server id + 128-bit random `#fragment` key
  /// (22 base64url chars). Zero KDF latency and zero Argon2id RAM.
  factory ShareCode.randomV4Link() {
    final random = Random.secure();
    final id = List.generate(8, (_) => _alphabet[random.nextInt(32)]).join();
    while (true) {
      final raw = Uint8List.fromList(
        List.generate(16, (_) => random.nextInt(256)),
      );
      final secret = base64Url.encode(raw).replaceAll('=', '');
      if (isSplitLinkSecret(secret)) return ShareCode(id, secret);
    }
  }

  /// A v3 code nobody has to type: 100 random bits, no slow key step.
  factory ShareCode.random() {
    final random = Random.secure();
    String symbols(int n) =>
        List.generate(n, (_) => _alphabet[random.nextInt(32)]).join();
    return ShareCode(symbols(8), symbols(20));
  }

  /// Reads a link or typed code without the slow key step, so it can run on
  /// every keystroke. Throws [FormatException] with text to show the user.
  /// A words code has no [id] yet: [parse] derives it.
  static ({String? id, String secret}) check(String input) {
    final marker = RegExp('/d/', caseSensitive: false).firstMatch(input);
    if (marker != null) {
      final rest = input.substring(marker.end).trim();
      final hash = rest.indexOf('#');
      if (hash < 0) {
        throw const FormatException('That link is missing its secret.');
      }
      final id = rest.substring(0, hash).split(RegExp('[/?]')).first;
      // A link pasted from a chat often has more text after it.
      final word = rest.substring(hash + 1).split(RegExp(r'\s')).first;
      if (id.isEmpty) return (id: null, secret: _words(word));
      // ...and often ends a sentence: "…#7XK2QF9MPR4TW8ZDH3NV." No secret
      // ends in one of these.
      final fragment = word.replaceFirst(RegExp(r'''[.,;:!?)\]}>'"]+$'''), '');
      final normId = _normalize(id);
      if (normId.length == 8 && isSplitLinkSecret(fragment)) {
        return (id: normId, secret: fragment);
      }
      // Reject malformed base64url split fragments (e.g. bad trailing bits, `=`, `_`,
      // or hyphen-bearing 22-char strings) instead of normalizing them into a v3 secret.
      if (!RegExp(
        r'^(?:[0-9A-Za-z]{20}|[0-9A-Za-z]{4}(?:-[0-9A-Za-z]{4}){4})$',
      ).hasMatch(fragment)) {
        throw const FormatException('That link is not valid.');
      }
      final v3 = _fromSymbols(normId, _normalize(fragment));
      return (id: v3.id, secret: v3.secret);
    }
    // v3 codes almost always have a digit (all-letter odds: 1 in 35,000);
    // words only have the numbers of a list ("1 tiger 2 taco").
    if (_codeWordsIn(input) != null || !_hasCodeDigits(input)) {
      try {
        return (id: null, secret: _words(input));
      } on FormatException {
        // The rare all-letter v3 code: 28 symbols and no U. Five words with
        // a slip each can also be 28 letters, so words get the first try.
        final symbols = input.replaceAll(RegExp('[^0-9A-Za-z]'), '');
        if (symbols.length != 28 || symbols.contains(RegExp('[Uu]'))) rethrow;
      }
    }
    final symbols = _normalize(input);
    if (symbols.length != 28) {
      throw const FormatException('That code is not complete.');
    }
    final v3 = _fromSymbols(symbols.substring(0, 8), symbols.substring(8));
    return (id: v3.id, secret: v3.secret);
  }

  /// The words in [input] so far, lowercase: the five code words when a longer
  /// text holds them. Null when it reads as a link or a v3 code instead.
  static List<String>? typedWords(String input) {
    if (input.contains(RegExp('/d/', caseSensitive: false))) return null;
    if (_codeWordsIn(input) case final five?) return five;
    return input.contains(RegExp('[/#]')) || _hasCodeDigits(input)
        ? null
        : _tokens(input);
  }

  /// [check], then the slow key step for a words code (about a second on a
  /// phone, run off the calling isolate).
  static Future<ShareCode> parse(String input) async {
    final c = check(input);
    return ShareCode(c.id ?? await wordsIdFor(c.secret), c.secret);
  }

  /// A saved code whose id is already known (no slow step).
  static ShareCode restore(String id, String typed) {
    final c = check(typed);
    return ShareCode(c.id ?? id, c.secret);
  }

  /// The server id for a words code: 80 bits of HKDF(root), 16 symbols.
  static Future<String> wordsIdFor(String words) async {
    final out = await Hkdf(hmac: Hmac.sha256(), outputLength: 10).deriveKey(
      secretKey: SecretKey(await wordsRoot(words)),
      // RFC 5869: no salt means HashLen zero bytes. Spelled out, because
      // Android's native HMAC (cryptography_flutter) rejects an empty key.
      nonce: List<int>.filled(32, 0),
      info: utf8.encode('odin/words/id'),
    );
    return _base32(await out.extractBytes());
  }

  /// Starts Argon2id derivation for [words] in the background and caches the
  /// result so subsequent [parse], [wordsIdFor], or [V3Keys.derive] calls hit
  /// the memoized root immediately.
  static void prewarmWords(String words) {
    unawaited(wordsRoot(words).catchError((_) => const <int>[]));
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

  /// Text to read out or type: words with spaces, split-key link path, or v3 groups.
  String get typed {
    if (isWords) return secret.replaceAll('-', ' ');
    if (isSplitLink) return '/d/$id#$secret';
    final groups = [for (var i = 0; i < 20; i += 4) secret.substring(i, i + 4)];
    return '$id-${groups.join('-')}';
  }

  Uri link(Uri base) => isWords
      ? base.replace(path: '/d/', fragment: secret)
      : base.replace(path: '/d/$id', fragment: secret);

  @override
  bool operator ==(Object other) =>
      other is ShareCode && other.id == id && other.secret == secret;

  @override
  int get hashCode => Object.hash(id, secret);

  @override
  String toString() => 'ShareCode($id)';
}

bool _isCanonicalWords(String s) {
  final words = s.split('-');
  return words.length == shareWordCount && words.every(_wordIndex.containsKey);
}

/// Split before lowercasing: 'İ' lowercases to a plain 'i' in Dart but not in
/// JavaScript, so only ASCII letters may count.
List<String> _tokens(String input) => input
    .split(RegExp('[^A-Za-z]+'))
    .where((t) => t.isNotEmpty)
    .map((t) => t.toLowerCase())
    .toList();

/// True when [input] has digits other than the numbers of a list.
bool _hasCodeDigits(String input) =>
    input.replaceAll(RegExp(r'\b[0-9]{1,2}\b'), '').contains(RegExp('[0-9]'));

/// The five code words in a row inside [input]. Null when there are none, or
/// when more than one five fits: some code words ("send", "open") are also
/// everyday words, and a wrong guess would look like an ended link.
List<String>? _codeWordsIn(String input) {
  final tokens = _tokens(input);
  final found = <String>{
    for (var i = 0; i + shareWordCount <= tokens.length; i++)
      if (tokens.skip(i).take(shareWordCount).every(_wordIndex.containsKey))
        tokens.skip(i).take(shareWordCount).join('-'),
  };
  return found.length == 1 ? found.single.split('-') : null;
}

/// Typed or pasted words to the canonical `a-b-c-d-e`. Case, punctuation and
/// one wrong, missing or extra letter per word are forgiven when only one
/// word fits.
String _words(String input) {
  if (_codeWordsIn(input) case final five?) return five.join('-');
  final tokens = _tokens(input);
  if (tokens.isEmpty) {
    throw const FormatException('Type the 5 words, or paste the link.');
  }
  if (tokens.length != shareWordCount) {
    throw FormatException(
      'A code is $shareWordCount words. This has ${tokens.length}.',
    );
  }
  return tokens.map(_word).join('-');
}

String _word(String token) {
  if (_wordIndex.containsKey(token)) return token;
  final near = shareWords.where((w) => _oneEditApart(w, token)).toList();
  if (near.length == 1) return near.single;
  if (near.isEmpty) {
    throw FormatException('"$token" is not one of the code words.');
  }
  throw FormatException('"$token": did you mean ${near.take(3).join(' or ')}?');
}

bool _oneEditApart(String a, String b) {
  if ((a.length - b.length).abs() > 1) return false;
  var i = 0;
  while (i < a.length && i < b.length && a[i] == b[i]) {
    i++;
  }
  if (a.length == b.length) {
    // One substitution, or two neighbours swapped.
    return a.substring(i + 1) == b.substring(i + 1) ||
        (i + 1 < a.length &&
            a[i] == b[i + 1] &&
            a[i + 1] == b[i] &&
            a.substring(i + 2) == b.substring(i + 2));
  }
  return a.length > b.length
      ? a.substring(i + 1) == b.substring(i)
      : a.substring(i) == b.substring(i + 1);
}

// ---- Words -> keys -------------------------------------------------------

/// Argon2id cost. Changing any of these changes every words code's id and keys.
const _argonMemoryKiB = 64 * 1024;
const _argonIterations = 3;
final _argonSalt = utf8.encode('odin-share-words');

final _roots = <String, Future<List<int>>>{};

/// The 32-byte root every words code's id and file keys come from. Memoized:
/// the uploader and a resumed download need it more than once.
Future<List<int>> wordsRoot(String words) {
  final cached = _roots.remove(words);
  final root =
      cached ??
      Isolate.run(() => _argon2(words)).catchError((Object e) {
        _roots.remove(words);
        throw e;
      });
  _roots[words] = root;
  if (_roots.length > 16) _roots.remove(_roots.keys.first);
  return root;
}

Future<List<int>> _argon2(String words) async {
  if (isNativeCryptoAvailable) {
    return nativeArgon2id(
      Uint8List.fromList(utf8.encode(words)),
      Uint8List.fromList(_argonSalt),
      memoryKiB: _argonMemoryKiB,
      iterations: _argonIterations,
      parallelism: 1,
      hashLength: 32,
    );
  }
  final key = await DartArgon2id(
    memory: _argonMemoryKiB,
    iterations: _argonIterations,
    parallelism: 1,
    hashLength: 32,
  ).deriveKey(secretKey: SecretKey(utf8.encode(words)), nonce: _argonSalt);
  return key.extractBytes();
}

String _base32(List<int> bytes) {
  final out = StringBuffer();
  var acc = 0, bits = 0;
  for (final b in bytes) {
    acc = (acc << 8) | b;
    bits += 8;
    while (bits >= 5) {
      bits -= 5;
      out.write(_alphabet[(acc >> bits) & 31]);
    }
    acc &= (1 << bits) - 1;
  }
  return out.toString();
}
