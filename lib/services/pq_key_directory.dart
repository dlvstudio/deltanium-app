import 'dart:convert';
import 'dart:typed_data';

import 'package:deltanium_app/services/app_logger.dart';
import 'package:deltanium_app/services/auth_service.dart';
import 'package:deltanium_app/services/crypto_service.dart';
import 'package:deltanium_app/services/ecies_service.dart';
import 'package:deltanium_app/services/pq_dsa.dart';
import 'package:deltanium_app/services/pq_kem.dart';
import 'package:deltanium_app/services/social_service.dart';
import 'package:deltanium_app/services/wallet_service.dart';

/// Who has an ML-KEM-1024 key, and wrapping content keys with it.
///
/// A recipient's ML-KEM key is the `kem` field of their on-chain profile. When they have one, content keys for them
/// are wrapped with the DQH2 hybrid (secp256k1 + ML-KEM-1024); otherwise with classical ECIES (BIE1), which every
/// App version can open. The signed-in key's own copies always use the hybrid: its ML-KEM key comes from the phrase.
///
/// A Blocker that served a wrong `kem` could only take away the ML-KEM half: the secp256k1 half is still needed
/// to open a DQH2 wrap, so the result is never weaker than BIE1.
class PqKeyDirectory {
  PqKeyDirectory._();

  static const Duration _found = Duration(minutes: 30);
  static const Duration _missing = Duration(minutes: 2);
  static final Map<String, ({Uint8List? kem, DateTime at})> _cache = {};

  static String _norm(String pk) {
    try {
      return CryptoService.convertToCompressedPublicKey(pk.trim()).toLowerCase();
    } catch (_) {
      return pk.trim().toLowerCase();
    }
  }

  /// The ML-KEM-1024 key for [publicKeyHex], or null when it has none (or it cannot be looked up now).
  static Future<Uint8List?> kemFor(String publicKeyHex) async {
    final key = _norm(publicKeyHex);
    final auth = await AuthService().getCurrentAuthInfo();
    final me = auth?['publicKey'];
    final mnemonic = auth?['mnemonic'];
    if (me != null && mnemonic != null && _norm(me) == key) return PqKem.current.keyPairFromMnemonic(mnemonic).$1;

    final hit = _cache[key];
    if (hit != null && DateTime.now().difference(hit.at) < (hit.kem != null ? _found : _missing)) return hit.kem;
    Uint8List? kem;
    try {
      final p = await SocialService.profile(key);
      final b64 = p?.kem;
      if (b64 != null && b64.isNotEmpty) {
        final ek = base64Decode(b64);
        // Only ML-KEM-1024 keys are used; a 768 key published before the switch wraps as BIE1 until it is republished.
        if (ek.length == PqKem.current.publicKeyBytes && PqKem.current.isValidPublicKey(ek)) kem = ek;
      }
    } catch (e) {
      AppLogger.log('PqKeyDirectory: lookup failed for ${key.substring(0, 10)}…: $e');
    }
    _cache[key] = (kem: kem, at: DateTime.now());
    return kem;
  }

  /// Wraps [contentKey] for [recipientPublicKeyHex]: DQH2 when the recipient has an ML-KEM key, else BIE1.
  static Future<Uint8List> wrapKey(Uint8List contentKey, String recipientPublicKeyHex) async {
    final compressed = CryptoService.convertToCompressedPublicKey(recipientPublicKeyHex);
    final kem = await kemFor(compressed);
    if (kem != null) {
      return EciesService.encryptHybrid(data: contentKey, publicKeyHex: compressed, kemPublicKey: kem);
    }
    return EciesService.encryptWithPublicKey(data: contentKey, publicKeyHex: compressed);
  }

  /// The signed-in key's ML-KEM public key, base64 (what goes into its profile as `kem`).
  static Future<String?> myKem() async {
    final auth = await AuthService().getCurrentAuthInfo();
    final mnemonic = auth?['mnemonic'];
    return mnemonic == null ? null : PqKem.publicKeyBase64(mnemonic);
  }

  /// The signed-in key's ML-DSA-87 public key, base64 (what goes into its profile as `dsa`).
  static Future<String?> myDsa() async {
    final auth = await AuthService().getCurrentAuthInfo();
    final mnemonic = auth?['mnemonic'];
    return mnemonic == null ? null : PqDsa.publicKeyBase64(mnemonic);
  }

  /// Whether the signed-in key's profile on chain already carries its ML-KEM-1024 and ML-DSA-87 keys.
  static Future<bool?> isPublished() async {
    final auth = await AuthService().getCurrentAuthInfo();
    final me = auth?['publicKey'];
    final mine = await myKem();
    final myDsaKey = await myDsa();
    if (me == null || mine == null || myDsaKey == null) return null;
    final p = await SocialService.profile(_norm(me));
    if (p == null) return null;
    // A published ML-KEM-768 key, or a profile from before ML-DSA, does not count: republish.
    return p.kem == mine && p.dsa == myDsaKey;
  }

  /// Publishes the signed-in key's ML-KEM and ML-DSA keys: a ProfileUpdate that repeats the current profile (a profile
  /// update replaces every field) plus `kem` and `dsa`. Costs the network tx fee.
  static Future<WalletResult> publish() async {
    final auth = await AuthService().getCurrentAuthInfo();
    final me = auth?['publicKey'];
    if (me == null) return const WalletResult(false, 401, null, 'Not signed in');
    final p = await SocialService.profile(_norm(me));
    if (p == null) return const WalletResult(false, 503, null, 'Profile lookup failed');
    final r = await SocialService.setProfile(name: p.name, bio: p.bio, avatar: p.avatar, birthDate: p.birthDate);
    if (r.ok) _cache.remove(_norm(me));
    return r;
  }

  static void clear() {
    _cache.clear();
    PqKem.clear();
    PqDsa.clear();
  }
}
