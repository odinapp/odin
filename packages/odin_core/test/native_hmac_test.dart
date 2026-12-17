import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';
import 'package:odin_core/odin_core.dart';
import 'package:test/test.dart';

/// Android's native HMAC (cryptography_flutter -> javax SecretKeySpec) throws
/// on an empty key. The app enables it, so derivations must never use one.
class _NoEmptyKeyHmac extends DartHmac {
  _NoEmptyKeyHmac(super.hashAlgorithm);

  @override
  Future<Mac> calculateMac(
    List<int> bytes, {
    required SecretKey secretKey,
    List<int> nonce = const <int>[],
    List<int> aad = const <int>[],
  }) async {
    if ((await secretKey.extractBytes()).isEmpty) {
      throw ArgumentError('Empty key');
    }
    return super.calculateMac(
      bytes,
      secretKey: secretKey,
      nonce: nonce,
      aad: aad,
    );
  }
}

class _AndroidLikeCryptography extends DartCryptography {
  @override
  Hmac hmac(HashAlgorithm hashAlgorithm) => _NoEmptyKeyHmac(hashAlgorithm);
}

void main() {
  test('words id and keys derive without an empty HMAC key', () async {
    const words = 'acid-acorn-acre-acts-afar';
    final expected = await ShareCode.wordsIdFor(words);
    Cryptography.instance = _AndroidLikeCryptography();
    addTearDown(() => Cryptography.instance = DartCryptography.defaultInstance);
    expect(await ShareCode.wordsIdFor(words), expected);
    await V3Keys.derive(words, List<int>.filled(16, 7));
  });
}
