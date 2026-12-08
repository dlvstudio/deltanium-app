// Live testnet checks of the social and money flows through the app's own services, with the fixed QA identities
// (QA_IDENTITIES file, see qa_identities.dart; set up with qa_setup_test.dart and topped up with test D):
// public post, subscribers-only post, like, comment, tip and chat. Every request that changes something carries the
// ML-DSA signature, so these also check that the network accepts the app's post-quantum signatures end to end.
// Runs only with LIVE_TESTNET=1 and DELTANIUM_NATIVE_CRYPTO=1; build with
//   --dart-define=NETWORK_ID=deltanium-test --dart-define=CENTRAL_API_BASE=https://testnet-api.deltanium.com/api
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:deltanium_app/config/constants.dart';
import 'package:deltanium_app/config/network.dart';
import 'package:deltanium_app/features/create_post/post_publisher.dart';
import 'package:deltanium_app/services/attachment_downloader.dart';
import 'package:deltanium_app/services/auth_service.dart';
import 'package:deltanium_app/services/chat_service.dart';
import 'package:deltanium_app/services/comment_service.dart';
import 'package:deltanium_app/services/file_crypto_service.dart';
import 'package:deltanium_app/services/following_feed_service.dart';
import 'package:deltanium_app/services/pq_group_keys.dart';
import 'package:deltanium_app/services/reaction_service.dart';
import 'package:deltanium_app/services/registration_service.dart';
import 'package:deltanium_app/services/social_service.dart';
import 'package:deltanium_app/services/wallet_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'qa_identities.dart';

