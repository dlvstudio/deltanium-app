import 'package:deltanium_app/models/user_discovery.dart';
import 'package:deltanium_app/services/app_logger.dart';
import 'package:deltanium_app/services/social_service.dart';
import 'package:deltanium_app/services/wallet_service.dart';

/// Finding people and following them. Profiles and follows are on chain (read from the Blockers); following and
/// unfollowing are the user's own signed txs (each costs the network tx fee).
class UserDiscoveryService {
  Future<Set<String>> _myFollowing() async {
    final me = await WalletService.myPublicKey();
    if (me == null) return {};
    return (await SocialService.following(me)).map((f) => f.publicKey.toLowerCase()).toSet();
  }

  Future<List<DiscoveredUser>> _toUsers(List<ChainProfile> profiles) async {
    final me = (await WalletService.myPublicKey())?.toLowerCase();
    final following = await _myFollowing();
    return profiles
        .where((p) => p.publicKey.toLowerCase() != me)
        .map((p) => DiscoveredUser(
              publicKey: p.publicKey,
              displayName: p.name,
              bio: p.bio,
              avatarUrl: p.avatar,
              joinDate: DateTime.now(),
              followersCount: p.followers,
              followingCount: p.following,
              isFollowing: following.contains(p.publicKey.toLowerCase()),
            ))
        .toList();
  }

  /// People whose name contains [query] (accents ignored), or whose key starts with it.
  Future<List<DiscoveredUser>> searchUsers(String query) async {
    if (query.trim().isEmpty) return [];
    return _toUsers(await SocialService.search(query.trim()));
  }

  /// Newest profiles on chain.
  Future<List<DiscoveredUser>> getRecentUsers() async => _toUsers(await SocialService.recent(limit: 10));

  /// People the signed-in key follows.
  Future<List<DiscoveredUser>> getFollowingUsers() async {
    final me = await WalletService.myPublicKey();
    if (me == null) return [];
    final follows = await SocialService.following(me);
    final users = <DiscoveredUser>[];
    for (final f in follows.take(50)) {
      final p = await SocialService.profile(f.publicKey);
      users.add(DiscoveredUser(
        publicKey: f.publicKey,
        displayName: p?.name ?? f.name,
        bio: p?.bio,
        avatarUrl: p?.avatar,
        joinDate: DateTime.fromMillisecondsSinceEpoch(f.since * 1000),
        followersCount: p?.followers ?? 0,
        followingCount: p?.following ?? 0,
        isFollowing: true,
      ));
    }
    return users;
  }

  /// Follow on chain (signed by the user; costs the network tx fee). Throws with the reason when refused.
  Future<bool> followUser(String publicKey) async {
    final r = await SocialService.follow(publicKey);
    if (!r.ok) {
      AppLogger.log('Follow failed: ${r.status} ${r.data}');
      throw Exception(r.map?['error'] ?? r.error ?? 'Follow failed (${r.status})');
    }
    return true;
  }

  /// Unfollow on chain; the author's rekeys for this user are revoked at once.
  Future<bool> unfollowUser(String publicKey) async {
    final r = await SocialService.unfollow(publicKey);
    if (!r.ok) {
      AppLogger.log('Unfollow failed: ${r.status} ${r.data}');
      throw Exception(r.map?['error'] ?? r.error ?? 'Unfollow failed (${r.status})');
    }
    return true;
  }
}
