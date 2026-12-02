import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:deltanium_app/config/constants.dart';
import 'package:deltanium_app/models/user_profile.dart';
import 'package:deltanium_app/services/app_logger.dart';
import 'package:deltanium_app/services/crypto_service.dart';
import 'package:deltanium_app/services/social_service.dart';
import 'package:deltanium_app/services/wallet_service.dart';

/// Profiles are on chain (ProfileUpdate txs the key signs), read from the Blockers. There is no registration:
/// every key has a profile to show, empty until it sets one.
class UserService {
  /// The profile of [publicKey]: on chain, or, for a user who has not moved it yet, the public part of the one
  /// Central used to keep. Never null: a key without a profile gets an empty one.
  Future<UserProfile?> getUserProfile(String publicKey, {String? ownerMnemonic}) async {
    final chain = await SocialService.profile(publicKey);
    if (chain != null && chain.hasProfile) {
      return UserProfile(
        publicKey: publicKey,
        fullName: chain.name,
        bio: chain.bio,
        avatarUrl: chain.avatar,
        dateOfBirth: chain.birthDate,
      );
    }
    final legacy = await legacyProfile(publicKey);
    if (legacy != null) return legacy;
    // No profile anywhere yet: show the name the user gave when creating the key on this device, if any.
    return UserProfile(publicKey: publicKey, fullName: await _localName(publicKey));
  }

  static Future<String?> _localName(String publicKey) async {
    try {
      final pk = CryptoService.normalizePublicKey(publicKey).toLowerCase();
      for (final u in await CryptoService.getSavedUsers()) {
        if ((u['pubkey'] ?? '').toString().toLowerCase() == pk) {
          final n = (u['name'] ?? '').toString().trim();
          return n.isEmpty ? null : n;
        }
      }
    } catch (_) {}
    return null;
  }

  /// The public profile Central kept before profiles moved on chain (null when there is none).
  Future<UserProfile?> legacyProfile(String publicKey) async {
    try {
      final response = await http
          .get(Uri.parse('${AppConstants.apiBaseUrl}/user/profile/$publicKey'), headers: {'Content-Type': 'application/json'})
          .timeout(const Duration(seconds: 15));
      if (response.statusCode != 200) return null;
      final data = json.decode(response.body) as Map<String, dynamic>;
      // Only what is public; nothing private (e-mail) is kept any more.
      return UserProfile(
        publicKey: publicKey,
        fullName: data['fullName'] as String?,
        bio: data['bio'] as String?,
        avatarUrl: data['avatarUrl'] as String?,
      );
    } catch (e) {
      AppLogger.log('Legacy profile lookup failed: $e');
      return null;
    }
  }

  /// Sets the signed-in key's profile on chain. Costs the network tx fee (free once for moving an old profile).
  /// Everything here becomes public and permanent, the birth date included.
  Future<UserProfile> updateProfile({
    required String publicKey,
    required String fullName,
    DateTime? dateOfBirth,
    String bio = '',
    String avatarUrl = '',
  }) async {
    final dob = dateOfBirth == null
        ? null
        : '${dateOfBirth.year.toString().padLeft(4, '0')}-'
            '${dateOfBirth.month.toString().padLeft(2, '0')}-'
            '${dateOfBirth.day.toString().padLeft(2, '0')}';
    final WalletResult r = await SocialService.setProfile(name: fullName, bio: bio, avatar: avatarUrl, birthDate: dob);
    if (!r.ok) {
      final err = r.map?['error'] ?? r.error ?? r.data;
      throw Exception(err?.toString() ?? 'Update failed (${r.status})');
    }
    return UserProfile(
      publicKey: CryptoService.normalizePublicKey(publicKey),
      fullName: fullName.trim().isEmpty ? null : fullName.trim(),
      bio: bio.trim().isEmpty ? null : bio.trim(),
      avatarUrl: avatarUrl.trim().isEmpty ? null : avatarUrl.trim(),
      dateOfBirth: dob,
    );
  }
}
