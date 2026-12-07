import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:deltanium_app/config/constants.dart';
import 'package:deltanium_app/services/app_logger.dart';
import 'package:deltanium_app/services/pq_key_directory.dart';
import 'package:deltanium_app/services/store_node_directory.dart';
import 'package:deltanium_app/services/wallet_service.dart';

/// A key's public profile as the chain has it.
class ChainProfile {
  final String publicKey;
  final String? name;
  final String? bio;
  final String? avatar;
  final String? birthDate;

  /// ML-KEM-1024 encapsulation key (base64), for wrapping content keys against quantum attacks. Null if never set.
  final String? kem;

  /// ML-DSA-87 public key (base64): once set, the key's requests need its ML-DSA signature too. Null if never set.
  final String? dsa;

  /// Q5: the key this one moved to by a KeyRotation (it signs nothing after), the key it took over, and the key
  /// that holds the account now (itself when it never rotated).
  final String? rotatedTo;
  final String? rotatedFrom;
  final String? currentKey;
  final bool hasProfile;
  final int followers;
  final int following;

  const ChainProfile({
    required this.publicKey,
    this.name,
    this.bio,
    this.avatar,
    this.birthDate,
    this.kem,
    this.dsa,
    this.rotatedTo,
    this.rotatedFrom,
    this.currentKey,
    this.hasProfile = false,
    this.followers = 0,
    this.following = 0,
  });

  factory ChainProfile.fromJson(Map<String, dynamic> j) => ChainProfile(
        publicKey: (j['publicKey'] ?? '') as String,
        name: j['name'] as String?,
        bio: j['bio'] as String?,
        avatar: j['avatar'] as String?,
        birthDate: j['birthDate'] as String?,
        kem: j['kem'] as String?,
        dsa: j['dsa'] as String?,
        rotatedTo: j['rotatedTo'] as String?,
        rotatedFrom: j['rotatedFrom'] as String?,
        currentKey: j['currentKey'] as String?,
        hasProfile: j['hasProfile'] == true,
        followers: (j['followers'] as num?)?.toInt() ?? 0,
        following: (j['following'] as num?)?.toInt() ?? 0,
      );
}

/// Who follows whom, as the chain has it.
class ChainFollow {
  final String publicKey;
  final String? name;
  final int since;
  const ChainFollow(this.publicKey, this.name, this.since);
}

/// Profiles and follows live on chain, not at Central: there is no registration. A key that signs is a user.
///
/// Reads go to a Blocker (`/api/social/...`); every Blocker has the same index, built from the chain.
/// Writes are the key's own signed `POST /api/tx/submit` (ProfileUpdate, Follow, Unfollow): Central charges the
/// tx fee and forwards the signed request to every Blocker. What a profile says is public and permanent.
class SocialService {
  static List<String>? _blockers;
  static DateTime? _blockersAt;

  static Future<List<String>> _blockerEndpoints() async {
    if (_blockers != null && _blockersAt != null && DateTime.now().difference(_blockersAt!) < const Duration(minutes: 5)) {
      return _blockers!;
    }
    try {
      final resp = await http.get(Uri.parse('${AppConstants.apiBaseUrl}/blockcreatornode/list')).timeout(const Duration(seconds: 15));
      if (resp.statusCode == 200) {
        final list = jsonDecode(resp.body) as List<dynamic>;
        _blockers = list
            .map((item) => StoreNodeDirectory.normalizeNode(Map<String, dynamic>.from(item as Map))['endpoint'] as String)
            .where(StoreNodeDirectory.isUsableEndpoint)
            .toList()
          ..shuffle(Random());
        _blockersAt = DateTime.now();
      }
    } catch (e) {
      AppLogger.log('SocialService: Blocker list error: $e');
    }
    return _blockers ?? const [];
  }

  /// GET from the first Blocker that answers.
  static Future<dynamic> _get(String path) async {
    for (final b in await _blockerEndpoints()) {
      try {
        final resp = await http.get(Uri.parse('$b$path')).timeout(const Duration(seconds: 15));
        if (resp.statusCode == 200) return jsonDecode(resp.body);
      } catch (e) {
        AppLogger.log('SocialService: $b$path failed: $e');
      }
    }
    return null;
  }

