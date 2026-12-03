// ML-KEM-1024 and ML-KEM-768 against NIST's own ACVP vectors, and the DQH2 / DQH1 hybrid key wraps (secp256k1 + ML-KEM).
// Pure Dart: runs on every platform. Check the web build too: flutter test --platform chrome test/pq_kem_test.dart
import 'dart:convert';
import 'dart:typed_data';

import 'package:bip39/bip39.dart' as bip39;
import 'package:deltanium_app/services/crypto_service.dart';
import 'package:deltanium_app/services/ecies_service.dart';
import 'package:deltanium_app/services/pq_kem.dart';
import 'package:flutter_test/flutter_test.dart';

import 'data/mlkem_acvp.dart';

Uint8List _hex(String h) => Uint8List.fromList([for (var i = 0; i < h.length; i += 2) int.parse(h.substring(i, i + 2), radix: 16)]);
String _toHex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

class _Who {
  final String mnemonic;
  final String publicKey;
  _Who(this.mnemonic) : publicKey = CryptoService.getPublicKeyHex(CryptoService.generateKeyPairFromMnemonic(mnemonic));
  Uint8List get kem => PqKem.current.keyPairFromMnemonic(mnemonic).$1;
  Uint8List get kem768 => PqKem.mlKem768.keyPairFromMnemonic(mnemonic).$1;
}

