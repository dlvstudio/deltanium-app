import 'package:deltanium_app/config/theme.dart';
import 'package:deltanium_app/l10n/app_lang.dart';
import 'package:deltanium_app/services/user_service.dart';
import 'package:deltanium_app/services/wallet_service.dart';
import 'package:deltanium_app/utils/d_format.dart';
import 'package:flutter/material.dart';

/// One tip on a post: who, how much (the full amount the tipper paid) and when.
class PostTip {
  final String from;
  final double amount;
  final DateTime? at;
  const PostTip(this.from, this.amount, this.at);
}

/// "💰 N · X D" under a post: the post's tips, public (the same facts are on chain as Donate txs).
/// Hidden while a post has no tips. Tapping it lists the tippers.
class PostTipsChip extends StatefulWidget {
  final String postId;
  final String author;
  final bool isDarkMode;
  const PostTipsChip({super.key, required this.postId, required this.author, required this.isDarkMode});

  @override
  State<PostTipsChip> createState() => PostTipsChipState();
}

class PostTipsChipState extends State<PostTipsChip> {
  List<PostTip> _tips = const [];
  double _total = 0;

  @override
  void initState() {
    super.initState();
    reload();
  }

  Future<void> reload() async {
    final m = await WalletService.postTips(widget.postId, widget.author);
    if (!mounted || m == null) return;
    final tips = ((m['tips'] as List?) ?? const [])
        .whereType<Map>()
        .map((t) => PostTip('${t['from']}', (t['amount'] as num?)?.toDouble() ?? 0, DateTime.tryParse('${t['at']}')))
        .toList();
    setState(() {
      _tips = tips;
      _total = (m['total'] as num?)?.toDouble() ?? tips.fold(0, (s, t) => s + t.amount);
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_tips.isEmpty) return const SizedBox.shrink();
    final color = widget.isDarkMode ? DeltaniumTheme.darkTextSecondaryColor : DeltaniumTheme.lightTextSecondaryColor;
    return InkWell(
      borderRadius: BorderRadius.circular(20),
      onTap: () => _showList(context),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.paid_outlined, size: 18, color: Colors.amber),
            const SizedBox(width: 4),
            Text(
              tr('tips.summary', {'n': '${_tips.length}', 'd': DFormat.d(_total)}),
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500, color: color),
            ),
          ],
        ),
      ),
    );
  }

  void _showList(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.7),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
                child: Text(tr('tips.title'), style: Theme.of(ctx).textTheme.titleMedium),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Text(tr('tips.total', {'n': '${_tips.length}', 'd': DFormat.d(_total)}),
                    style: Theme.of(ctx).textTheme.bodyMedium),
              ),
              const SizedBox(height: 8),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: _tips.length,
                  itemBuilder: (_, i) => _TipRow(tip: _tips[i]),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                child: Text(tr('tips.public'), style: Theme.of(ctx).textTheme.bodySmall),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TipRow extends StatelessWidget {
  final PostTip tip;
  const _TipRow({required this.tip});

  static final Map<String, Future<(String?, String?)>> _profiles = {};

  static Future<(String?, String?)> _profile(String key) => _profiles.putIfAbsent(key, () async {
        try {
          final p = await UserService().getUserProfile(key);
          final name = p?.fullName?.trim();
          return (name == null || name.isEmpty ? null : name, p?.avatarUrl);
        } catch (_) {
          return (null, null);
        }
      });

  String get _shortKey => tip.from.length > 14 ? '${tip.from.substring(0, 8)}…${tip.from.substring(tip.from.length - 6)}' : tip.from;

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<(String?, String?)>(
      future: _profile(tip.from),
      builder: (context, snap) {
        final (name, avatar) = snap.data ?? (null, null);
        final hasAvatar = avatar != null && (avatar.startsWith('https://') || avatar.startsWith('http://'));
        final label = name ?? _shortKey;
        return ListTile(
          leading: CircleAvatar(
            backgroundImage: hasAvatar ? NetworkImage(avatar) : null,
            child: hasAvatar ? null : Text(label.isEmpty ? '?' : label.characters.first.toUpperCase()),
          ),
          title: Text(label, overflow: TextOverflow.ellipsis),
          subtitle: Text(
            [if (name != null) _shortKey, if (tip.at != null) _when(tip.at!.toLocal())].join(' · '),
            overflow: TextOverflow.ellipsis,
          ),
          trailing: Text(DFormat.d(tip.amount), style: const TextStyle(fontWeight: FontWeight.w600)),
        );
      },
    );
  }

  static String _when(DateTime t) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(t.day)}/${two(t.month)}/${t.year} ${two(t.hour)}:${two(t.minute)}';
  }
}