  static String _k(String pk) => Uri.encodeComponent(pk.trim());

  static Future<ChainProfile?> profile(String publicKey) async {
    final j = await _get('/api/social/profile/${_k(publicKey)}');
    return j is Map<String, dynamic> ? ChainProfile.fromJson(j) : null;
  }

  static List<ChainFollow> _follows(dynamic j) => j is List
      ? j
          .whereType<Map>()
          .map((m) => ChainFollow((m['publicKey'] ?? '') as String, m['name'] as String?, (m['since'] as num?)?.toInt() ?? 0))
          .toList()
      : const [];

  /// Followers of [publicKey], newest first; only those who followed after [sinceTimestamp] (unix seconds) if given.
  static Future<List<ChainFollow>> followers(String publicKey, {int sinceTimestamp = 0}) async =>
      _follows(await _get('/api/social/followers/${_k(publicKey)}${sinceTimestamp > 0 ? '?sinceTimestamp=$sinceTimestamp' : ''}'));

  static Future<List<ChainFollow>> following(String publicKey) async =>
      _follows(await _get('/api/social/following/${_k(publicKey)}'));

  static Future<bool> follows(String follower, String target) async {
    final j = await _get('/api/social/follows/${_k(follower)}/${_k(target)}');
    return j is Map && j['follows'] == true;
  }

  static Future<List<ChainProfile>> search(String query, {int limit = 20}) async {
    final j = await _get('/api/social/search?q=${Uri.encodeQueryComponent(query)}&limit=$limit');
    return j is List ? j.whereType<Map<String, dynamic>>().map(ChainProfile.fromJson).toList() : const [];
  }

  static Future<List<ChainProfile>> recent({int limit = 20}) async {
    final j = await _get('/api/social/recent?limit=$limit');
    return j is List ? j.whereType<Map<String, dynamic>>().map(ChainProfile.fromJson).toList() : const [];
  }

  static String _id() {
    final r = Random.secure();
    return List.generate(16, (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
  }

  static Future<WalletResult> _submit(String type, {String? to, Map<String, dynamic>? data, Map<String, String>? headers}) async {
    final me = await WalletService.myPublicKey();
    if (me == null) return const WalletResult(false, 401, null, 'Not signed in');
    final fee = await WalletService.txFee();
    return WalletService.submitNetworkTx({
      'id': _id(),
      'type': type,
      'from': me,
      if (to != null) 'to': to.trim(),
      'fee': fee == fee.roundToDouble() ? fee.toInt() : fee,
      if (data != null) 'data': data,
    }, extraHeaders: headers);
  }

  /// Sets the signed-in key's public profile on chain (costs the tx fee; free once when moving an old profile).
  /// Empty fields are left out. [birthDate] is yyyy-MM-dd and becomes public. The key's ML-KEM-1024 public key
  /// (derived from its phrase) always goes along as `kem`, so others can wrap content keys for it against quantum attacks,
  /// and its ML-DSA-87 public key as `dsa` (the request carries the ML-DSA signature that proves it holds that key).
  /// [bindWork] is the proof of work for a free first binding (PqKeyDirectory.bindWork), sent as X-PQ-Bind-Work.
  static Future<WalletResult> setProfile({String? name, String? bio, String? avatar, String? birthDate, String? bindWork}) async {
    String? t(String? s) => (s == null || s.trim().isEmpty) ? null : s.trim();
    final kem = await PqKeyDirectory.myKem();
    final dsa = await PqKeyDirectory.myDsa();
    return _submit('ProfileUpdate', data: {
      'profile': {
        if (t(name) != null) 'name': t(name),
        if (t(bio) != null) 'bio': t(bio),
        if (t(avatar) != null) 'avatar': t(avatar),
        if (t(birthDate) != null) 'birthDate': t(birthDate),
        if (kem != null) 'kem': kem,
        if (dsa != null) 'dsa': dsa,
      }
    }, headers: bindWork == null ? null : {'X-PQ-Bind-Work': bindWork});
  }

  static Future<WalletResult> follow(String publicKey) => _submit('Follow', to: publicKey);

  static Future<WalletResult> unfollow(String publicKey) => _submit('Unfollow', to: publicKey);
}
