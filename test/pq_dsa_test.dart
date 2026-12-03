// ML-DSA-87 against NIST's own ACVP vectors, and the request signature built on it.
// Pure Dart: runs on every platform. Check the web build too: flutter test --platform chrome test/pq_dsa_test.dart
import 'dart:convert';
import 'dart:typed_data';

import 'package:bip39/bip39.dart' as bip39;
import 'package:deltanium_app/services/pq_dsa.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pqcrypto/pqcrypto.dart' show MlDsa;

import 'data/mldsa_acvp.dart';

Uint8List _hex(String? h) =>
    h == null ? Uint8List(0) : Uint8List.fromList([for (var i = 0; i < h.length; i += 2) int.parse(h.substring(i, i + 2), radix: 16)]);
String _toHex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

void main() {
  // Source: usnistgov/ACVP-Server gen-val/json-files ML-DSA-{keyGen,sigGen,sigVer}-FIPS204 (internalProjection), ML-DSA-87.
  final acvp = jsonDecode(mldsaAcvpJson) as Map<String, dynamic>;
  List<Map<String, dynamic>> cases(String name) => (acvp[name] as List).cast<Map<String, dynamic>>();
  final p = PqDsa.params;

  group('ML-DSA-87 matches NIST ACVP', () {
    test('KeyGen(ξ) gives the expected pk and sk', () {
      for (final t in cases('keyGen')) {
        final (pk, sk) = PqDsa.keyPairFromSeed(_hex(t['seed']));
        expect(_toHex(pk), (t['pk'] as String).toLowerCase(), reason: 'tcId ${t['tcId']}');
        expect(_toHex(sk), (t['sk'] as String).toLowerCase(), reason: 'tcId ${t['tcId']}');
        expect(pk.length, PqDsa.publicKeyBytes);
      }
    });

    test('Sign gives the expected signature (deterministic and hedged, external and internal)', () {
      for (final t in cases('sigGen')) {
        final rnd = t['deterministic'] == true ? Uint8List(32) : _hex(t['rnd']);
        final m = _hex(t['message']);
        final sig = t['interface'] == 'external'
            ? MlDsa.sign(_hex(t['sk']), m, p, ctx: _hex(t['context']), rnd: rnd)
            : MlDsa.signInternal(_hex(t['sk']), m, p, rnd: rnd);
        expect(_toHex(sig), (t['signature'] as String).toLowerCase(), reason: 'tcId ${t['tcId']}');
        expect(sig.length, PqDsa.signatureBytes);
      }
    });

    test('Verify accepts and refuses what NIST does', () {
      for (final t in cases('sigVer')) {
        final ok = t['interface'] == 'external'
            ? MlDsa.verify(_hex(t['pk']), _hex(t['message']), _hex(t['signature']), p, ctx: _hex(t['context']))
            : MlDsa.verifyInternal(_hex(t['pk']), _hex(t['message']), _hex(t['signature']), p);
        expect(ok, t['testPassed'], reason: 'tcId ${t['tcId']}: ${t['reason']}');
      }
    });
  });

  group('request signatures', () {
    final phrase = bip39.generateMnemonic();
    tearDownAll(PqDsa.clear);

    test('the key comes from the recovery phrase', () {
      final pk = PqDsa.keyPairFromMnemonic(phrase).$1;
      PqDsa.clear();
      expect(_toHex(PqDsa.keyPairFromMnemonic(phrase).$1), _toHex(pk));
      expect(base64Decode(PqDsa.publicKeyBase64(phrase)).length, PqDsa.publicKeyBytes);
      expect(_toHex(PqDsa.keyPairFromMnemonic(bip39.generateMnemonic()).$1), isNot(_toHex(pk)));
    });

    test('a signature binds the message, the key and the context', () {
      final pk = PqDsa.keyPairFromMnemonic(phrase).$1;
      const msg = 'deltanium-test\nPOST/api/wallet/transfer1764750000abc';
      final sig = PqDsa.sign(msg, phrase);
      expect(base64Decode(sig).length, PqDsa.signatureBytes);
      expect(PqDsa.verify(pk, msg, sig), isTrue);
      expect(PqDsa.verify(pk, '${msg}x', sig), isFalse);
      expect(MlDsa.verify(pk, Uint8List.fromList(utf8.encode(msg)), base64Decode(sig), PqDsa.params), isFalse,
          reason: 'empty context');
      final other = PqDsa.keyPairFromMnemonic(bip39.generateMnemonic()).$1;
      expect(PqDsa.verify(other, msg, sig), isFalse);
    });
  });
}
