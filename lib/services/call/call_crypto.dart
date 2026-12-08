import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:bip39/bip39.dart' as bip39;
import 'package:crypto/crypto.dart' as crypto;
import 'package:deltanium_app/config/network.dart';
import 'package:deltanium_app/services/pq_dsa.dart';
import 'package:deltanium_app/services/pq_kem.dart';
import 'package:pointycastle/export.dart';

/// End-to-end protection of a 1-1 call (see QUANTUM_RESISTANCE.md, calls).
///
/// The caller's offer and the callee's answer are each signed twice by the sender's identity key: ECDSA (secp256k1)
/// and ML-DSA-87 (the key bound on chain). Central only forwards them, so it can change neither the SDP (and with it
/// the DTLS fingerprint that WebRTC checks) nor the call keys.
///
/// The call keys are fresh for every call and forgotten when it ends (forward secrecy): the caller sends an ephemeral
/// ML-KEM-1024 encapsulation key and an ephemeral secp256k1 key; the callee encapsulates to the first and does ECDH
/// with the second. Both halves go into the key (hybrid, like DQH2), so breaking secp256k1 alone gets nothing:
///
///   K    = HKDF-SHA256(ss_mlkem ‖ ss_ecdh, salt = callId, info = "deltanium/call v1" ‖ sha256(offer) ‖ sha256(answer))
///   k_AB = HKDF(K, info "caller to callee"),  k_BA = HKDF(K, info "callee to caller")
///   SAS  = 4 emoji from HKDF(K, info "sas"), shown on both screens to compare by voice.
///
/// The media frames are encrypted with these keys (FrameCryptor) inside WebRTC's own DTLS-SRTP.
class CallCrypto {
  CallCrypto._();

  static const String version = 'deltanium/call v1';
  static const Duration maxAge = Duration(seconds: 60);
  static final ECDomainParameters _curve = ECDomainParameters('secp256k1');

  static const List<String> sasEmoji = [
    '🐶', '🐱', '🦁', '🐴', '🦄', '🐷', '🐘', '🐰', '🐼', '🐔', '🐧', '🐢', '🐟', '🐙', '🦋', '🌷',
    '🌳', '🌵', '🍄', '🌏', '🌙', '☁️', '🔥', '🍌', '🍎', '🍓', '🌽', '🍕', '🎂', '❤️', '😀', '🤖',
    '🎩', '👓', '🔧', '🎅', '👍', '☂️', '⌛', '⏰', '🎁', '💡', '📕', '✏️', '📎', '✂️', '🔒', '🔑',
    '🔨', '☎️', '🏁', '🚂', '🚲', '✈️', '🚀', '🏆', '⚽', '🎸', '🎺', '🔔', '⚓', '🎧', '📁', '📌',
  ];

  // ---------------------------------------------------------------- offer

  /// Builds the caller's signed offer. Keep [CallOfferSecrets] in memory until the answer arrives, then drop it.
  static (String envelope, CallOfferSecrets secrets) makeOffer({
    required String callId,
    required String from,
    required String to,
    required String media,
    required String sdp,
    required String mnemonic,
    DateTime? now,
    Random? random,
  }) {
    final rnd = random ?? Random.secure();
    final (ek, dk) = PqKem.mlKem1024.keyPairFromSeed(_randomBytes(rnd, 64));
    final ecdhPriv = _randomScalar(rnd);
    final body = json.encode({
      'v': 1,
      'type': 'offer',
      'callId': callId,
      'from': _norm(from),
      'to': _norm(to),
      'ts': _ts(now),
      'media': media,
      'sdp': sdp,
      'ek': base64Encode(ek),
      'ecdh': _hex(_pubOf(ecdhPriv)),
    });
    return (_seal(body, mnemonic), CallOfferSecrets(callId, body, dk, ecdhPriv));
  }

