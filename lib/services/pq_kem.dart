import 'dart:convert';
import 'dart:typed_data';

import 'package:bip39/bip39.dart' as bip39;
import 'package:crypto/crypto.dart';
import 'package:pqcrypto/pqcrypto.dart' show KyberKem, PqcKem;

/// One ML-KEM parameter set (FIPS 203) and how a key pair for it is derived from the recovery phrase.
class PqKemLevel {
  final String name;
  final int k;
  final KyberKem _kem;
  final String _seedInfo;

  PqKemLevel._(this.name, this.k, this._kem, this._seedInfo);

  int get publicKeyBytes => 384 * k + 32;
  int get secretKeyBytes => 768 * k + 96;
  int get ciphertextBytes => k == 4 ? 1568 : 32 * (10 * k + 4);
  static const int sharedSecretBytes = 32;

  // The last derived key pair, for the phrase whose hash is [_cachedFor]: BIP39 seeding is slow.
  String? _cachedFor;
  Uint8List? _cachedEk;
  Uint8List? _cachedDk;

  /// The 64-byte `d‖z` seed for [mnemonic]: HKDF-SHA256(BIP39 seed, salt "deltanium/pq", info "<name> keygen v1").
  Uint8List seedFromMnemonic(String mnemonic) => hkdfSha256(
        ikm: Uint8List.fromList(bip39.mnemonicToSeed(mnemonic)),
        salt: Uint8List.fromList(utf8.encode('deltanium/pq')),
        info: Uint8List.fromList(utf8.encode(_seedInfo)),
        length: 64,
      );

  /// Encapsulation and decapsulation keys for [mnemonic].
  (Uint8List ek, Uint8List dk) keyPairFromMnemonic(String mnemonic) {
    final id = sha256.convert(utf8.encode(mnemonic)).toString();
    if (_cachedFor == id && _cachedEk != null && _cachedDk != null) return (_cachedEk!, _cachedDk!);
    final (ek, dk) = keyPairFromSeed(seedFromMnemonic(mnemonic));
    _cachedFor = id;
    _cachedEk = ek;
    _cachedDk = dk;
    return (ek, dk);
  }

  /// ML-KEM.KeyGen_internal(d, z) for a 64-byte `d‖z`.
  (Uint8List ek, Uint8List dk) keyPairFromSeed(Uint8List dz) {
    if (dz.length != 64) throw ArgumentError('ML-KEM seed must be 64 bytes (d‖z)');
    // The library zeroes buffers it owns; hand it a copy so the caller's stays intact.
    return _kem.generateKeyPair(Uint8List.fromList(dz));
  }

  /// True when [ek] passes the FIPS 203 encapsulation-key checks (length and modulus).
  bool isValidPublicKey(Uint8List ek) {
    try {
      _kem.encapsulate(ek, Uint8List(32));
      return true;
    } catch (_) {
      return false;
    }
  }

  /// `(ciphertext, sharedSecret)` for [ek]. [m] fixes the randomness (tests only).
  (Uint8List ct, Uint8List ss) encapsulate(Uint8List ek, [Uint8List? m]) =>
      _kem.encapsulate(ek, m == null ? null : Uint8List.fromList(m));

  Uint8List decapsulate(Uint8List dk, Uint8List ct) => _kem.decapsulate(dk, ct);

  void clear() {
    _cachedEk?.fillRange(0, _cachedEk!.length, 0);
    _cachedDk?.fillRange(0, _cachedDk!.length, 0);
    _cachedFor = null;
    _cachedEk = null;
    _cachedDk = null;
  }
}

/// ML-KEM keys for wrapping content keys so that a future quantum computer cannot unwrap them.
///
/// The key pair is derived from the recovery phrase, like the secp256k1 key, so there is nothing new to back up. The
/// public (encapsulation) key goes into the key's on-chain profile as `kem`.
///
/// Deltanium uses **ML-KEM-1024** (category 5), the highest FIPS 203 level, following the Cryptography Incident Review
/// Group's advice (2026-11-30) to pick the highest level an application can support after the new quantum attacks on
/// module lattices, which weaken as the module rank k grows. ML-KEM-768 is kept only to open DQH1 wraps made on
/// testnet before the switch.
class PqKem {
  PqKem._();

  static final PqKemLevel mlKem1024 = PqKemLevel._('ML-KEM-1024', 4, PqcKem.kyber1024, 'ML-KEM-1024 keygen v1');
  static final PqKemLevel mlKem768 = PqKemLevel._('ML-KEM-768', 3, PqcKem.kyber768, 'ML-KEM-768 keygen v1');

  /// The level new keys and wraps use.
  static PqKemLevel get current => mlKem1024;

  /// The public key to publish for [mnemonic], base64.
  static String publicKeyBase64(String mnemonic) => base64Encode(current.keyPairFromMnemonic(mnemonic).$1);

  /// Forget the cached key pairs (sign-out).
  static void clear() {
    mlKem1024.clear();
    mlKem768.clear();
  }
}

/// HKDF-SHA256 (RFC 5869).
Uint8List hkdfSha256({required Uint8List ikm, required Uint8List salt, required Uint8List info, required int length}) {
  final prk = Hmac(sha256, salt.isEmpty ? Uint8List(32) : salt).convert(ikm).bytes;
  final out = BytesBuilder();
  var t = <int>[];
  for (var i = 1; out.length < length; i++) {
    t = Hmac(sha256, prk).convert([...t, ...info, i]).bytes;
    out.add(t);
  }
  return Uint8List.fromList(out.toBytes().sublist(0, length));
}
