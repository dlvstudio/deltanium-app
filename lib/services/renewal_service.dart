import 'package:deltanium_app/models/storage_contract.dart';
import 'package:deltanium_app/services/app_logger.dart';
import 'package:deltanium_app/services/auth_service.dart';
import 'package:deltanium_app/services/request_signer.dart';
import 'package:deltanium_app/services/storage_contract_service.dart';
import 'package:deltanium_app/services/store_node_directory.dart';
import 'package:deltanium_app/services/store_placement.dart';
import 'package:deltanium_app/services/wallet_service.dart';

/// One stored item of the user and how long it is paid for on each Store holding it.
class StoredItemTerm {
  final String fileId;
  final int sizeBytes;

  /// Store id → paid until (unix seconds) on that Store.
  final Map<String, int> paidUntilByStore;
  final Map<String, Map<String, dynamic>> storeNodes;
  final int graceSeconds;
  final int deleteAfterSeconds;

  StoredItemTerm({
    required this.fileId,
    required this.sizeBytes,
    required this.paidUntilByStore,
    required this.storeNodes,
    required this.graceSeconds,
    required this.deleteAfterSeconds,
  });

  /// The earliest end of a paid month among the Stores: the item needs renewing then.
  DateTime get paidUntil =>
      DateTime.fromMillisecondsSinceEpoch(paidUntilByStore.values.reduce((a, b) => a < b ? a : b) * 1000);
  DateTime get graceUntil => paidUntil.add(Duration(seconds: graceSeconds));
  int get stores => paidUntilByStore.length;
}

/// Renewing stored items, month by month, paid straight to the Stores. Nothing renews by itself: the app reads from
/// each Store how long the user's items are paid for (so Central is not asked), warns before the month ends, and
/// renews on the user's word: each Store proposes next month's contract, the app signs it, and Central moves the D
/// from the wallet to the Stores after checking the signed contracts.
class RenewalService {
  /// Items due within [soon] or already in grace: the user's items on every reachable Store.
  static Future<List<StoredItemTerm>> dueItems({Duration soon = const Duration(days: 7)}) async {
    final all = await terms();
    final limit = DateTime.now().add(soon);
    return all.where((i) => i.paidUntil.isBefore(limit)).toList()..sort((a, b) => a.paidUntil.compareTo(b.paidUntil));
  }

  /// Every item of the user with a monthly contract, merged over the Stores holding it.
  static Future<List<StoredItemTerm>> terms() async {
    final auth = await AuthService().getCurrentAuthInfo();
    if (auth == null) return const [];
    final signer = RequestSigner(publicKey: auth['publicKey']!, mnemonic: auth['mnemonic']!);
    final nodes = await StoreNodeDirectory.listNodes(requireNonEmpty: false);
    final byFile = <String, StoredItemTerm>{};
    await Future.wait(nodes.map((node) async {
      final ep = StoreNodeDirectory.normalizeEndpoint('${node['httpsEndpoint'] ?? ''}');
      if (!ep.startsWith('http')) return;
      final items = await StorageContractService(storeBaseUrl: ep, signer: signer).terms();
      for (final i in items ?? const <Map<String, dynamic>>[]) {
        final fileId = '${i['fileId']}';
        final paidUntil = (i['paidUntil'] as num).toInt();
        final t = byFile.putIfAbsent(
            fileId,
            () => StoredItemTerm(
                  fileId: fileId,
                  sizeBytes: (i['sizeBytes'] as num?)?.toInt() ?? 0,
                  paidUntilByStore: {},
                  storeNodes: {},
                  graceSeconds: ((i['graceUntil'] as num).toInt() - paidUntil),
                  deleteAfterSeconds: ((i['deleteAfter'] as num).toInt() - (i['graceUntil'] as num).toInt()),
                ));
        t.paidUntilByStore['${node['id']}'] = paidUntil;
        t.storeNodes['${node['id']}'] = node;
      }
    }));
    return byFile.values.toList();
  }

  /// What renewing [item] for a month costs in total (Central's price for its size on that many Stores).
  static Future<double?> price(StoredItemTerm item) async {
    final q = await WalletService.quoteChargeDetail(
        sizeBytes: item.sizeBytes, replicas: item.stores, storeNodes: item.stores, months: 1);
    return q?.monthly;
  }

  /// Pays the next month of [item] to every Store holding it. Throws [StoragePaymentRefused] when the wallet is short.
  static Future<void> renew(StoredItemTerm item) async {
    final auth = await AuthService().getCurrentAuthInfo();
    if (auth == null) throw Exception('Not signed in');
    final publicKey = auth['publicKey']!, mnemonic = auth['mnemonic']!;
    final total = await price(item);
    if (total == null) throw Exception('Could not price the renewal');
    final ids = item.storeNodes.keys.toList();
    final shares = StorePlacement.splitCharge(total, ids.length);
    final signer = RequestSigner(publicKey: publicKey, mnemonic: mnemonic);
    final contracts = <String, StorageContract>{};
    for (var k = 0; k < ids.length; k++) {
      final node = item.storeNodes[ids[k]]!;
      final service = StorageContractService(
          storeBaseUrl: StoreNodeDirectory.normalizeEndpoint('${node['httpsEndpoint'] ?? ''}'), signer: signer);
      final id = await service.renew(fileId: item.fileId, centralCharge: shares[k]);
      final proposed = id == null ? null : await service.getContract(contractId: id, userPublicKey: publicKey);
      if (proposed == null) throw Exception('Store ${k + 1}/${ids.length} did not agree to renew');
      contracts[ids[k]] = await service.signLocally(proposed);
    }
    // Central checks the fees, pays the Stores and countersigns; each Store signs last and puts it on chain.
    await StorePlacement.payAndSign(fileId: item.fileId, sizeBytes: item.sizeBytes, contracts: contracts,
        nodes: [for (final id in ids) item.storeNodes[id]!], publicKey: publicKey, mnemonic: mnemonic);
    AppLogger.log('RenewalService: ${item.fileId} renewed on ${ids.length} Store(s) for $total D');
  }
}