void main() {
  final enabled = Platform.environment['LIVE_TESTNET'] == '1' &&
      Platform.environment['DELTANIUM_NATIVE_CRYPTO'] == '1' &&
      qaIdentity('A') != null;
  final run = DateTime.now().toUtc().millisecondsSinceEpoch.toRadixString(36);
  late RegisteredIdentity a, b, c;
  PostPublishResult? publicPost;

  Future<void> actAs(RegisteredIdentity who) =>
      AuthService().setCurrentUser({'email': 'qa@example.test', 'mnemonic': who.mnemonic, 'publicKey': who.publicKey});

  Future<double> balanceOf(RegisteredIdentity who) async {
    await actAs(who);
    final v = await WalletService.getBalance();
    expect(v, isNotNull, reason: 'balance of ${who.publicKey.substring(0, 10)}');
    return v!;
  }

  Future<Map<String, dynamic>?> chainTx(bool Function(Map<String, dynamic>) match) async {
    for (var i = 0; i < 20; i++) {
      final r = await http.get(Uri.parse('${AppConstants.apiBaseUrl}/explorer/txs?limit=50&includePending=true'));
      final items = ((json.decode(r.body) as Map)['items'] as List).cast<Map<String, dynamic>>();
      final t = items.where(match).firstOrNull;
      if (t != null) {
        return json.decode((await http.get(Uri.parse('${AppConstants.apiBaseUrl}/explorer/txs/${t['id']}'))).body)
            as Map<String, dynamic>;
      }
      await Future<void>.delayed(const Duration(seconds: 3));
    }
    return null;
  }

  setUpAll(() async {
    if (!enabled) return;
    expect(Network.name, 'deltanium-test');
    SharedPreferences.setMockInitialValues({});
    a = qaIdentity('A')!;
    b = qaIdentity('B')!;
    c = qaIdentity('C')!;
    for (final who in [a, b, c]) {
      final p = await SocialService.profile(who.publicKey);
      expect(p?.dsa, isNotNull, reason: '${who.publicKey.substring(0, 10)} has bound ML-DSA (run qa_setup_test first)');
    }
  });

  test('a public post: a stranger reads it', () async {
    await actAs(a);
    final text = 'QA live public post $run';
    publicPost = await PostPublisher(publicKey: a.publicKey, mnemonic: a.mnemonic, confirmStorage: (_) async => true)
        .publish(PostPublishRequest(text: text, shareType: 'public', encryptedType: 'public', recipients: [a.publicKey]));
    final p = publicPost!;
    await actAs(c);
    final r = await AttachmentDownloader.download(
        {'fileId': p.fileId, 'nodeEndpoint': p.primaryNode['httpsEndpoint'], 'userPublicKey': c.publicKey, 'userMnemonic': c.mnemonic});
    expect(r['success'], isTrue, reason: '${r['error']}');
    expect(utf8.decode(r['imageData'] as Uint8List, allowMalformed: true), contains(text));
  }, skip: !enabled, timeout: const Timeout(Duration(minutes: 4)));

  test('like and comment on the public post: the author sees both', () async {
    final p = publicPost;
    expect(p, isNotNull, reason: 'needs the public post');
    final node = p!.primaryNode['httpsEndpoint'] as String;
    await actAs(b);
    final liked = await ReactionService.sendReaction(
      postFileId: p.fileId,
      nodeEndpoint: node,
      reactionKind: 'like',
      userPublicKey: b.publicKey,
      userMnemonic: b.mnemonic,
      postOwnerPublicKey: a.publicKey,
      postEncryptedType: 'public',
      reconfirmCharge: (_) async => true,
    );
    expect(liked, isTrue, reason: 'B likes A\'s post');
    final commented = await CommentService.sendComment(
      postFileId: p.fileId,
      nodeEndpoint: node,
      commentText: 'QA live comment $run',
      userPublicKey: b.publicKey,
      userMnemonic: b.mnemonic,
      postOwnerPublicKey: a.publicKey,
      reconfirmCharge: (_) async => true,
    );
    expect(commented, isTrue, reason: 'B comments on A\'s post');

    await actAs(a);
    final reactions = await ReactionService.getReactions(
        postFileId: p.fileId, nodeEndpoint: node, userPublicKey: a.publicKey, userMnemonic: a.mnemonic);
    expect(json.encode(reactions), contains('like'), reason: 'reactions: ${json.encode(reactions)}');
    final comments = await CommentService.getComments(
        postFileId: p.fileId, nodeEndpoint: node, userPublicKey: a.publicKey, userMnemonic: a.mnemonic);
    expect(comments, isNotNull);
    expect(json.encode(comments).toLowerCase(), contains(b.publicKey.toLowerCase()), reason: 'B\'s comment is listed');
  }, skip: !enabled, timeout: const Timeout(Duration(minutes: 5)));

  test('a tip: the author receives 90%, the tip is on chain with an ML-DSA signature', () async {
    final before = await balanceOf(a);
    await actAs(b);
    final r = await WalletService.tip(a.publicKey, 100, postId: publicPost?.fileId);
    expect(r.ok, isTrue, reason: 'tip: ${r.status} ${r.error}');
    final after = await balanceOf(a);
    expect(after - before, closeTo(90, 0.0001), reason: 'A got 90 of 100 D');
    final tx = await chainTx((t) => t['type'] == 'Donate' && t['from'] == b.publicKey && t['to'] == a.publicKey);
    expect(tx, isNotNull, reason: 'Donate tx on chain');
    expect((((tx!['data'] as Map)['auth'] as Map)['pqSignature'] as String).length, greaterThan(6000));
  }, skip: !enabled, timeout: const Timeout(Duration(minutes: 4)));

  test('a subscribers-only post: a paying subscriber reads it, a non-subscriber cannot', () async {
    await actAs(a);
    final plan = await WalletService.setPlan(500);
    expect(plan.ok, isTrue, reason: 'plan: ${plan.status} ${plan.error}');

    await actAs(b);
    if (!await WalletService.isSubscribed(a.publicKey)) {
      final s = await WalletService.subscribe(a.publicKey, amount: 500);
      expect(s.ok, isTrue, reason: 'subscribe: ${s.status} ${s.error}');
    }
    expect(await WalletService.isSubscribed(a.publicKey), isTrue);
    if (!await SocialService.follows(b.publicKey, a.publicKey)) {
      final f = await SocialService.follow(a.publicKey);
      expect(f.ok, isTrue, reason: 'follow: ${f.status} ${f.error}');
    }

    await actAs(a);
    final tag = PqGroupKeys.subscribersTag();
    final subscribers = await WalletService.getSubscribers();
    expect(subscribers.map((e) => e.toLowerCase()), contains(b.publicKey.toLowerCase()));
    final text = 'QA live subscribers post $run';
    final post = await PostPublisher(publicKey: a.publicKey, mnemonic: a.mnemonic, confirmStorage: (_) async => true)
        .publish(PostPublishRequest(
      text: text,
      shareType: 'followers',
      encryptedType: 'encrypted',
      recipients: [a.publicKey],
      preTag: tag,
      rekeyFor: {a.publicKey, ...subscribers}.toList(),
    ));
    expect(post.rekeys[b.publicKey], isTrue, reason: 'grant for subscriber B');

    await actAs(b);
    expect(
      await FileCryptoService.fetchRekeyFromCentral(
          followerPubKey: b.publicKey, followingPubKey: a.publicKey, policyTag: tag, mnemonic: b.mnemonic),
      isNotNull,
      reason: 'B (subscribed) gets the month\'s group key',
    );
    final feed = await FollowingFeedService().getFollowingFeed();
    expect(feed.where((p) => p.textContent == text), isNotEmpty, reason: 'B reads the subscribers post');

    await actAs(c);
    expect(
      await FileCryptoService.fetchRekeyFromCentral(
          followerPubKey: c.publicKey, followingPubKey: a.publicKey, policyTag: tag, mnemonic: c.mnemonic),
      isNull,
      reason: 'C (not subscribed) gets nothing',
    );
  }, skip: !enabled, timeout: const Timeout(Duration(minutes: 6)));

  test('chat: B sends A a message, A reads it', () async {
    await actAs(b);
    final conv = await ChatService.createOrGetConversation(recipientPubKey: a.publicKey);
    expect(conv, isNotNull);
    final convId = (conv!['conversationId'] ?? conv['ConversationId'] ?? conv['id']).toString();
    final text = 'QA live chat $run';
    final sent = await ChatService.sendMessage(
        conversationId: convId, recipientPubKey: a.publicKey, text: text, onConfirmFee: (_) async => true);
    expect(sent, isTrue, reason: 'B sends');

    await actAs(a);
    final msgs = await ChatService.getMessages(conversationId: convId);
    final fromB = msgs.where((m) => (m['senderPubKey'] ?? m['SenderPubKey']) == b.publicKey).toList();
    expect(fromB, isNotEmpty, reason: 'A lists B\'s message');
    final m = fromB.last;
    final rid = (m['recipientFileId'] ?? m['RecipientFileId'] ?? '').toString();
    final decrypted = await ChatService.decryptMessageFromStore(
      blockId: (m['blockId'] ?? m['BlockId'] ?? '').toString(),
      fileId: rid.isNotEmpty ? rid : (m['fileId'] ?? m['FileId']).toString(),
      storeNodeId: (m['storeNodeId'] ?? m['StoreNodeId'] ?? '').toString(),
    );
    expect(json.encode(decrypted), contains(text), reason: 'A decrypts B\'s message');
  }, skip: !enabled, timeout: const Timeout(Duration(minutes: 4)));
}
