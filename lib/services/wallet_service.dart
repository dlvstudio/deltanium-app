import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:deltanium_app/config/constants.dart';
import 'package:deltanium_app/config/network.dart';
import 'package:deltanium_app/models/storage_contract.dart';
import 'package:deltanium_app/services/app_logger.dart';
import 'package:deltanium_app/services/auth_service.dart';
import 'package:deltanium_app/services/crypto_service.dart';
import 'package:deltanium_app/services/pq_dsa.dart';
import 'package:deltanium_app/services/store_node_directory.dart';
import 'package:http/http.dart' as http;

/// Result of a signed wallet/economics call: [ok] plus decoded JSON [data] or an [error] message.
class WalletResult {
  final bool ok;
  final int status;
  final dynamic data;
  final String? error;
  const WalletResult(this.ok, this.status, this.data, this.error);

  Map<String, dynamic>? get map => data is Map<String, dynamic> ? data as Map<String, dynamic> : null;
}

/// D credit wallet and TOKENOMICS_V2 economics (top-up channels, usage, redemption,
/// subscriptions, tips). Base unit D = 1 VND; 1 DLT = 1,000,000 D.
class WalletService {
  static Future<Map<String, String>?> _auth() => AuthService().getCurrentAuthInfo();

  static Future<Map<String, String>> _signedHeaders({
    required String method,
    required String path,
    required String pubKey,
    required String mnemonic,
    String? body,
  }) async {
    final timestamp =
        (DateTime.now().millisecondsSinceEpoch / 1000).floor().toString();
    var bodyHash = '';
    if ((method == 'POST' || method == 'PUT' || method == 'PATCH') && body != null) {
      bodyHash = sha256.convert(utf8.encode(body)).toString();
    }
    final dataToSign = '$method$path$timestamp$bodyHash';
    final signature = await CryptoService.sign(dataToSign, mnemonic);
    // Requests that change something are signed with ML-DSA-87 too (see PqDsa): once the key's `dsa` is on chain,
    // Central and the Blockers refuse them without it.
    String? pqSignature;
    if (method != 'GET') {
      try {
        pqSignature = PqDsa.sign(Network.scope(dataToSign), mnemonic);
      } catch (e) {
        AppLogger.log('WalletService: ML-DSA signing failed: $e');
      }
    }
    return {
      'Content-Type': 'application/json',
      'X-User-PubKey': CryptoService.normalizePublicKey(pubKey),
      'X-Timestamp': timestamp,
      'X-Signature': signature,
      if (pqSignature != null) 'X-PQ-Signature': pqSignature,
    };
  }

  /// [path] starts with `/api/` and includes any query string (it is part of the signature).
  /// [signAs] ({'publicKey', 'mnemonic'}) signs as another key than the signed-in one (key rotation signs as both).
  static Future<WalletResult> _call(String method, String path,
      {Object? json, bool signed = true, Map<String, String>? extraHeaders, Map<String, String>? signAs}) async {
    try {
      final body = json == null ? null : jsonEncode(json);
      var headers = <String, String>{'Content-Type': 'application/json'};
      if (signed) {
        final auth = signAs ?? await _auth();
        if (auth == null) return const WalletResult(false, 401, null, 'Not signed in');
        headers = await _signedHeaders(
          method: method,
          path: path,
          pubKey: auth['publicKey']!,
          mnemonic: auth['mnemonic']!,
          body: body,
        );
      }
      if (extraHeaders != null) headers = {...headers, ...extraHeaders};
      final base = AppConstants.apiBaseUrl.endsWith('/api')
          ? AppConstants.apiBaseUrl.substring(0, AppConstants.apiBaseUrl.length - 4)
          : AppConstants.apiBaseUrl;
      final uri = Uri.parse('$base$path');
      final resp = method == 'POST'
          ? await http.post(uri, headers: headers, body: body)
          : await http.get(uri, headers: headers);
      dynamic data;
      try {
        data = resp.body.isEmpty ? null : jsonDecode(resp.body);
      } catch (_) {
        data = resp.body;
      }
      if (resp.statusCode >= 200 && resp.statusCode < 300) {
        return WalletResult(true, resp.statusCode, data, null);
      }
      final err = data is Map && data['error'] != null ? data['error'].toString() : resp.body;
      AppLogger.log('WalletService $method $path: ${resp.statusCode} $err');
      return WalletResult(false, resp.statusCode, data, err.isEmpty ? 'HTTP ${resp.statusCode}' : err);
    } catch (e) {
      AppLogger.log('WalletService $method $path error: $e');
      return WalletResult(false, 0, null, e.toString());
    }
  }

  // ---------- storage registration (TOKENOMICS_V2 §6, §10) ----------

