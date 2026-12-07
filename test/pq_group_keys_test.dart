import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:bip39/bip39.dart' as bip39;
import 'package:deltanium_app/services/crypto_service.dart';
import 'package:deltanium_app/services/ecies_service.dart';
import 'package:deltanium_app/services/pq_group_keys.dart';
import 'package:deltanium_app/services/pq_kem.dart';
import 'package:flutter_test/flutter_test.dart';

/// Q3: followers posts without Umbral PRE. The post key is sealed under a monthly group key from the author's phrase;
/// each follower gets that group key over the DQH2 hybrid (secp256k1 + ML-KEM-1024).
void main() {
  final author = bip39.generateMnemonic();
  final follower = bip39.generateMnemonic();
  final other = bip39.generateMnemonic();
  String pk(String m) => CryptoService.convertToCompressedPublicKey(
      CryptoService.getPublicKeyHex(CryptoService.generateKeyPairFromMnemonic(m)));
  Uint8List kem(String m) => PqKem.current.keyPairFromMnemonic(m).$1;
  final r = Random.secure();
  final postKey = Uint8List.fromList(List.generate(32, (_) => r.nextInt(256)));
  const dec = 'followers-v3:2026-12', nov = 'followers-v3:2026-11';

  Future<String> grant(String tag, String to) async => base64Encode(await EciesService.encryptHybrid(
      data: PqGroupKeys.groupKey(author, tag), publicKeyHex: pk(to), kemPublicKey: kem(to)));

  test('tags, scheme, and a group key per author and month that the author can always derive again', () {
    expect(PqGroupKeys.followersTag(DateTime.utc(2026, 12, 4)), dec);
    expect(PqGroupKeys.subscribersTag(DateTime.utc(2027, 1, 3)), 'subscribers-v3:2027-01');
    expect(PqGroupKeys.recentFollowersTags(at: DateTime.utc(2027, 1, 5), months: 2), ['followers-v3:2027-01', dec]);
    expect(PqGroupKeys.scheme, 'CPQ3');
    expect(PqGroupKeys.isV3Tag('followers-v2:2026-12'), isFalse);
    expect(PqGroupKeys.groupKey(author, dec), PqGroupKeys.groupKey(author, dec));
    expect(PqGroupKeys.groupKey(author, dec), isNot(PqGroupKeys.groupKey(author, nov)));
    expect(PqGroupKeys.groupKey(author, dec), isNot(PqGroupKeys.groupKey(other, dec)));
  });

  test('a follower with this month\'s grant opens the post; another month\'s grant or tag does not', () async {
    final capsule = await PqGroupKeys.seal(postKey, PqGroupKeys.groupKey(author, dec), dec);
    expect(String.fromCharCodes(capsule.sublist(0, 4)), 'DGK3');
    expect(await PqGroupKeys.openWithGrant(capsule, await grant(dec, follower), follower, dec), postKey);
    await expectLater(PqGroupKeys.openWithGrant(capsule, await grant(nov, follower), follower, dec), throwsA(anything));
    await expectLater(PqGroupKeys.open(capsule, PqGroupKeys.groupKey(author, dec), nov), throwsA(anything));
  });

  test('a grant made for one follower opens for nobody else', () async {
    final g = await grant(dec, follower);
    await expectLater(PqGroupKeys.openGrant(g, other), throwsA(anything));
  });

  test('a classical (BIE1) grant is refused: grants are ML-KEM only', () async {
    final classical = await EciesService.encryptWithPublicKey(data: PqGroupKeys.groupKey(author, dec), publicKeyHex: pk(follower));
    await expectLater(PqGroupKeys.openGrant(base64Encode(classical), follower), throwsA(anything));
  });
}
