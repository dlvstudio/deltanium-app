import 'package:deltanium_app/app/router.dart';
import 'package:deltanium_app/config/brand.dart';
import 'package:deltanium_app/l10n/app_lang.dart';
import 'package:deltanium_app/services/renewal_service.dart';
import 'package:deltanium_app/utils/d_format.dart';
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:intl/intl.dart';

/// Banner shown while stored items need renewing: their paid month ends within 7 days, or has ended (grace: the
/// Stores keep them a while longer, then delete them). Read from the Stores holding them, not from Central. Nothing
/// renews by itself: "Renew" pays the next month straight to the Stores after the user confirms the total.
class RenewalWarning extends StatefulWidget {
  const RenewalWarning({super.key, this.margin = const EdgeInsets.fromLTRB(12, 10, 12, 0), this.onTopUp});

  final EdgeInsets margin;

  /// Opens the top-up; defaults to the profile page (where the wallet is).
  final VoidCallback? onTopUp;

  @override
  State<RenewalWarning> createState() => _RenewalWarningState();
}

class _RenewalWarningState extends State<RenewalWarning> {
  List<StoredItemTerm> _due = const [];
  double? _total;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final due = await RenewalService.dueItems();
      double? total = 0;
      for (final i in due) {
        final p = await RenewalService.price(i);
        total = p == null || total == null ? null : total + p;
      }
      if (mounted) setState(() { _due = due; _total = total; });
    } catch (_) {
      // Stores unreachable: say nothing rather than something wrong.
    }
  }

  bool get _inGrace => _due.any((i) => i.paidUntil.isBefore(DateTime.now()));

  String _message() {
    final date = DateFormat('dd/MM/yyyy');
    final fee = _total == null ? '—' : DFormat.exact(_total!);
    if (_inGrace) {
      final first = _due.first;
      return tr('renew.graceDirect', {'n': '${_due.length}', 'fee': fee, 'date': date.format(first.graceUntil),
        'days': '${(first.deleteAfterSeconds / 86400).round()}'});
    }
    return tr('renew.dueDirect', {'n': '${_due.length}', 'fee': fee, 'date': date.format(_due.first.paidUntil)});
  }

  Future<void> _renew() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tr('renew.confirmTitle')),
        content: Text(tr('renew.confirm', {'n': '${_due.length}', 'fee': _total == null ? '—' : DFormat.exact(_total!)})),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('delete.cancel'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('renew.now'))),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    var renewed = 0;
    String? error;
    for (final item in _due) {
      try {
        await RenewalService.renew(item);
        renewed++;
      } catch (e) {
        error = '$e';
        break;
      }
    }
    if (!mounted) return;
    setState(() => _busy = false);
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(error == null ? tr('renew.done', {'n': '$renewed'}) : tr('renew.failed', {'n': '$renewed', 'error': error}))));
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    if (_due.isEmpty) return const SizedBox.shrink();
    final color = _inGrace ? Brand.danger : Colors.orange;
    return AppLangBuilder(
      builder: (context) => Container(
        margin: widget.margin,
        padding: const EdgeInsets.fromLTRB(14, 12, 8, 12),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(Brand.radius + 4),
          border: Border.all(color: color.withValues(alpha: 0.6)),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.warning_amber_rounded, color: color, size: 20),
            const SizedBox(width: 10),
            Expanded(
              child: Text(_message(), style: GoogleFonts.manrope(color: Brand.text, fontSize: 13, height: 1.4)),
            ),
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: _busy ? null : _renew,
                  child: _busy
                      ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                      : Text(tr('renew.now'), style: TextStyle(color: color, fontWeight: FontWeight.w700)),
                ),
                TextButton(
                  onPressed: widget.onTopUp ?? () => context.push(AppRoutes.localUserProfile),
                  child: Text(tr('renew.topup'), style: TextStyle(color: Brand.muted)),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
