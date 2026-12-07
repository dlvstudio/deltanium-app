// Browser only (webcrypto uses the browser's crypto; the VM needs `dart run webcrypto:setup`):
//   flutter test --platform chrome test/pq_group_keys_roundtrip_test.dart
@TestOn('browser')
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:bip39/bip39.dart' as bip39;
import 'package:deltanium_app/services/crypto_service.dart';
import 'package:deltanium_app/services/ecies_service.dart';
import 'package:deltanium_app/services/file_crypto_service.dart';
import 'package:deltanium_app/services/pq_group_keys.dart';
import 'package:deltanium_app/services/pq_kem.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Who {
  final String mnemonic;
  final String publicKey;
  _Who(this.mnemonic) : publicKey = CryptoService.getPublicKeyHex(CryptoService.generateKeyPairFromMnemonic(mnemonic));
}

Uint8List _randomBytes(int n, [int seed = 7]) {
  final r = Random(seed);
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}

void main() {
  final a = _Who(bip39.generateMnemonic());
  final b = _Who(bip39.generateMnemonic());
  final c = _Who(bip39.generateMnemonic());
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('Q3 group keys (followers posts, CPQ3)', () {
    const tag = 'followers-v3:2026-12';
    tearDown(() => FileCryptoService.rekeySourceForTests = null);

    test('the author encrypts a followers post; a follower with a grant reads it, someone without one cannot', () async {
      final data = _randomBytes(70000, 11);
      final enc = await FileCryptoService.encryptAndSplitFile(
        fileData: data,
        fileName: 'post.json',
        ownerPublicKey: CryptoService.normalizePublicKey(a.publicKey),
        mnemonic: a.mnemonic,
        fileType: 'post',
        shareType: 'followers',
        policyTag: tag,
        capsuleFor: 'tag',
        policyScheme: PqGroupKeys.scheme,
      );
      final entry = (enc['metadataEntries'] as List).cast<Map<String, dynamic>>().first;
      expect(entry['policyScheme'], 'CPQ3');
      expect(String.fromCharCodes(base64Decode(entry['encapsulatedForRecipient'] as String).sublist(0, 4)), 'DGK3');

      // Central holds B's grant (the month's group key, DQH2 for B's ML-KEM key); C has none.
      final grantB = base64Encode(await EciesService.encryptHybrid(
          data: PqGroupKeys.groupKey(a.mnemonic, tag),
          publicKeyHex: CryptoService.convertToCompressedPublicKey(b.publicKey),
          kemPublicKey: PqKem.current.keyPairFromMnemonic(b.mnemonic).$1));
      FileCryptoService.rekeySourceForTests = (follower, author, t) async =>
          t == tag && CryptoService.normalizePublicKey(follower) == CryptoService.normalizePublicKey(b.publicKey) ? grantB : null;

      Future<Uint8List> readAs(_Who who) async {
        Uint8List blockBytes(String id) =>
            (enc['blocks'] as List).cast<Map<String, dynamic>>().firstWhere((x) => x['blockId'] == id)['encryptedContent'] as Uint8List;
        final storeMetadata = {
          'fileId': entry['fileId'],
          'ownerPubKey': entry['ownerPubKey'],
          'encryptedKey': entry['encryptedKey'],
          'policyTag': tag,
          'capsuleFor': 'tag',
          'policyScheme': 'CPQ3',
          'encapsulatedForRecipient': entry['encapsulatedForRecipient'],
        };
        final meta = await FileCryptoService.decryptMetadataBlock(
          storeMetadata: storeMetadata,
          encryptedMetadataBlock: blockBytes(entry['firstBlockId'] as String),
          userPublicKey: CryptoService.normalizePublicKey(who.publicKey),
          mnemonic: who.mnemonic,
        );
        return FileCryptoService.decryptFile(
          fileMetadata: {...storeMetadata, 'fileSize': int.parse(meta['fileSize'].toString())},
          encryptedBlocks: [for (final id in (meta['contentBlockIds'] as List).cast<String>()) blockBytes(id)],
          userPublicKey: CryptoService.normalizePublicKey(who.publicKey),
          mnemonic: who.mnemonic,
        );
      }

      expect(await readAs(b), data);
      expect(await readAs(a), data, reason: 'the author reads through their own ECIES entry');
      await expectLater(readAs(c), throwsA(anything));
    });
  });

}
