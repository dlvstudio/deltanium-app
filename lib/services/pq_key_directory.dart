import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:deltanium_app/config/network.dart';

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

  static final Set<String> _ensuring = {};
  static Timer? _retry;
  static int _retries = 0;

  /// Leading zero bits of the free binding's proof of work; must match Central (PQ_FREE_BIND_WORK_BITS).
  static const int bindWorkBits = 16;

  /// The proof of work for a free first binding: a nonce such that SHA-256(prefix + nonce) starts with
  /// [bindWorkBits] zero bits, prefix = scope("deltanium/pq-bind v1\n" + compressed key + "\n" + sha256hex(dsa)) + "\n".
  /// About 65 000 hashes: well under a second natively, a few seconds on the web. Yields to keep the UI responsive.
  static Future<String> bindWork(String publicKeyHex, String dsa, {int bits = bindWorkBits}) async {
    final prefix = utf8.encode(
        '${Network.scope('deltanium/pq-bind v1\n${_norm(publicKeyHex)}\n${sha256.convert(utf8.encode(dsa.trim()))}')}\n');
    for (var n = 0;; n++) {
      if (n % 4000 == 0 && n > 0) await Future<void>.delayed(Duration.zero);
      final h = sha256.convert([...prefix, ...utf8.encode('$n')]).bytes;
      var ok = true;
      for (var i = 0; i < bits && ok; i++) {
        ok = (h[i >> 3] & (0x80 >> (i & 7))) == 0;
      }
      if (ok) return '$n';
    }
  }

  /// Makes sure the signed-in key has published its ML-KEM and ML-DSA keys; publishes them if not. The network
  /// requires a bound ML-DSA key before a key can send D or social txs, and the first binding is free, so this runs
  /// by itself after every sign-in (a new account included). Quiet: a failure is logged and retried next time.
  static Future<bool> ensurePublished() async {
    final auth = await AuthService().getCurrentAuthInfo();
    final me = auth?['publicKey'];
    if (me == null || !_ensuring.add(_norm(me))) return false;
    var ok = false;
    try {
      final done = await isPublished();
      if (done == true) return ok = true;
      if (done == null) return false; // no Blocker answered; retried below
      final r = await publish();
      AppLogger.log('PqKeyDirectory: published ML-KEM/ML-DSA keys -> ${r.status} ${r.error ?? ''}');
      return ok = r.ok;
    } catch (e) {
      AppLogger.log('PqKeyDirectory: publish failed: $e');
      return false;
    } finally {
      _ensuring.remove(_norm(me));
      _scheduleRetry(me, ok);
    }
  }

  /// Until the keys are published, tries again every 5 minutes (up to an hour) while the same key is signed in:
  /// a busy network or a used-up free-binding quota only delays it.
  static void _scheduleRetry(String me, bool ok) {
    _retry?.cancel();
    if (ok || _retries >= 12) {
      _retries = 0;
      return;
    }
    _retries++;
    _retry = Timer(const Duration(minutes: 5), () async {
      final now = (await AuthService().getCurrentAuthInfo())?['publicKey'];
      if (now != null && _norm(now) == _norm(me)) await ensurePublished();
    });
  }

  /// Publishes the signed-in key's ML-KEM and ML-DSA keys: a ProfileUpdate that repeats the current profile (a profile
  /// update replaces every field) plus `kem` and `dsa`. The first binding of a key is free; later ones cost the tx fee.
  static Future<WalletResult> publish() async {
    final auth = await AuthService().getCurrentAuthInfo();
    final me = auth?['publicKey'];
    if (me == null) return const WalletResult(false, 401, null, 'Not signed in');
    final p = await SocialService.profile(_norm(me));
    if (p == null) return const WalletResult(false, 503, null, 'Profile lookup failed');
    final dsa = await myDsa();
    // The first binding is free with a small proof of work; once bound, the work is not needed (the tx fee is paid).
    final work = dsa == null || p.dsa == dsa ? null : await bindWork(me, dsa);
    final r = await SocialService.setProfile(name: p.name, bio: p.bio, avatar: p.avatar, birthDate: p.birthDate, bindWork: work);
    if (r.ok) _cache.remove(_norm(me));
    return r;
  }

  static void clear() {
    _retry?.cancel();
    _retry = null;
    _retries = 0;
    _cache.clear();
    PqKem.clear();
    PqDsa.clear();
  }
}