  /// Checks a received offer: signed by [fromKey] (ECDSA) and its bound ML-DSA key [fromDsa], meant for [me], fresh.
  static CallOffer openOffer(String envelope, {required String fromKey, required String fromDsa, required String me, DateTime? now}) {
    final (body, map) = _open(envelope, fromKey, fromDsa);
    _check(map['type'] == 'offer', 'not an offer');
    _common(map, fromKey, me, now);
    for (final f in ['callId', 'media', 'sdp', 'ek', 'ecdh']) {
      _check(map[f] is String && (map[f] as String).isNotEmpty, 'offer without $f');
    }
    _check(map['media'] == 'audio' || map['media'] == 'video', 'unknown media');
    final ek = base64Decode(map['ek'] as String);
    _check(PqKem.mlKem1024.isValidPublicKey(ek), 'bad ML-KEM key');
    return CallOffer(body, map['callId'] as String, map['media'] as String, map['sdp'] as String, ek, _point(map['ecdh'] as String));
  }

  // ---------------------------------------------------------------- answer

  /// The callee's signed answer to [offer], and the call keys (send = callee to caller).
  static (String envelope, CallKeys keys) makeAnswer({
    required CallOffer offer,
    required String from,
    required String to,
    required String sdp,
    required String mnemonic,
    DateTime? now,
    Random? random,
  }) {
    final rnd = random ?? Random.secure();
    final (ct, ssKem) = PqKem.mlKem1024.encapsulate(offer.ek, _randomBytes(rnd, 32));
    final ecdhPriv = _randomScalar(rnd);
    final ssEcdh = _ecdh(ecdhPriv, offer.ecdh);
    final body = json.encode({
      'v': 1,
      'type': 'answer',
      'callId': offer.callId,
      'from': _norm(from),
      'to': _norm(to),
      'ts': _ts(now),
      'sdp': sdp,
      'ct': base64Encode(ct),
      'ecdh': _hex(_pubOf(ecdhPriv)),
      'offer': _sha(offer.body),
    });
    final keys = _keys(ssKem, ssEcdh, offer.callId, offer.body, body, caller: false);
    _wipe(ssKem);
    _wipe(ssEcdh);
    return (_seal(body, mnemonic), keys);
  }

  /// Checks the callee's answer against the offer it answers and derives the call keys (send = caller to callee).
  static (CallAnswer answer, CallKeys keys) openAnswer(String envelope, CallOfferSecrets secrets,
      {required String fromKey, required String fromDsa, required String me, DateTime? now}) {
    final (body, map) = _open(envelope, fromKey, fromDsa);
    _check(map['type'] == 'answer', 'not an answer');
    _common(map, fromKey, me, now);
    _check(map['callId'] == secrets.callId, 'answer for another call');
    _check(map['offer'] == _sha(secrets.offerBody), 'answer to another offer');
    _check(map['sdp'] is String && map['ct'] is String && map['ecdh'] is String, 'incomplete answer');
    final ssKem = PqKem.mlKem1024.decapsulate(secrets.dk, base64Decode(map['ct'] as String));
    final ssEcdh = _ecdh(secrets.ecdhPriv, _point(map['ecdh'] as String));
    final keys = _keys(ssKem, ssEcdh, secrets.callId, secrets.offerBody, body, caller: true);
    _wipe(ssKem);
    _wipe(ssEcdh);
    secrets.forget();
    return (CallAnswer(body, map['sdp'] as String), keys);
  }

  // ---------------------------------------------------------------- keys

  static CallKeys _keys(Uint8List ssKem, Uint8List ssEcdh, String callId, String offerBody, String answerBody,
      {required bool caller}) {
    final ikm = Uint8List.fromList([...ssKem, ...ssEcdh]);
    final k = hkdfSha256(
      ikm: ikm,
      salt: _utf8(callId),
      info: Uint8List.fromList([..._utf8(version), ..._shaBytes(offerBody), ..._shaBytes(answerBody)]),
      length: 32,
    );
    _wipe(ikm);
    Uint8List sub(String info, int n) => hkdfSha256(ikm: k, salt: Uint8List(0), info: _utf8(info), length: n);
    final ab = sub('caller to callee', 32);
    final ba = sub('callee to caller', 32);
    final sas = sub('sas', 4).map((b) => sasEmoji[b % sasEmoji.length]).join(' ');
    final next = sub('ratchet', 32);
    _wipe(k);
    return caller ? CallKeys(ab, ba, sas, next) : CallKeys(ba, ab, sas, next);
  }

