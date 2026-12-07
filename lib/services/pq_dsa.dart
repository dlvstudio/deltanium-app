import 'dart:convert';
import 'dart:typed_data';

import 'package:bip39/bip39.dart' as bip39;
import 'package:crypto/crypto.dart';
import 'package:deltanium_app/config/network.dart';
import 'package:deltanium_app/services/pq_kem.dart' show hkdfSha256;
import 'package:pqcrypto/pqcrypto.dart' show DilithiumParams, MlDsa;

/// ML-DSA-87 (FIPS 204, category 5): the quantum-safe half of the key's request signatures.
///
/// Every request the App signs for Central is signed twice: secp256k1 ECDSA (`X-Signature`) and ML-DSA-87
/// (`X-PQ-Signature`) over the same text, network-scoped, with the FIPS 204 context [context]. The ML-DSA key comes
/// from the recovery phrase, like the secp256k1 key, so there is nothing new to back up. Its public key goes into the
/// on-chain profile as `dsa`; from 10 minutes after that, Central and the Blockers refuse the key's requests that do
/// not carry a valid ML-DSA signature too, so a forged ECDSA signature alone no longer moves its D.
class PqDsa {
  PqDsa._();

  static const DilithiumParams params = DilithiumParams.mlDsa87;
  static const int publicKeyBytes = 2592;
  static const int signatureBytes = 4627;
  static final Uint8List context = Uint8List.fromList(ascii.encode('deltanium/request v1'));

  static String? _cachedFor;
  static Uint8List? _pk;
  static Uint8List? _sk;

  /// The 32-byte ML-DSA seed ξ for [mnemonic]: HKDF-SHA256(BIP39 seed, salt "deltanium/pq", info "ML-DSA-87 keygen v1").
  static Uint8List seedFromMnemonic(String mnemonic) => hkdfSha256(
        ikm: Uint8List.fromList(bip39.mnemonicToSeed(mnemonic)),
        salt: Uint8List.fromList(utf8.encode('deltanium/pq')),
        info: Uint8List.fromList(utf8.encode('ML-DSA-87 keygen v1')),
        length: 32,
      );

  /// ML-DSA.KeyGen_internal(ξ).
  static (Uint8List pk, Uint8List sk) keyPairFromSeed(Uint8List xi) =>
      MlDsa.generateKeyPairSeeded(params, Uint8List.fromList(xi));

  static (Uint8List pk, Uint8List sk) keyPairFromMnemonic(String mnemonic) {
    final id = sha256.convert(utf8.encode(mnemonic)).toString();
    if (_cachedFor == id && _pk != null && _sk != null) return (_pk!, _sk!);
    final xi = seedFromMnemonic(mnemonic);
    final (pk, sk) = keyPairFromSeed(xi);
    xi.fillRange(0, xi.length, 0);
    _cachedFor = id;
    _pk = pk;
    _sk = sk;
    return (pk, sk);
  }

  /// The public key to publish for [mnemonic], base64.
  static String publicKeyBase64(String mnemonic) => base64Encode(keyPairFromMnemonic(mnemonic).$1);

  /// Hedged ML-DSA-87 signature (base64) over [scopedMessage]: the text after network scoping, as ECDSA signs it.
  static String sign(String scopedMessage, String mnemonic) {
    final sk = keyPairFromMnemonic(mnemonic).$2;
    return base64Encode(MlDsa.sign(sk, Uint8List.fromList(utf8.encode(scopedMessage)), params, ctx: context));
  }

  static bool verify(Uint8List pk, String scopedMessage, String signatureBase64) {
    try {
      return MlDsa.verify(pk, Uint8List.fromList(utf8.encode(scopedMessage)), base64Decode(signatureBase64), params, ctx: context);
    } catch (_) {
      return false;
    }
  }

  /// The `X-PQ-Signature` header for a request that changes something (not GET/HEAD), over the same unscoped text
  /// as its ECDSA `X-Signature`; empty for reads or when signing fails. Central and the Stores need it once the key
  /// has bound its ML-DSA key.
  static Map<String, String> header(String method, String dataToSign, String mnemonic) {
    final m = method.toUpperCase();
    if (m == 'GET' || m == 'HEAD') return const {};
    try {
      return {'X-PQ-Signature': sign(Network.scope(dataToSign), mnemonic)};
    } catch (_) {
      return const {};
    }
  }

  /// Forget the cached key pair (sign-out). The secret key is wiped; the public key may still be held by callers.
  static void clear() {
    _sk?.fillRange(0, _sk!.length, 0);
    _cachedFor = null;
    _pk = null;
    _sk = null;
  }
}
