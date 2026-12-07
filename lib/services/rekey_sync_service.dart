import 'package:deltanium_app/services/pq_dsa.dart';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:math' as math;
import 'package:http/http.dart' as http;
import 'package:deltanium_app/config/constants.dart';
import 'package:deltanium_app/services/app_logger.dart';
import 'package:deltanium_app/services/crypto_service.dart';
import 'package:deltanium_app/services/pq_group_keys.dart';
import 'package:deltanium_app/services/social_service.dart';
import 'package:deltanium_app/services/wallet_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:crypto/crypto.dart';

/// Grants followers (and subscribers) the author's monthly group keys over ML-KEM (Q3, see PqGroupKeys). Central keeps
/// the grants in its rekey table; the author's device makes them.
class RekeySyncService {
  static const String _lastSyncKey = 'pre_rekey_last_sync_timestamp';
  
  /// Check for new followers and generate rekeys for them
  /// Should be called periodically (e.g., when app starts, or in background)
  static Future<void> syncFollowersAndGenerateRekeys({
    required String mnemonic,
    required String userPublicKey,
  }) async {
    try {
      AppLogger.log('🔄 REKEY_SYNC: Starting follower sync...');

      // Monthly rotation: everyone who follows now gets this month's group key (people who left do not).
      await generateRekeysForTag(mnemonic: mnemonic, userPublicKey: userPublicKey, policyTag: PqGroupKeys.followersTag());

      // 1. Get last sync timestamp
      final prefs = await SharedPreferences.getInstance();
      final lastSync = prefs.getInt(_lastSyncKey) ?? 0;
      
      AppLogger.log('🔄 REKEY_SYNC: Last sync timestamp: $lastSync');
      
      // 2. Fetch new followers from Central API
      final newFollowers = await _fetchNewFollowers(userPublicKey, mnemonic, lastSync);
      
      if (newFollowers.isEmpty) {
        AppLogger.log('✅ REKEY_SYNC: No new followers to process');
        return;
      }
      
      AppLogger.log('📋 REKEY_SYNC: Found ${newFollowers.length} new followers');
      
      // 3. A new follower gets the group keys of the last 12 months (recent posts).
      final tags = PqGroupKeys.recentFollowersTags();

      // 4. Generate rekeys for each new follower and tag
      final rekeys = <Map<String, String>>[];

      for (final follower in newFollowers) {
        final followerPubKey = follower['followerPubKey'] as String;
        for (final policyTag in tags) {
        try {
          AppLogger.log('🔑 REKEY_SYNC: Generating rekey for follower: ${followerPubKey.substring(0, 10)}...');
          
          // Generate rk(A→B) using PRE FFI
          final rkBytes = await _generateRekey(
            mnemonic: mnemonic,
            followerPubKey: followerPubKey,
            policyTag: policyTag,
          );
          
          if (rkBytes != null) {
            rekeys.add({
              'followerPubKey': followerPubKey,
              'tag': policyTag,
              'rk': base64.encode(rkBytes),
              'scope': 'tag',
            });
            
            AppLogger.log('✅ REKEY_SYNC: Generated rekey for ${followerPubKey.substring(0, 10)}...');
          } else {
            AppLogger.log('❌ REKEY_SYNC: Failed to generate rekey for ${followerPubKey.substring(0, 10)}...');
          }
        } catch (e) {
          AppLogger.log('❌ REKEY_SYNC: Error generating rekey for $followerPubKey ($policyTag): $e');
        }
        }
      }
      
      if (rekeys.isEmpty) {
        AppLogger.log('❌ REKEY_SYNC: No rekeys generated successfully');
        return;
      }
      
      // 5. Upload rekeys to Central API (batch)
      final uploaded = await _uploadRekeysBatch(
        userPublicKey: userPublicKey,
        mnemonic: mnemonic,
        rekeys: rekeys,
      );
      
      if (uploaded) {
        // 6. Update last sync timestamp
        final now = (DateTime.now().millisecondsSinceEpoch / 1000).floor();
        await prefs.setInt(_lastSyncKey, now);
        
        AppLogger.log('✅ REKEY_SYNC: Successfully synced ${rekeys.length} rekeys');
      } else {
        AppLogger.log('❌ REKEY_SYNC: Failed to upload rekeys');
      }
    } catch (e) {
      AppLogger.log('❌ REKEY_SYNC: Error during sync: $e');
    }
  }
  
