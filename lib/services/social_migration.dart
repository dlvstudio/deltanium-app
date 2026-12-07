import 'package:shared_preferences/shared_preferences.dart';
import 'package:deltanium_app/services/app_logger.dart';
import 'package:deltanium_app/services/pq_key_directory.dart';
import 'package:deltanium_app/services/social_service.dart';
import 'package:deltanium_app/services/user_service.dart';
import 'package:deltanium_app/services/wallet_service.dart';

/// Moves what Central used to keep about a user onto the chain, signed by the user's own key: the public profile
/// (name, bio, avatar; never the old e-mail or birth date) and the people they followed. Central charges no fee
/// for this, once. Runs in the background after sign-in until it has gone through, then never again for that key.
///
/// It also makes sure the key has published its ML-KEM and ML-DSA keys ([PqKeyDirectory.ensurePublished]) before
/// anything else it signs: the network needs a bound ML-DSA key first. A new account binds here on its first sign-in.
class SocialMigration {
  static final Set<String> _running = {};

  static String _doneKey(String pk) => 'social_migrated_${pk.toLowerCase()}';

  static Future<void> run({required String mnemonic, required String publicKey}) async {
    final pk = publicKey.trim();
    if (pk.isEmpty || !_running.add(pk)) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(_doneKey(pk)) == true) {
        await PqKeyDirectory.ensurePublished();
        return;
      }
      var allDone = true;

      // 1. Profile: only if the chain has none yet and Central had one.
      final chain = await SocialService.profile(pk);
      if (chain == null) return; // no Blocker answered; try next time
      if (!chain.hasProfile) {
        final old = await UserService().legacyProfile(pk);
        if (old != null && (old.fullName ?? '').trim().isNotEmpty) {
          final r = await SocialService.setProfile(name: old.fullName, bio: old.bio, avatar: old.avatarUrl);
          AppLogger.log('SocialMigration: profile -> ${r.status} ${r.error ?? ''}');
          allDone &= r.ok;
        }
      }

      // 2. The ML-KEM and ML-DSA keys (step 1 already sent them if it moved a profile); needed before any follow.
      allDone &= await PqKeyDirectory.ensurePublished();

      // 3. Follows Central kept that are not on chain yet.
      final old = await WalletService.signedGet('/api/user/following?limit=1000');
      if (old.ok) {
        final users = (old.map?['users'] as List?) ?? const [];
        final onChain = (await SocialService.following(pk)).map((f) => f.publicKey.toLowerCase()).toSet();
        for (final u in users.whereType<Map>()) {
          final target = (u['publicKey'] ?? '').toString().trim();
          if (target.isEmpty || onChain.contains(target.toLowerCase())) continue;
          final r = await SocialService.follow(target);
          AppLogger.log('SocialMigration: follow ${target.substring(0, 12)}… -> ${r.status} ${r.error ?? ''}');
          allDone &= r.ok;
        }
      } else if (old.status != 404) {
        allDone = false;
      }

      if (allDone) await prefs.setBool(_doneKey(pk), true);
    } catch (e) {
      AppLogger.log('SocialMigration error: $e');
    } finally {
      _running.remove(pk);
    }
  }
}