  /// Register an item stored on a Store node with Central. This opens its storage escrow and takes its fee from
  /// the wallet: nothing is free. [social] only labels reactions, comments and chat messages. Returns status 402
  /// when the item could not be funded.
  static Future<WalletResult> registerStorage({
    required String fileId,
    required List<String> storeNodeIds,
    required int sizeBytes,
    bool social = false,
    int months = 1,
    List<Map<String, Object>> blocks = const [],
    int? replicas,
  }) async {
    final auth = await _auth();
    if (auth == null) return const WalletResult(false, 401, null, 'Not signed in');
    final r = await _call('POST', '/api/storedfile/register-replicas', json: {
      'fileId': fileId,
      'ownerPublicKey': CryptoService.normalizePublicKey(auth['publicKey']!),
      'storeNodeIds': storeNodeIds,
      'fileSize': sizeBytes,
      'fileHash': '',
      'months': months,
      // Billed monthly: Central takes the first month now and renews from the wallet each month until the
      // item is deleted (stopRenewal) or the wallet runs dry (30 days of grace).
      'contractType': 'AutoRenew',
      'blocks': blocks,
      // Copies to pay for: Central copies the item to more Stores until this many hold it, so a post
      // uploaded to one Store still ends up replicated (TOKENOMICS_V2 §6).
      'replicas': replicas ?? AppConstants.replicationFactor,
      if (social) 'kind': 'social',
    });
    AppLogger.log('WalletService.registerStorage $fileId ($sizeBytes B, social=$social): ${r.status}');
    return r;
  }

  /// The upload failed after [registerStorage] paid for it: close the escrow and refund the payer.
  /// Central refuses once a Store holds the whole file, so this never undoes a finished upload.
  /// Pay one month of an item straight to each Store that is to hold it. [contracts] maps Store id → the monthly
  /// contract that Store proposed, signed by the app. Central checks each contract, moves the D from this wallet to
  /// the Store (no escrow) and countersigns it; the result's `stores[].centralSignature` is what the Store needs before
  /// it signs. The same call renews an item with next month's contracts. 402 when the wallet is short.
  static Future<WalletResult> payStores({
    required String fileId,
    required int sizeBytes,
    required Map<String, StorageContract> contracts,
  }) async {
    final r = await _call('POST', '/api/storedfile/pay', json: {
      'fileId': fileId,
      'fileSize': sizeBytes,
      'placements': [
        for (final e in contracts.entries) {'storeNodeId': e.key, 'contract': e.value.signedEnvelope()}
      ],
    });
    AppLogger.log('WalletService.payStores $fileId (${contracts.length} Store(s)): ${r.status} ${r.error ?? ''}');
    return r;
  }

  static Future<WalletResult> cancelStorage(String fileId) async {
    final r = await _call('POST', '/api/storedfile/cancel-escrow', json: {'fileId': fileId});
    AppLogger.log('WalletService.cancelStorage $fileId: ${r.status} ${r.error ?? ''}');
    return r;
  }

  /// [registerStorage] for an item uploaded to [nodeEndpoint]; the node id is looked up in the Store directory.
  static Future<WalletResult> registerStorageAt({
    required String nodeEndpoint,
    required String fileId,
    required int sizeBytes,
    bool social = false,
    List<Map<String, Object>> blocks = const [],
  }) async {
    try {
      final target = StoreNodeDirectory.normalizeEndpoint(nodeEndpoint);
      final nodes = await StoreNodeDirectory.listNodes(requireNonEmpty: false);
      final node = nodes.where((n) => StoreNodeDirectory.normalizeEndpoint('${n['endpoint'] ?? ''}') == target);
      if (node.isEmpty) return WalletResult(false, 0, null, 'Unknown store node $target');
      return registerStorage(
        fileId: fileId,
        storeNodeIds: ['${node.first['id']}'],
        sizeBytes: sizeBytes,
        social: social,
        blocks: blocks,
      );
    } catch (e) {
      return WalletResult(false, 0, null, e.toString());
    }
  }

  /// SHA-256 of every uploaded block, so Central can run proof-of-storage challenges (same format as media).
  static List<Map<String, Object>> blockHashes(List<Map<String, dynamic>> blocks) => [
        for (final b in blocks)
          if (b['blockId'] is String && b['encryptedContent'] is List<int>)
            {
              'blockId': b['blockId'] as String,
              'sha256': sha256.convert(b['encryptedContent'] as List<int>).toString(),
              'blockIndex': (b['blockIndex'] as num?)?.toInt() ?? -1,
            },
      ];

  /// Bytes an item occupies on a Store node: every metadata entry plus every block.
  static int storedBytes(List<Map<String, dynamic>> metadataEntries, List<Map<String, dynamic>> blocks) {
    var n = 0;
    for (final m in metadataEntries) {
      n += utf8.encode(jsonEncode(m)).length;
    }
    for (final b in blocks) {
      final c = b['encryptedContent'];
      if (c is List) n += c.length;
    }
    return n;
  }