  /// TOKENOMICS_V2 §9: give every paying subscriber of the current month (and the author)
  /// a rekey for `subscribers:YYYY-MM`. Remembers who already got one this epoch.
  static Future<void> syncSubscriberRekeys({
    required String mnemonic,
    required String userPublicKey,
  }) async {
    try {
      final tag = PqGroupKeys.subscribersTag(); // a key per month, so a past month's subscriber cannot read later posts
      final prefs = await SharedPreferences.getInstance();
      final doneKey = 'pre_rekey_subscribers_done_$tag';
      final done = (prefs.getStringList(doneKey) ?? const <String>[]).toSet();
      final subscribers = await WalletService.getSubscribers();
      final targets = {userPublicKey, ...subscribers}.where((pk) => !done.contains(pk)).toList();
      if (targets.isEmpty) return;

      final rekeys = <Map<String, String>>[];
      for (final pk in targets) {
        final rk = await _generateRekey(mnemonic: mnemonic, followerPubKey: pk, policyTag: tag);
        if (rk != null) {
          rekeys.add({'followerPubKey': pk, 'tag': tag, 'rk': base64.encode(rk), 'scope': 'tag'});
        }
      }
      if (rekeys.isEmpty) return;
      final uploaded = await _uploadRekeysBatch(
        userPublicKey: userPublicKey,
        mnemonic: mnemonic,
        rekeys: rekeys,
      );
      if (uploaded) {
        done.addAll(rekeys.map((r) => r['followerPubKey']!));
        await prefs.setStringList(doneKey, done.toList());
        AppLogger.log('✅ REKEY_SYNC: ${rekeys.length} subscriber rekeys for $tag');
      }
    } catch (e) {
      AppLogger.log('❌ REKEY_SYNC: subscriber sync error: $e');
    }
  }

  /// Generate a single rekey for a follower
  /// Returns rk(A→B) bytes
  static Future<Uint8List?> _generateRekey({
    required String mnemonic,
    required String followerPubKey,
    required String policyTag,
  }) async {
    try {
      // The month's group key wrapped for the follower's ML-KEM key; null when they have none yet (they stay
      // "missing" and are granted once they publish it).
      if (!PqGroupKeys.isV3Tag(policyTag)) return null;
      final grant = await PqGroupKeys.grantFor(mnemonic, policyTag, followerPubKey);
      return grant == null ? null : base64.decode(grant);
    } catch (e) {
      AppLogger.log('❌ REKEY_GEN: Error generating grant: $e');
      return null;
    }
  }

  /// Grants [policyTag]'s group key to [followers] (and the author) right away, e.g. after a new post.
  /// Returns who got one.
  static Future<Map<String, bool>> grantTag({
    required String mnemonic,
    required String userPublicKey,
    required List<String> followers,
    required String policyTag,
  }) async {
    final results = <String, bool>{};
    final grants = <Map<String, String>>[];
    for (final pk in <String>{...followers, userPublicKey}) {
      final g = await _generateRekey(mnemonic: mnemonic, followerPubKey: pk, policyTag: policyTag);
      results[pk] = g != null;
      if (g != null) grants.add({'followerPubKey': pk, 'tag': policyTag, 'rk': base64.encode(g), 'scope': 'tag'});
    }
    if (grants.isEmpty) return results;
    if (!await _uploadRekeysBatch(userPublicKey: userPublicKey, mnemonic: mnemonic, rekeys: grants)) {
      return {for (final k in results.keys) k: false};
    }
    return results;
  }
  
  
  /// New followers since [sinceTimestamp] (unix seconds): from the chain (Follow txs), plus those Central's old
  /// follows table still has for users who have not moved their follows on chain yet.
  static Future<List<Map<String, dynamic>>> _fetchNewFollowers(
    String userPublicKey,
    String mnemonic,
    int sinceTimestamp,
  ) async {
    final seen = <String>{};
    final out = <Map<String, dynamic>>[];
    for (final f in await SocialService.followers(userPublicKey, sinceTimestamp: sinceTimestamp)) {
      if (seen.add(f.publicKey.toLowerCase())) out.add({'followerPubKey': f.publicKey});
    }
    try {
      final legacy = await WalletService.signedGet(
          '/api/user/new-followers${sinceTimestamp > 0 ? '?sinceTimestamp=$sinceTimestamp' : ''}');
      for (final f in (legacy.map?['followers'] as List?) ?? const []) {
        final pk = (f is Map ? f['followerPubKey'] : null)?.toString() ?? '';
        if (pk.isNotEmpty && seen.add(pk.toLowerCase())) out.add({'followerPubKey': pk});
      }
    } catch (e) {
      AppLogger.log('FETCH_FOLLOWERS: old follows table not read: $e');
    }
    return out;
  }