void main() {
  // Source: usnistgov/ACVP-Server gen-val/json-files (ML-KEM-keyGen-FIPS203, ML-KEM-encapDecap-FIPS203).
  final acvp = jsonDecode(mlkemAcvpJson) as Map<String, dynamic>;

  for (final lv in [PqKem.mlKem1024, PqKem.mlKem768]) {
    List<Map<String, dynamic>> cases(String name) => ((acvp[lv.name] as Map)[name] as List).cast<Map<String, dynamic>>();

    group('${lv.name} matches NIST ACVP', () {
      test('KeyGen(d, z) gives the expected ek and dk', () {
        for (final t in cases('keyGen')) {
          final (ek, dk) = lv.keyPairFromSeed(Uint8List.fromList([..._hex(t['d']), ..._hex(t['z'])]));
          expect(_toHex(ek), (t['ek'] as String).toLowerCase(), reason: 'tcId ${t['tcId']}');
          expect(_toHex(dk), (t['dk'] as String).toLowerCase(), reason: 'tcId ${t['tcId']}');
          expect(ek.length, lv.publicKeyBytes);
          expect(dk.length, lv.secretKeyBytes);
        }
      });

      test('Encaps(ek, m) gives the expected ciphertext and secret', () {
        for (final t in cases('encapsulation')) {
          final (c, k) = lv.encapsulate(_hex(t['ek']), _hex(t['m']));
          expect(_toHex(c), (t['c'] as String).toLowerCase(), reason: 'tcId ${t['tcId']}');
          expect(_toHex(k), (t['k'] as String).toLowerCase(), reason: 'tcId ${t['tcId']}');
          expect(c.length, lv.ciphertextBytes);
        }
      });

      test('Decaps(dk, c) gives the expected secret, including implicit rejection', () {
        for (final t in cases('decapsulation')) {
          expect(_toHex(lv.decapsulate(_hex(t['dk']), _hex(t['c']))), (t['k'] as String).toLowerCase(), reason: 'tcId ${t['tcId']}');
        }
      });

      test('the encapsulation-key check accepts and refuses what NIST does', () {
        for (final t in cases('encapsulationKeyCheck')) {
          expect(lv.isValidPublicKey(_hex(t['ek'])), t['testPassed'], reason: 'tcId ${t['tcId']}');
        }
      });
    });
  }

  test('HKDF-SHA256 matches RFC 5869 test case 1', () {
    final okm = hkdfSha256(
      ikm: _hex('0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b'),
      salt: _hex('000102030405060708090a0b0c'),
      info: _hex('f0f1f2f3f4f5f6f7f8f9'),
      length: 42,
    );
    expect(_toHex(okm), '3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865');
  });

  group('DQH2 hybrid key wrap', () {
    final alice = _Who(bip39.generateMnemonic());
    final bob = _Who(bip39.generateMnemonic());
    final contentKey = Uint8List.fromList(List.generate(32, (i) => i * 7));

    test('the ML-KEM key comes from the recovery phrase, so it needs no new backup', () {
      final lv = PqKem.current;
      expect(lv.name, 'ML-KEM-1024');
      final again = lv.keyPairFromSeed(lv.seedFromMnemonic(alice.mnemonic)).$1;
      expect(_toHex(again), _toHex(alice.kem));
      expect(alice.kem.length, 1568);
      expect(_toHex(bob.kem), isNot(_toHex(alice.kem)));
      expect(lv.isValidPublicKey(alice.kem), isTrue);
    });

    test('round trip for the recipient', () async {
      final w = await EciesService.encryptHybrid(data: contentKey, publicKeyHex: bob.publicKey, kemPublicKey: bob.kem);
      expect(EciesService.formatOf(w), 'DQH2');
      expect(w.length, 4 + 33 + 1568 + contentKey.length + 16);
      expect(await EciesService.decryptWithPrivateKey(encryptedData: w, mnemonic: bob.mnemonic), contentKey);
    });

    test('nobody else can unwrap it, and any changed byte is refused', () async {
      final w = await EciesService.encryptHybrid(data: contentKey, publicKeyHex: bob.publicKey, kemPublicKey: bob.kem);
      await expectLater(EciesService.decryptWithPrivateKey(encryptedData: w, mnemonic: alice.mnemonic), throwsException);
      for (final i in [5, 40, 500, w.length - 20, w.length - 1]) {
        final bad = Uint8List.fromList(w)..[i] ^= 1;
        await expectLater(EciesService.decryptWithPrivateKey(encryptedData: bad, mnemonic: bob.mnemonic), throwsException,
            reason: 'byte $i');
      }
    });

    test("a wrap made with someone else's ML-KEM key does not open", () async {
      // Right secp256k1 key, wrong ML-KEM key: both halves are needed.
      final w = await EciesService.encryptHybrid(data: contentKey, publicKeyHex: bob.publicKey, kemPublicKey: alice.kem);
      await expectLater(EciesService.decryptWithPrivateKey(encryptedData: w, mnemonic: bob.mnemonic), throwsException);
    });

    test('DQH1 wraps (ML-KEM-768, testnet before the switch) still open', () async {
      final w = await EciesService.encryptHybrid(
          data: contentKey, publicKeyHex: bob.publicKey, kemPublicKey: bob.kem768, level: PqKem.mlKem768);
      expect(EciesService.formatOf(w), 'DQH1');
      expect(w.length, 4 + 33 + 1088 + contentKey.length + 16);
      expect(await EciesService.decryptWithPrivateKey(encryptedData: w, mnemonic: bob.mnemonic), contentKey);
      // A DQH1 header on a DQH2 body is refused (the format tag is bound into the keys).
      final w2 = await EciesService.encryptHybrid(data: contentKey, publicKeyHex: bob.publicKey, kemPublicKey: bob.kem);
      final relabelled = Uint8List.fromList(w2)..setAll(0, 'DQH1'.codeUnits);
      await expectLater(EciesService.decryptWithPrivateKey(encryptedData: relabelled, mnemonic: bob.mnemonic), throwsException);
    });

    test('keys wrapped before (BIE1) still open', () async {
      final w = await EciesService.encryptWithPublicKey(data: contentKey, publicKeyHex: bob.publicKey);
      expect(EciesService.formatOf(w), 'BIE1');
      expect(await EciesService.decryptWithPrivateKey(encryptedData: w, mnemonic: bob.mnemonic), contentKey);
    });
  });
}