  // ---------- network txs (profiles, follows) ----------

  /// A GET to Central signed by the signed-in key (e.g. reading what Central kept before it moved on chain).
  static Future<WalletResult> signedGet(String path) => _call('GET', path);

  /// A POST to Central signed by the signed-in key.
  static Future<WalletResult> signedPost(String path, Object json) => _call('POST', path, json: json);

  /// The signed-in key, or null.
  static Future<String?> myPublicKey() async => (await _auth())?['publicKey'];

  /// POST /api/tx/submit signed by the signed-in key: Central charges the fee and forwards the signed request
  /// to every Blocker (ProfileUpdate, Follow, Unfollow).
  static Future<WalletResult> submitNetworkTx(Map<String, dynamic> tx,
          {Map<String, String>? extraHeaders, Map<String, String>? signAs}) =>
      _call('POST', '/api/tx/submit', json: tx, extraHeaders: extraHeaders, signAs: signAs);

  static Future<double> txFee() async {
    final m = (await _call('GET', '/api/wallet/tx-fee', signed: false)).map;
    return (m?['txFee'] as num?)?.toDouble() ?? 1;
  }

  // ---------- balances & economics ----------

  static Future<Map<String, dynamic>?> getEconomics() async =>
      (await _call('GET', '/api/wallet/economics', signed: false)).map;

  static Future<double?> getBalance() async {
    final r = await _call('GET', '/api/wallet/balance');
    return r.ok ? (r.map?['balance'] as num?)?.toDouble() : null;
  }

  /// Public proof-of-reserve snapshot.
  static Future<Map<String, dynamic>?> getReserve() async =>
      (await _call('GET', '/api/wallet/reserve', signed: false)).map;

  /// Storage, egress and subscriptions of the signed-in user.
  static Future<Map<String, dynamic>?> getUsage() async => (await _call('GET', '/api/wallet/usage')).map;

  // ---------- top-up (channel: transfer | card | iap) ----------

  static Future<Map<String, dynamic>?> createTopUp({required double fiatAmountVnd, String channel = 'transfer'}) async {
    final r = await _call('POST', '/api/wallet/topup', json: {'fiatAmountVnd': fiatAmountVnd, 'channel': channel});
    return r.ok ? r.map : null;
  }

  static Future<WalletResult> createTopUpResult({required double fiatAmountVnd, String channel = 'transfer'}) =>
      _call('POST', '/api/wallet/topup', json: {'fiatAmountVnd': fiatAmountVnd, 'channel': channel});

  /// The signed-in user's own top-up orders (newest first) and the receiving bank account.
  static Future<WalletResult> myTopUps() => _call('GET', '/api/wallet/topups');

  /// D movements into and out of the signed-in wallet, newest first (Central caps [limit] at 200).
  static Future<WalletResult> ledger({int limit = 200}) => _call('GET', '/api/wallet/ledger?limit=$limit');

  // ---------- redemption (KYC-verified creators / node operators) ----------

  static Future<WalletResult> redeem(double amountD) => _call('POST', '/api/wallet/redeem', json: {'amount': amountD});

  static Future<WalletResult> myRedemptions() => _call('GET', '/api/wallet/redemptions');

  // ---------- bandwidth ----------

  static Future<WalletResult> setEgressCap(double maxDPerMonth) =>
      _call('POST', '/api/wallet/egress-cap', json: {'maxDPerMonth': maxDPerMonth});

  /// Exactly the D that registering an item takes from the signed-in wallet now (Central's `charge`: the first
  /// month, at least the minimum fee), using the same inputs registration sends: [sizeBytes], the number of Stores
  /// it goes to, the paid [replicas] (registerStorage sends AppConstants.replicationFactor; file uploads send none,
  /// i.e. 0) and [social]. 0 when fees are not enforced. Null when Central could not be asked.
  static Future<double?> quoteCharge({
    required int sizeBytes,
    required int storeNodes,
    int replicas = 0,
    bool social = false,
    int months = 1,
  }) async =>
      (await quoteChargeDetail(
        sizeBytes: sizeBytes,
        storeNodes: storeNodes,
        replicas: replicas,
        social: social,
        months: months,
      ))
          ?.charge;