  /// The next pair of keys, the same on both ends (every few minutes). The caller wipes the old ones once no frame
  /// needs them any more ([CallKeys.forget]).
  static CallKeys ratchet(CallKeys keys, {required bool caller}) {
    Uint8List sub(String info, int n) => hkdfSha256(ikm: keys.chain, salt: Uint8List(0), info: _utf8(info), length: n);
    final ab = sub('caller to callee', 32);
    final ba = sub('callee to caller', 32);
    final next = sub('ratchet', 32);
    return caller ? CallKeys(ab, ba, keys.sas, next) : CallKeys(ba, ab, keys.sas, next);
  }

  // ---------------------------------------------------------------- signing

  static String _message(String body) => Network.scope('$version\n$body');

  static String _seal(String body, String mnemonic) {
    final scoped = _message(body);
    return json.encode({'body': body, 'sig': _ecdsaSign(scoped, mnemonic), 'pq': PqDsa.sign(scoped, mnemonic)});
  }

  static (String, Map<String, dynamic>) _open(String envelope, String fromKey, String fromDsa) {
    final Map<String, dynamic> env;
    try {
      env = json.decode(envelope) as Map<String, dynamic>;
    } catch (_) {
      throw const CallCryptoError('malformed message');
    }
    final body = env['body'], sig = env['sig'], pq = env['pq'];
    _check(body is String && sig is String && pq is String, 'unsigned message');
    final scoped = _message(body as String);
    _check(_ecdsaVerify(fromKey, scoped, sig as String), 'bad ECDSA signature');
    _check(PqDsa.verify(base64Decode(fromDsa), scoped, pq as String), 'bad ML-DSA signature');
    final map = json.decode(body) as Map<String, dynamic>;
    _check(map['v'] == 1, 'unknown version');
    return (body, map);
  }

  static void _common(Map<String, dynamic> map, String fromKey, String me, DateTime? now) {
    _check(map['from'] == _norm(fromKey), 'sender mismatch');
    _check(map['to'] == _norm(me), 'not meant for this key');
    final ts = map['ts'];
    _check(ts is int, 'no timestamp');
    final age = (now ?? DateTime.now()).toUtc().difference(DateTime.fromMillisecondsSinceEpoch((ts as int) * 1000, isUtc: true));
    _check(age.abs() <= maxAge, 'expired');
  }

  static String _ecdsaSign(String message, String mnemonic) {
    final d = _privFromMnemonic(mnemonic);
    final signer = Signer('SHA-256/DET-ECDSA')..init(true, PrivateKeyParameter<ECPrivateKey>(ECPrivateKey(d, _curve)));
    var sig = signer.generateSignature(_utf8(message)) as ECSignature;
    final halfN = _curve.n >> 1;
    if (sig.s > halfN) sig = ECSignature(sig.r, _curve.n - sig.s);
    return base64Encode(_der(sig.r, sig.s));
  }

  static bool _ecdsaVerify(String publicKeyHex, String message, String sigB64) {
    try {
      final point = _curve.curve.decodePoint(_unhex(publicKeyHex.trim()));
      if (point == null) return false;
      final sig = _parseDer(base64Decode(sigB64));
      if (sig == null) return false;
      final v = Signer('SHA-256/ECDSA')..init(false, PublicKeyParameter<ECPublicKey>(ECPublicKey(point, _curve)));
      return v.verifySignature(_utf8(message), sig);
    } catch (_) {
      return false;
    }
  }

  // ---------------------------------------------------------------- helpers

  static BigInt _privFromMnemonic(String mnemonic) =>
      _big(Uint8List.fromList(crypto.sha256.convert(bip39.mnemonicToSeed(mnemonic)).bytes));

  static BigInt _randomScalar(Random rnd) {
    while (true) {
      final d = _big(_randomBytes(rnd, 32));
      if (d > BigInt.zero && d < _curve.n) return d;
    }
  }

  static Uint8List _pubOf(BigInt d) => (_curve.G * d)!.getEncoded(true);

  static ECPoint _point(String hex) {
    final p = _curve.curve.decodePoint(_unhex(hex));
    _check(p != null && !p.isInfinity, 'bad ECDH key');
    return p!;
  }