  /// Upload rekeys batch to Central API
  static Future<bool> _uploadRekeysBatch({
    required String userPublicKey,
    required String mnemonic,
    required List<Map<String, String>> rekeys,
  }) async {
    try {
      final timestamp = (DateTime.now().millisecondsSinceEpoch / 1000).floor().toString();
      final method = 'POST';
      final path = '/api/policy/upload-rekeys-batch';
      
      final bodyJson = json.encode({
        'rekeys': rekeys,
      });
      
      AppLogger.log('📤 UPLOAD_REKEYS: Body to send (${bodyJson.length} chars): ${bodyJson.substring(0, math.min(200, bodyJson.length))}...');
      
      // Calculate SHA256 hash of body (hex format)
      final bodyBytes = utf8.encode(bodyJson);
      final bodyHashBytes = sha256.convert(bodyBytes).bytes;
      final bodyHash = bodyHashBytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
      
      AppLogger.log('📤 UPLOAD_REKEYS: Body hash: $bodyHash');
      
      final dataToSign = '$method$path$timestamp$bodyHash';
      final signature = await CryptoService.sign(dataToSign, mnemonic);
      
      AppLogger.log('📤 UPLOAD_REKEYS: Sending POST to ${AppConstants.apiBaseUrl}/policy/upload-rekeys-batch');
      
      final response = await http.post(
        Uri.parse('${AppConstants.apiBaseUrl}/policy/upload-rekeys-batch'),
        headers: {
          'Content-Type': 'application/json',
          'X-User-PubKey': CryptoService.normalizePublicKey(userPublicKey),
          'X-Timestamp': timestamp,
          'X-Signature': signature,
          ...PqDsa.header(method, dataToSign, mnemonic),
        },
        body: bodyJson,
      );
      
      if (response.statusCode == 200) {
        final data = json.decode(response.body) as Map<String, dynamic>;
        final count = data['count'] as int? ?? 0;
        AppLogger.log('✅ UPLOAD_REKEYS: Successfully uploaded $count rekeys');
        return true;
      } else {
        AppLogger.log('❌ UPLOAD_REKEYS: API returned ${response.statusCode}: ${response.body}');
        return false;
      }
    } catch (e) {
      AppLogger.log('❌ UPLOAD_REKEYS: Error uploading rekeys: $e');
      return false;
    }
  }
  
  /// Followers (on chain, plus Central's old table) who have no rekey yet for [tag].
  static Future<List<String>> getFollowersWithoutRekey({
    required String userPublicKey,
    required String mnemonic,
    required String tag,
  }) async {
    try {
      final followers = (await SocialService.followers(userPublicKey)).map((f) => f.publicKey).toList();
      final r = await WalletService.signedPost('/api/policy/missing-rekeys', {'tag': tag, 'followers': followers});
      if (!r.ok) {
        AppLogger.log('FOLLOWERS_WITHOUT_REKEY: ${r.status} ${r.data}');
        return [];
      }
      return ((r.map?['followers'] as List?) ?? const []).map((f) => f.toString()).toList();
    } catch (e) {
      AppLogger.log('FOLLOWERS_WITHOUT_REKEY: Error: $e');
      return [];
    }
  }

  /// Generate and upload rekeys for all existing followers for a new tag
  /// Used when creating a post with a new policy tag
  static Future<void> generateRekeysForTag({
    required String mnemonic,
    required String userPublicKey,
    required String policyTag,
  }) async {
    try {
      AppLogger.log('🔄 REKEY_TAG: Generating rekeys for tag: $policyTag');
      
      // Get followers who don't have rekeys for this tag
      final followers = await getFollowersWithoutRekey(
        userPublicKey: userPublicKey,
        mnemonic: mnemonic,
        tag: policyTag,
      );
      
      if (followers.isEmpty) {
        AppLogger.log('✅ REKEY_TAG: All followers already have rekeys for $policyTag');
        return;
      }
      
      AppLogger.log('📋 REKEY_TAG: Generating rekeys for ${followers.length} followers');
      
      // Generate rekeys
      final rekeys = <Map<String, String>>[];
      
      for (final followerPubKey in followers) {
        try {
          final rkBytes = await _generateRekey(
            mnemonic: mnemonic,
            followerPubKey: followerPubKey,
            policyTag: policyTag,
          );
          
          if (rkBytes != null) {
            rekeys.add({
              'followerPubKey': followerPubKey,
              'tag': policyTag,
              'rk': base64.encode(rkBytes),
              'scope': 'tag',
            });
          }
        } catch (e) {
          AppLogger.log('❌ REKEY_TAG: Error for $followerPubKey: $e');
        }
      }
      
      if (rekeys.isEmpty) {
        AppLogger.log('❌ REKEY_TAG: No rekeys generated');
        return;
      }
      
      // Upload batch
      await _uploadRekeysBatch(
        userPublicKey: userPublicKey,
        mnemonic: mnemonic,
        rekeys: rekeys,
      );
      
      AppLogger.log('✅ REKEY_TAG: Completed rekey generation for $policyTag');
    } catch (e) {
      AppLogger.log('❌ REKEY_TAG: Error: $e');
    }
  }
}

