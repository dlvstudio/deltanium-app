import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:bip39/bip39.dart' as bip39;
import 'package:cryptography/cryptography.dart' as crypto_lib;
import 'package:deltanium_app/services/crypto_service.dart';
import 'package:deltanium_app/services/ecies_service.dart';
import 'package:deltanium_app/services/pq_kem.dart' show hkdfSha256;
import 'package:deltanium_app/services/pq_key_directory.dart';

/// Q3: followers and subscribers posts without Umbral PRE (which rests on secp256k1 and has no post-quantum form).
///
/// policyScheme "CPQ3", tags `followers-v3:YYYY-MM` and `subscribers-v3:YYYY-MM`.
///
/// - Each tag has a group key G = HKDF-SHA256(BIP39 seed, salt "deltanium/group v1", info tag), 32 bytes. It comes
///   from the phrase, not from the secp256k1 key, so breaking the public key does not give it; the author can always
///   derive it again.
/// - A post's content key K is sealed under G: `DGK3 | nonce(12) | AES-256-GCM(G, K, aad = "DGK3" + tag)`. That is
///   the post's `encapsulatedForRecipient`, where a PRE capsule used to be.
/// - Each follower (subscriber) gets G once per tag, wrapped with the DQH2 hybrid (secp256k1 + ML-KEM-1024) for their
///   published ML-KEM key. Central keeps these grants where it kept PRE rekeys (same upload, fetch and access rules),
///   and sees only ciphertext. A follower who has not published an ML-KEM key gets no grant (never a classical
///   wrap): Central keeps listing them as missing, and they are granted once they publish.
/// - Someone who unfollows (or stops paying) gets no grant for later months, as with PRE v2.
class PqGroupKeys {
  PqGroupKeys._();

  static const scheme = 'CPQ3';
  static const _magic = 'DGK3';
  static const _keyBytes = 32;

  static String _month(DateTime t) => '${t.year.toString().padLeft(4, '0')}-${t.month.toString().padLeft(2, '0')}';

  /// Tag for a new followers post, e.g. `followers-v3:2026-12`.
  static String followersTag([DateTime? at]) => 'followers-v3:${_month((at ?? DateTime.now()).toUtc())}';

  /// Tag for a new subscribers-only post, e.g. `subscribers-v3:2026-12`.
  static String subscribersTag([DateTime? at]) => 'subscribers-v3:${_month((at ?? DateTime.now()).toUtc())}';

  /// Followers tags of this month and the [months] - 1 before it: what a new follower is granted.
  static List<String> recentFollowersTags({int months = 12, DateTime? at}) {
    final now = (at ?? DateTime.now()).toUtc();
    return [for (var i = 0; i < months; i++) followersTag(DateTime.utc(now.year, now.month - i, 1))];
  }

  static bool isV3Tag(String? tag) =>
      tag != null && (tag.startsWith('followers-v3:') || tag.startsWith('subscribers-v3:'));

  /// The author's group key for [tag].
  static Uint8List groupKey(String mnemonic, String tag) => hkdfSha256(
        ikm: Uint8List.fromList(bip39.mnemonicToSeed(mnemonic)),
        salt: Uint8List.fromList(utf8.encode('deltanium/group v1')),
        info: Uint8List.fromList(utf8.encode(tag)),
        length: _keyBytes,
      );

  static List<int> _aad(String tag) => utf8.encode('$_magic$tag');

  /// Seals the content key [contentKey] under the group key [group] of [tag].
  static Future<Uint8List> seal(Uint8List contentKey, Uint8List group, String tag) async {
    final r = Random.secure();
    final nonce = List<int>.generate(12, (_) => r.nextInt(256));
    final box = await crypto_lib.AesGcm.with256bits()
        .encrypt(contentKey, secretKey: crypto_lib.SecretKey(group), nonce: nonce, aad: _aad(tag));
    return Uint8List.fromList([..._magic.codeUnits, ...nonce, ...box.cipherText, ...box.mac.bytes]);
  }

  /// The content key sealed in [capsule], or throws (wrong group key, wrong tag, or not a CPQ3 capsule).
  static Future<Uint8List> open(Uint8List capsule, Uint8List group, String tag) async {
    if (capsule.length < 4 + 12 + 16 || String.fromCharCodes(capsule.sublist(0, 4)) != _magic) {
      throw Exception('Not a CPQ3 capsule');
    }
    final clear = await crypto_lib.AesGcm.with256bits().decrypt(
      crypto_lib.SecretBox(capsule.sublist(16, capsule.length - 16),
          nonce: capsule.sublist(4, 16), mac: crypto_lib.Mac(capsule.sublist(capsule.length - 16))),
      secretKey: crypto_lib.SecretKey(group),
      aad: _aad(tag),
    );
    return Uint8List.fromList(clear);
  }

  /// [follower]'s grant for [tag] (base64): the group key wrapped DQH2 for their ML-KEM key, or null when they have
  /// not published one (no classical fallback: that would bring back harvest-now-decrypt-later).
  static Future<String?> grantFor(String mnemonic, String tag, String follower) async {
    final compressed = CryptoService.convertToCompressedPublicKey(follower);
    final kem = await PqKeyDirectory.kemFor(compressed);
    if (kem == null) return null;
    final wrapped = await EciesService.encryptHybrid(data: groupKey(mnemonic, tag), publicKeyHex: compressed, kemPublicKey: kem);
    return base64Encode(wrapped);
  }

  /// The group key in a grant made for the signed-in key. Only a DQH2 (ML-KEM-1024) wrap is accepted.
  static Future<Uint8List> openGrant(String grantBase64, String mnemonic) async {
    final wrapped = base64Decode(grantBase64);
    if (EciesService.formatOf(wrapped) != EciesService.HYBRID_MAGIC) throw Exception('A CPQ3 grant must be ML-KEM-1024 (DQH2)');
    final g = await EciesService.decryptWithPrivateKey(encryptedData: wrapped, mnemonic: mnemonic);
    if (g.length != _keyBytes) throw Exception('Bad CPQ3 grant');
    return g;
  }

  /// A follower opens a CPQ3 post: [grantBase64] (from Central) gives the group key, which opens [capsule].
  static Future<Uint8List> openWithGrant(Uint8List capsule, String grantBase64, String mnemonic, String tag) async =>
      open(capsule, await openGrant(grantBase64, mnemonic), tag);
}