  /// [quoteCharge] plus `monthly`: what Central then takes each month while the item is stored (AutoRenew).
  static Future<({double charge, double monthly})?> quoteChargeDetail({
    required int sizeBytes,
    required int storeNodes,
    int replicas = 0,
    bool social = false,
    int months = 1,
  }) async {
    if (sizeBytes <= 0) return (charge: 0.0, monthly: 0.0);
    final auth = await _auth();
    final owner = auth == null ? null : CryptoService.normalizePublicKey(auth['publicKey']!);
    final q = 'sizeBytes=$sizeBytes&replicas=$replicas&months=$months&storeNodes=$storeNodes'
        '${social ? '&kind=social' : ''}${owner != null ? '&owner=${Uri.encodeQueryComponent(owner)}' : ''}';
    final m = (await _call('GET', '/api/storedfile/quote?$q', signed: false)).map;
    final c = m?['charge'];
    if (c is! num) return null;
    final monthly = m?['monthly'];
    return (charge: c.toDouble(), monthly: monthly is num ? monthly.toDouble() : 0.0);
  }

  /// The owner deleted these items: Central stops renewing their storage (paid months run out).
  static Future<WalletResult> stopRenewal(List<String> fileIds) =>
      _call('POST', '/api/storedfile/stop-renewal', json: {'fileIds': fileIds});

  /// Before uploading a reaction or comment: the charge for its real [sizeBytes] (as registerStorageAt will pay)
  /// must equal the [confirmed] one, else [reconfirm] is asked with the new exact charge. True to go ahead.
  static Future<bool> chargeMatchesConfirmed({
    required int sizeBytes,
    required double? confirmed,
    Future<bool> Function(double charge)? reconfirm,
    bool social = true,
  }) async {
    if (confirmed == null) return true;
    final actual = await quoteCharge(
      sizeBytes: sizeBytes,
      storeNodes: 1,
      replicas: AppConstants.replicationFactor,
      social: social,
    );
    if (actual == null) return false;
    if (actual == confirmed) return true;
    AppLogger.log('WalletService: charge for $sizeBytes B is $actual D, confirmed $confirmed D');
    return reconfirm != null && await reconfirm(actual);
  }

  static Future<Map<String, dynamic>?> quoteStorage({
    required int sizeBytes,
    int replicas = 2,
    int months = 12,
    String? owner,
  }) async {
    final q = 'sizeBytes=$sizeBytes&replicas=$replicas&months=$months'
        '${owner != null ? '&owner=${Uri.encodeQueryComponent(owner)}' : ''}';
    return (await _call('GET', '/api/storedfile/quote?$q', signed: false)).map;
  }

  // ---------- creator economy ----------

  /// Public: who tipped [author] for [postId], how much and when (newest first), with count and total.
  static Future<Map<String, dynamic>?> postTips(String postId, String author) async =>
      (await _call('GET', '/api/tips/post/${Uri.encodeComponent(postId)}?author=${Uri.encodeQueryComponent(author)}',
              signed: false))
          .map;

  static Future<Map<String, dynamic>?> getPlan(String creatorPublicKey) async =>
      (await _call('GET', '/api/subscription/plan/${Uri.encodeComponent(creatorPublicKey)}', signed: false)).map;

  static Future<WalletResult> setPlan(double pricePerMonthD) =>
      _call('POST', '/api/subscription/plan', json: {'pricePerMonthD': pricePerMonthD});

  /// Pays [amount] D (the plan's price × [months], as shown to the user) to subscribe. The amount is part of the
  /// signed request: Central only takes exactly that, and the Blockers check the payment against this signature.
  static Future<WalletResult> subscribe(String creatorPublicKey, {int months = 1, required double amount}) =>
      _call('POST', '/api/subscription/subscribe', json: {
        'creatorPublicKey': creatorPublicKey,
        'months': months,
        'amount': double.parse(amount.toStringAsFixed(10)),
      });

  static Future<bool> isSubscribed(String creatorPublicKey) async {
    final r = await _call('GET', '/api/subscription/status/${Uri.encodeComponent(creatorPublicKey)}');
    return r.ok && r.map?['subscribed'] == true;
  }

  /// Creator only: subscribers paid through the current epoch (for `subscribers:YYYY-MM` rekeys).
  static Future<List<String>> getSubscribers({String? epoch}) async {
    final r = await _call('GET', '/api/subscription/subscribers${epoch != null ? '?epoch=$epoch' : ''}');
    if (!r.ok) return [];
    final list = (r.map?['subscribers'] as List?) ?? const [];
    return list.map((e) => (e as Map)['publicKey'].toString()).toList();
  }

  static Future<WalletResult> tip(String toPublicKey, double amountD, {String? postId}) =>
      _call('POST', '/api/tip', json: {'toPublicKey': toPublicKey, 'amount': amountD, if (postId != null) 'postId': postId});

  /// Current subscriber policy tag, e.g. `subscribers:2026-11`.
  static String currentSubscriberTag() {
    final now = DateTime.now().toUtc();
    return 'subscribers:${now.year.toString().padLeft(4, '0')}-${now.month.toString().padLeft(2, '0')}';
  }
}