  static Uint8List _ecdh(BigInt d, ECPoint peer) {
    final s = (peer * d)!;
    _check(!s.isInfinity, 'bad ECDH key');
    return _bytes32(s.x!.toBigInteger()!);
  }

  static void _check(bool ok, String why) {
    if (!ok) throw CallCryptoError(why);
  }

  static int _ts(DateTime? now) => (now ?? DateTime.now()).toUtc().millisecondsSinceEpoch ~/ 1000;
  static String _norm(String pk) => pk.trim().toLowerCase();
  static Uint8List _utf8(String s) => Uint8List.fromList(utf8.encode(s));
  static String _sha(String s) => crypto.sha256.convert(utf8.encode(s)).toString();
  static Uint8List _shaBytes(String s) => Uint8List.fromList(crypto.sha256.convert(utf8.encode(s)).bytes);
  static Uint8List _randomBytes(Random rnd, int n) => Uint8List.fromList(List.generate(n, (_) => rnd.nextInt(256)));
  static void _wipe(Uint8List b) => b.fillRange(0, b.length, 0);
  static String _hex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  static Uint8List _unhex(String h) =>
      Uint8List.fromList([for (var i = 0; i + 1 < h.length; i += 2) int.parse(h.substring(i, i + 2), radix: 16)]);
  static BigInt _big(Uint8List b) => b.fold(BigInt.zero, (a, x) => (a << 8) | BigInt.from(x));
  static Uint8List _bytes32(BigInt v) {
    final out = Uint8List(32);
    for (var i = 31; i >= 0; i--) {
      out[i] = (v & BigInt.from(0xff)).toInt();
      v = v >> 8;
    }
    return out;
  }

  static Uint8List _der(BigInt r, BigInt s) {
    List<int> intBytes(BigInt v) {
      var b = _bytes32(v).toList();
      while (b.length > 1 && b[0] == 0) {
        b = b.sublist(1);
      }
      if (b[0] & 0x80 != 0) b = [0, ...b];
      return [0x02, b.length, ...b];
    }

    final body = [...intBytes(r), ...intBytes(s)];
    return Uint8List.fromList([0x30, body.length, ...body]);
  }

  static ECSignature? _parseDer(Uint8List d) {
    try {
      if (d[0] != 0x30) return null;
      var i = 2;
      if (d[i] != 0x02) return null;
      final rl = d[i + 1];
      final r = _big(Uint8List.fromList(d.sublist(i + 2, i + 2 + rl)));
      i = i + 2 + rl;
      if (d[i] != 0x02) return null;
      final sl = d[i + 1];
      final s = _big(Uint8List.fromList(d.sublist(i + 2, i + 2 + sl)));
      return ECSignature(r, s);
    } catch (_) {
      return null;
    }
  }
}

class CallCryptoError implements Exception {
  final String message;
  const CallCryptoError(this.message);
  @override
  String toString() => 'CallCryptoError: $message';
}

/// What the caller keeps between sending the offer and opening the answer.
class CallOfferSecrets {
  final String callId;
  final String offerBody;
  final Uint8List dk;
  BigInt ecdhPriv;
  CallOfferSecrets(this.callId, this.offerBody, this.dk, this.ecdhPriv);
  void forget() {
    dk.fillRange(0, dk.length, 0);
    ecdhPriv = BigInt.zero;
  }
}

class CallOffer {
  final String body;
  final String callId;
  final String media;
  final String sdp;
  final Uint8List ek;
  final ECPoint ecdh;
  const CallOffer(this.body, this.callId, this.media, this.sdp, this.ek, this.ecdh);
}

class CallAnswer {
  final String body;
  final String sdp;
  const CallAnswer(this.body, this.sdp);
}

/// This end's media keys: [send] encrypts what it sends, [receive] decrypts what it gets; [sas] is shown on screen.
class CallKeys {
  final Uint8List send;
  final Uint8List receive;
  final String sas;
  final Uint8List chain;
  const CallKeys(this.send, this.receive, this.sas, this.chain);
  void forget() {
    for (final b in [send, receive, chain]) {
      b.fillRange(0, b.length, 0);
    }
  }
}
