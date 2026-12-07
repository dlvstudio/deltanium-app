import 'package:deltanium_app/widgets/renewal_warning.dart';
import 'package:deltanium_app/app/router.dart';
import 'package:deltanium_app/config/brand.dart';
import 'package:deltanium_app/config/constants.dart';
import 'package:deltanium_app/config/theme.dart';
import 'package:deltanium_app/features/wallet/topup_payment.dart';
import 'package:deltanium_app/l10n/app_lang.dart';
import 'package:deltanium_app/models/user_profile.dart';
import 'package:deltanium_app/services/auth_service.dart';
import 'package:deltanium_app/services/crypto_service.dart';
import 'package:deltanium_app/services/key_rotation_service.dart';
import 'package:bip39/bip39.dart' as bip39;
import 'package:deltanium_app/services/pq_key_directory.dart';
import 'package:deltanium_app/services/user_service.dart';
import 'package:deltanium_app/services/wallet_service.dart';
import 'package:deltanium_app/utils/d_format.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:go_router/go_router.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:deltanium_app/widgets/app_shell.dart';

class LocalUserProfileScreen extends StatefulWidget {
  final UserProfile userProfile;
  
  const LocalUserProfileScreen({
    super.key,
    required this.userProfile,
  });

  @override
  State<LocalUserProfileScreen> createState() => _LocalUserProfileScreenState();
}

class _LocalUserProfileScreenState extends State<LocalUserProfileScreen> {
  final _authService = AuthService();
  final _userService = UserService();
  late UserProfile _profile;
  double? _dBalance;
  Map<String, dynamic>? _economics;
  Map<String, dynamic>? _usage;
  bool _walletLoading = true;

  @override
  void initState() {
    super.initState();
    _profile = widget.userProfile;
    _loadWallet();
    _loadPq();
  }

  /// Whether this key's ML-KEM-1024 and ML-DSA-87 public keys are in its on-chain profile (null while checking or unknown).
  bool? _pqPublished;
  bool _pqBusy = false;

  Future<void> _loadPq() async {
    final v = await PqKeyDirectory.isPublished();
    if (mounted) setState(() => _pqPublished = v);
  }

  Future<void> _showPqDialog() async {
    final on = _pqPublished == true;
    if (!mounted) return;
    final publish = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tr('pq.title')),
        content: Text(on ? tr('pq.onBody') : tr('pq.offBody')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr(on ? 'common.close' : 'common.cancel'))),
          if (!on) FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('pq.publish'))),
        ],
      ),
    );
    if (publish != true || _pqBusy) return;
    setState(() => _pqBusy = true);
    final r = await PqKeyDirectory.publish();
    if (!mounted) return;
    setState(() {
      _pqBusy = false;
      if (r.ok) _pqPublished = true;
    });
    _toast(r.ok ? tr('pq.done') : tr('pq.failed', {'e': '${r.map?['error'] ?? r.error ?? r.status}'}));
    if (r.ok) _loadWallet();
  }

  /// Q5: move this account to a new key (new recovery phrase). Explained first, then the new phrase is shown and must
  /// be confirmed as written down, then the rotation runs with progress.
  Future<void> _showRotateDialog() async {
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tr('rotate.title')),
        content: SingleChildScrollView(child: Text(tr('rotate.body'))),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('common.cancel'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('rotate.continue'))),
        ],
      ),
    );
    if (go != true || !mounted) return;
    final phrase = bip39.generateMnemonic();
    var written = false;
    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) => AlertDialog(
          title: Text(tr('rotate.newPhrase')),
          content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(tr('rotate.newPhraseNote')),
            const SizedBox(height: 12),
            SelectableText(phrase, style: GoogleFonts.jetBrainsMono(fontSize: 14, height: 1.5)),
            TextButton.icon(
              onPressed: () {
                Clipboard.setData(ClipboardData(text: phrase));
                _toast(tr('register.phraseCopied'));
              },
              icon: const Icon(Icons.copy_rounded, size: 16),
              label: Text(tr('register.copyPhrase')),
            ),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              value: written,
              onChanged: (v) => setD(() => written = v == true),
              title: Text(tr('rotate.written')),
            ),
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('common.cancel'))),
            FilledButton(onPressed: written ? () => Navigator.pop(ctx, true) : null, child: Text(tr('rotate.start'))),
          ],
        ),
      ),
    );
    if (confirmed != true || !mounted) return;
    final progress = ValueNotifier<RotationStep>(RotationStep.checking);
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        content: ValueListenableBuilder<RotationStep>(
          valueListenable: progress,
          builder: (_, s, __) => Row(children: [
            const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)),
            const SizedBox(width: 16),
            Expanded(child: Text(tr('rotate.step.${s.name}'))),
          ]),
        ),
      ),
    );
    final error = await KeyRotationService.rotate(phrase, onStep: (s) => progress.value = s);
    if (!mounted) return;
    Navigator.of(context, rootNavigator: true).pop();
    if (error != null) {
      _toast(tr('rotate.failed', {'e': error}));
      return;
    }
    _toast(tr('rotate.done'));
    context.go(AppRoutes.home);
  }

  Future<void> _loadWallet() async {
    setState(() => _walletLoading = true);
    final results = await Future.wait([
      WalletService.getBalance(),
      WalletService.getEconomics(),
      WalletService.getUsage(),
    ]);
    if (!mounted) return;
    setState(() {
      _dBalance = results[0] as double?;
      _economics = results[1] as Map<String, dynamic>?;
      _usage = results[2] as Map<String, dynamic>?;
      _walletLoading = false;
    });
  }

  double _channelFee(String channel) {
    final byChannel = _economics?['onRampFeeByChannel'] as Map<String, dynamic>?;
    final v = byChannel?[channel] as num?;
    if (v != null) return v.toDouble();
    return switch (channel) { 'card' => 5, 'paypal' => 6, _ => 3 };
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _showTopUpDialog() async {
    final controller = TextEditingController(text: '100000');
    final vndPerD = (_economics?['vndPerD'] as num?)?.toDouble() ?? AppConstants.vndPerD;
    final minTopUp = (_economics?['minTopUpVnd'] as num?)?.toDouble() ?? 10000;
    var channel = 'transfer';

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) {
          final fee = _channelFee(channel);
          final amount = double.tryParse(controller.text.trim()) ?? 0;
          final credited = amount * (100 - fee) / 100 / vndPerD;
          return AlertDialog(
            backgroundColor: Brand.panel,
            title: Text(tr('topup.title'), style: GoogleFonts.syne(color: Brand.text)),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  tr('topup.rate', {
                    'rate': vndPerD.toStringAsFixed(0),
                    'dlt': DFormat.d(AppConstants.dPerDlt),
                    'min': DFormat.vnd(minTopUp),
                    'fee': _channelFee('transfer').toStringAsFixed(0),
                  }),
                  style: GoogleFonts.manrope(color: Brand.muted, fontSize: 13, height: 1.4),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    for (final c in const ['transfer', 'paypal'])
                      ChoiceChip(
                        selected: channel == c,
                        onSelected: (_) => setLocal(() => channel = c),
                        label: Text(
                          '${tr(c == 'paypal' ? 'topup.ch.paypal' : 'topup.ch.transfer')} · ${_channelFee(c).toStringAsFixed(0)}%',
                          style: GoogleFonts.manrope(fontSize: 13),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: controller,
                  keyboardType: TextInputType.number,
                  onChanged: (_) => setLocal(() {}),
                  style: GoogleFonts.manrope(color: Brand.text),
                  decoration: InputDecoration(
                    labelText: tr('topup.amount'),
                    labelStyle: GoogleFonts.manrope(color: Brand.muted),
                    filled: true,
                    fillColor: Brand.inkSoft,
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(Brand.radius)),
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  tr('topup.youGet', {'d': DFormat.full(credited < 0 ? 0 : credited)}),
                  style: GoogleFonts.manrope(color: Brand.sand, fontWeight: FontWeight.w700),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: Text(tr('topup.cancel'), style: GoogleFonts.manrope(color: Brand.muted)),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                style: FilledButton.styleFrom(backgroundColor: Brand.sand, foregroundColor: Brand.ink),
                child: Text(tr('topup.create')),
              ),
            ],
          );
        },
      ),
    );

    if (confirmed != true || !mounted) return;
    final amount = double.tryParse(controller.text.trim());
    if (amount == null || amount <= 0) return;

    final result = await WalletService.createTopUpResult(fiatAmountVnd: amount, channel: channel);
    if (!mounted) return;
    if (!result.ok || result.map == null) {
      _toast(tr('topup.failed', {'e': result.error ?? ''}));
      return;
    }
    await showTopUpPaymentDialog(context, result.map!);
    await _loadWallet();
  }

  Future<double?> _askAmount({required String title, required String hint, required String label, String initial = ''}) async {
    final controller = TextEditingController(text: initial);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Brand.panel,
        title: Text(title, style: GoogleFonts.syne(color: Brand.text)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(hint, style: GoogleFonts.manrope(color: Brand.muted, fontSize: 13, height: 1.4)),
            const SizedBox(height: 12),
            TextField(
              controller: controller,
              keyboardType: TextInputType.number,
              style: GoogleFonts.manrope(color: Brand.text),
              decoration: InputDecoration(
                labelText: label,
                labelStyle: GoogleFonts.manrope(color: Brand.muted),
                filled: true,
                fillColor: Brand.inkSoft,
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(Brand.radius)),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(tr('common.cancel'), style: GoogleFonts.manrope(color: Brand.muted)),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: FilledButton.styleFrom(backgroundColor: Brand.sand, foregroundColor: Brand.ink),
            child: Text(tr('common.confirm')),
          ),
        ],
      ),
    );
    if (ok != true) return null;
    return double.tryParse(controller.text.trim());
  }

  Future<void> _showRedeemDialog() async {
    final amount = await _askAmount(
      title: tr('profile.redeem.title'),
      hint: tr('profile.redeem.hint'),
      label: tr('profile.redeem.amount'),
    );
    if (amount == null || amount <= 0) return;
    final r = await WalletService.redeem(amount);
    _toast(r.ok
        ? tr('profile.redeem.ok', {'s': '${r.map?['status']}'})
        : tr('profile.redeem.failed', {'e': '${r.error}'}));
    await _loadWallet();
  }

  Future<void> _showPlanDialog() async {
    final current = (_usage?['plan'] as Map<String, dynamic>?)?['pricePerMonthD'] as num?;
    final price = await _askAmount(
      title: tr('profile.plan.title'),
      hint: tr('profile.plan.hint'),
      label: tr('profile.plan.label'),
      initial: current?.toStringAsFixed(0) ?? '',
    );
    if (price == null || price < 0) return;
    final r = await WalletService.setPlan(price);
    _toast(r.ok ? tr('profile.plan.saved') : tr('common.saveFailed', {'e': '${r.error}'}));
    await _loadWallet();
  }

  Future<void> _showEgressCapDialog() async {
    final cap = await _askAmount(
      title: tr('profile.cap.title'),
      hint: tr('profile.cap.hint'),
      label: tr('profile.cap.label'),
    );
    if (cap == null || cap < 0) return;
    final r = await WalletService.setEgressCap(cap);
    _toast(r.ok ? tr('profile.cap.saved') : tr('common.saveFailed', {'e': '${r.error}'}));
    await _loadWallet();
  }

  /// Human-readable size. Posts and reactions are a few KB, so a fixed "x.x MB" would show 0.0 MB for them.
  String _mb(num? bytes) {
    final b = (bytes ?? 0).toDouble();
    if (b < 1024) return '${b.round()} B';
    if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
    if (b < 1024 * 1024 * 1024) return '${(b / (1024 * 1024)).toStringAsFixed(1)} MB';
    return '${(b / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  /// Two steps: send a code to the address, then type it in. One verified address unlocks one account.

  Widget _usageSummary() {
    final egress = _usage?['egress'] as Map<String, dynamic>?;
    final storage = _usage?['storage'] as Map<String, dynamic>?;
    if (_usage == null) return const SizedBox.shrink();
    final style = GoogleFonts.manrope(color: Brand.muted, fontSize: 12, height: 1.5);
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            tr('profile.usage.storage', {'size': _mb(storage?['paidBytes']), 'price': '${storage?['pricePerGbMonth'] ?? 200}'}),
            style: style,
          ),
          Text(
            tr('profile.usage.reads', {'size': _mb(egress?['bytes']), 'd': DFormat.exact((egress?['chargedD'] as num?) ?? 0)}),
            style: style,
          ),
        ],
      ),
    );
  }

  // Get compressed public key (always use compressed format)
  String _getCompressedPublicKey(String uncompressedKey) {
    return CryptoService.convertToCompressedPublicKey(uncompressedKey);
  }

  InputDecoration _fieldDecoration({required String label}) {
    return InputDecoration(
      labelText: label,
      labelStyle: GoogleFonts.manrope(color: Brand.muted),
      filled: true,
      fillColor: Brand.inkSoft,
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(Brand.radius),
        borderSide: const BorderSide(color: Brand.line),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(Brand.radius),
        borderSide: const BorderSide(color: Brand.sand),
      ),
      errorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(Brand.radius),
        borderSide: BorderSide(color: Brand.danger.withValues(alpha: 0.7)),
      ),
      focusedErrorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(Brand.radius),
        borderSide: const BorderSide(color: Brand.danger),
      ),
    );
  }

  DateTime? _parseBirthday(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    try {
      return DateTime.parse(raw);
    } catch (_) {
      return null;
    }
  }

  Future<void> _showEditProfileDialog() async {
    final formKey = GlobalKey<FormState>();
    final fullNameController =
        TextEditingController(text: _profile.fullName ?? '');
    final bioController = TextEditingController(text: _profile.bio ?? '');
    final avatarUrlController =
        TextEditingController(text: _profile.avatarUrl ?? '');
    DateTime? selectedDateOfBirth = _parseBirthday(_profile.dateOfBirth);
    var isSaving = false;
    String? errorMessage;

    final bodyStyle = GoogleFonts.manrope(color: Brand.text, height: 1.45);
    final mutedStyle = GoogleFonts.manrope(color: Brand.muted, height: 1.4);

    await showDialog<void>(
      context: context,
      barrierDismissible: !isSaving,
      barrierColor: Colors.black.withValues(alpha: 0.6),
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            return Dialog(
              backgroundColor: Colors.transparent,
              insetPadding:
                  const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 460),
                child: Material(
                  color: Brand.panel,
                  borderRadius: BorderRadius.circular(Brand.radius + 4),
                  clipBehavior: Clip.antiAlias,
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(28, 22, 28, 28),
                    child: Form(
                      key: formKey,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  tr('profile.edit'),
                                  style: GoogleFonts.syne(
                                    color: Brand.text,
                                    fontWeight: FontWeight.w800,
                                    fontSize: 22,
                                    letterSpacing: -1.1,
                                  ),
                                ),
                              ),
                              IconButton(
                                tooltip: tr('common.close'),
                                icon: const Icon(Icons.close, color: Brand.muted),
                                onPressed: isSaving
                                    ? null
                                    : () => Navigator.pop(dialogContext),
                              ),
                            ],
                          ),
                          Text(
                            tr('profile.edit.note'),
                            style: mutedStyle,
                          ),
                          const SizedBox(height: 22),
                          TextFormField(
                            controller: fullNameController,
                            style: bodyStyle,
                            decoration: _fieldDecoration(label: tr('profile.field.name')),
                            validator: (value) {
                              if (value == null || value.trim().isEmpty) {
                                return tr('profile.field.nameRequired');
                              }
                              return null;
                            },
                          ),
                          const SizedBox(height: 12),
                          InkWell(
                            borderRadius: BorderRadius.circular(Brand.radius),
                            onTap: isSaving
                                ? null
                                : () async {
                                    final picked = await showDatePicker(
                                      context: context,
                                      initialDate: selectedDateOfBirth ??
                                          DateTime.now().subtract(
                                            const Duration(days: 365 * 18),
                                          ),
                                      firstDate: DateTime(1900),
                                      lastDate: DateTime.now(),
                                    );
                                    if (picked != null) {
                                      setDialogState(
                                        () => selectedDateOfBirth = picked,
                                      );
                                    }
                                  },
                            child: InputDecorator(
                              decoration:
                                  _fieldDecoration(label: tr('profile.field.dob')),
                              child: Text(
                                selectedDateOfBirth != null
                                    ? '${selectedDateOfBirth!.day.toString().padLeft(2, '0')}/'
                                        '${selectedDateOfBirth!.month.toString().padLeft(2, '0')}/'
                                        '${selectedDateOfBirth!.year}'
                                    : tr('profile.field.selectDate'),
                                style: selectedDateOfBirth != null
                                    ? bodyStyle
                                    : mutedStyle,
                              ),
                            ),
                          ),
                          const SizedBox(height: 12),
                          TextFormField(
                            controller: bioController,
                            maxLines: 2,
                            style: bodyStyle,
                            decoration:
                                _fieldDecoration(label: tr('profile.field.bio')),
                          ),
                          const SizedBox(height: 12),
                          TextFormField(
                            controller: avatarUrlController,
                            style: bodyStyle,
                            decoration: _fieldDecoration(
                              label: tr('profile.field.avatar'),
                            ),
                          ),
                          if (errorMessage != null) ...[
                            const SizedBox(height: 14),
                            Container(
                              padding: const EdgeInsets.all(12),
                              decoration: BoxDecoration(
                                color: Brand.danger.withValues(alpha: 0.14),
                                borderRadius:
                                    BorderRadius.circular(Brand.radius),
                                border: Border.all(
                                  color: Brand.danger.withValues(alpha: 0.4),
                                ),
                              ),
                              child: Text(
                                errorMessage!,
                                style: GoogleFonts.manrope(
                                  color: Brand.sandBright,
                                  height: 1.35,
                                ),
                              ),
                            ),
                          ],
                          const SizedBox(height: 20),
                          SizedBox(
                            height: 48,
                            child: FilledButton(
                              onPressed: isSaving
                                  ? null
                                  : () async {
                                      if (!formKey.currentState!.validate()) {
                                        return;
                                      }

                                      setDialogState(() {
                                        isSaving = true;
                                        errorMessage = null;
                                      });

                                      try {
                                        final updated =
                                            await _userService.updateProfile(
                                          publicKey: _profile.publicKey,
                                          fullName: fullNameController.text.trim(),
                                          dateOfBirth: selectedDateOfBirth,
                                          bio: bioController.text.trim(),
                                          avatarUrl:
                                              avatarUrlController.text.trim(),
                                        );

                                        if (!mounted) return;
                                        setState(() => _profile = updated);
                                        if (dialogContext.mounted) {
                                          Navigator.pop(dialogContext);
                                        }
                                        ScaffoldMessenger.of(this.context)
                                            .showSnackBar(
                                          SnackBar(
                                            content: Text(tr('profile.updated')),
                                            backgroundColor: Colors.green,
                                          ),
                                        );
                                      } catch (e) {
                                        setDialogState(() {
                                          errorMessage = e
                                              .toString()
                                              .replaceFirst('Exception: ', '');
                                          isSaving = false;
                                        });
                                      }
                                    },
                              style: FilledButton.styleFrom(
                                backgroundColor: Brand.sand,
                                foregroundColor: Brand.ink,
                                disabledBackgroundColor:
                                    Brand.sand.withValues(alpha: 0.4),
                              ),
                              child: isSaving
                                  ? const SizedBox(
                                      height: 20,
                                      width: 20,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: Brand.ink,
                                      ),
                                    )
                                  : Text(
                                      tr('profile.save'),
                                      style: GoogleFonts.manrope(
                                        fontWeight: FontWeight.w700,
                                        fontSize: 15,
                                      ),
                                    ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        );
      },
    ).whenComplete(() {
      fullNameController.dispose();
      bioController.dispose();
      avatarUrlController.dispose();
    });
  }
  
  // Copy public key to clipboard (always compressed)
  Future<void> _copyPublicKey(BuildContext context) async {
    final keyToCopy = _getCompressedPublicKey(_profile.publicKey);
    
    await Clipboard.setData(ClipboardData(text: keyToCopy));
    
    if (!context.mounted) return;
    
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Row(
          children: [
            const Icon(Icons.check_circle, color: Colors.white, size: 20),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    tr('profile.keyCopied'),
                    style: TextStyle(fontWeight: FontWeight.bold),
                  ),
                  Text(
                    tr('profile.keyCopiedNote'),
                    style: TextStyle(fontSize: 12, color: Colors.white.withOpacity(0.9)),
                  ),
                ],
              ),
            ),
          ],
        ),
        backgroundColor: Colors.green,
        duration: const Duration(seconds: 3),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      ),
    );
  }
  
  // Handle logout process
  Future<void> _handleLogout() async {
    try {
      // Show logout options dialog
      final logoutChoice = await showDialog<String>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(tr('logout.title')),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(tr('logout.choose')),
              const SizedBox(height: 12),
              Text(tr('logout.normalNote')),
              Text(tr('logout.completeNote')),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(null),
              child: Text(tr('common.cancel')),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop('normal'),
              style: TextButton.styleFrom(foregroundColor: Colors.orange),
              child: Text(tr('logout.normal')),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop('complete'),
              style: TextButton.styleFrom(foregroundColor: Colors.red),
              child: Text(tr('logout.complete')),
            ),
          ],
        ),
      );

      if (logoutChoice == null || !mounted) return;

      // Show loading indicator
      showDialog(
        context: context,
        barrierDismissible: false,
        builder: (context) => const Center(
          child: CircularProgressIndicator(),
        ),
      );

      // Perform logout using AuthService
      final success = logoutChoice == 'complete' 
          ? await _authService.completeLogout()
          : await _authService.logout();
      
      if (!mounted) return;
      
      // Close loading dialog
      Navigator.of(context).pop();
      
      if (success) {
        // Show success message
        final message = logoutChoice == 'complete'
            ? tr('logout.completeDone')
            : tr('logout.done');
        
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Row(
              children: [
                const Icon(Icons.check_circle, color: Colors.white, size: 20),
                const SizedBox(width: 8),
                Expanded(child: Text(message)),
              ],
            ),
            backgroundColor: Colors.green,
            duration: const Duration(seconds: 3),
          ),
        );
        
        // Navigate to login screen
        context.go(AppRoutes.login);
      } else {
        // Show error message
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Row(
              children: [
                const Icon(Icons.error, color: Colors.white, size: 20),
                const SizedBox(width: 8),
                Text(tr('logout.failed')),
              ],
            ),
            backgroundColor: Colors.red,
            duration: const Duration(seconds: 3),
          ),
        );
      }
    } catch (e) {
      if (!mounted) return;
      
      // Close loading dialog if still showing
      Navigator.of(context).pop();
      
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Row(
            children: [
              const Icon(Icons.error, color: Colors.white, size: 20),
              const SizedBox(width: 8),
              Expanded(child: Text(tr('logout.error', {'e': '$e'}))),
            ],
          ),
          backgroundColor: Colors.red,
          duration: const Duration(seconds: 3),
        ),
      );
    }
  }
  
  String _formatBirthday(String? raw) {
    if (raw == null || raw.trim().isEmpty) return '—';
    try {
      final date = DateTime.parse(raw);
      if (appLang.value == AppLang.vi) {
        return '${date.day.toString().padLeft(2, '0')}/${date.month.toString().padLeft(2, '0')}/${date.year}';
      }
      const months = [
        'January', 'February', 'March', 'April', 'May', 'June',
        'July', 'August', 'September', 'October', 'November', 'December',
      ];
      return '${months[date.month - 1]} ${date.day}, ${date.year}';
    } catch (_) {
      return raw.split('T').first;
    }
  }

  @override
  Widget build(BuildContext context) => AppLangBuilder(builder: _build);

  Widget _build(BuildContext context) {
    final displayName =
        _profile.fullName ?? _profile.email ?? 'Local User';
    final initial = displayName.trim().isNotEmpty
        ? displayName.trim()[0].toUpperCase()
        : 'D';

    return Scaffold(
      backgroundColor: Brand.ink,
      appBar: AppBar(
        backgroundColor: Brand.ink,
        elevation: 0,
        scrolledUnderElevation: 0,
        title: Text(
          tr('nav.profile'),
          style: GoogleFonts.syne(
            color: Brand.text,
            fontWeight: FontWeight.w700,
          ),
        ),
        automaticallyImplyLeading: false,
        leading: AppLayout.isDesktop(context)
            ? null
            : IconButton(
                icon: const Icon(Icons.arrow_back_rounded, color: Brand.text),
                onPressed: () => context.go(AppRoutes.localUserHome, extra: _profile),
              ),
        bottom: const PreferredSize(
          preferredSize: Size.fromHeight(1),
          child: Divider(height: 1, thickness: 1, color: DeltaniumTheme.dividerDark),
        ),
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 32),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Container(
                      height: 120,
                      decoration: BoxDecoration(
                        borderRadius: const BorderRadius.vertical(
                          bottom: Radius.circular(16),
                        ),
                        gradient: LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: [
                            Brand.mossDeep.withValues(alpha: 0.85),
                            Brand.inkSoft,
                            Brand.panel,
                          ],
                        ),
                        border: Border.all(color: Brand.line),
                      ),
                    ),
                    Positioned(
                      left: 16,
                      bottom: -36,
                      child: Container(
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(color: Brand.ink, width: 4),
                        ),
                        child: CircleAvatar(
                          radius: 42,
                          backgroundImage: _profile.avatarUrl != null &&
                                  _profile.avatarUrl!.isNotEmpty
                              ? NetworkImage(_profile.avatarUrl!)
                              : null,
                          backgroundColor: Brand.panel,
                          child: _profile.avatarUrl == null ||
                                  _profile.avatarUrl!.isEmpty
                              ? Text(
                                  initial,
                                  style: GoogleFonts.syne(
                                    color: Brand.sand,
                                    fontSize: 28,
                                    fontWeight: FontWeight.w800,
                                  ),
                                )
                              : null,
                        ),
                      ),
                    ),
                    Positioned(
                      right: 16,
                      bottom: 12,
                      child: OutlinedButton(
                        onPressed: _showEditProfileDialog,
                        style: OutlinedButton.styleFrom(
                          foregroundColor: Brand.text,
                          side: const BorderSide(color: Brand.line),
                          backgroundColor: Brand.ink.withValues(alpha: 0.55),
                        ),
                        child: Text(tr('profile.edit')),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 52),
                Text(
                  displayName,
                  style: GoogleFonts.syne(
                    fontSize: 24,
                    fontWeight: FontWeight.w800,
                    color: Brand.text,
                  ),
                ),
                if ((_profile.dateOfBirth ?? '').trim().isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Row(
                      children: [
                        const Icon(Icons.cake_outlined, size: 16, color: Brand.muted),
                        const SizedBox(width: 6),
                        Text(
                          _formatBirthday(_profile.dateOfBirth),
                          style: GoogleFonts.manrope(color: Brand.muted, fontSize: 14),
                        ),
                      ],
                    ),
                  ),
                if ((_profile.bio ?? '').isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Text(
                    _profile.bio!,
                    style: GoogleFonts.manrope(
                      fontSize: 14,
                      height: 1.45,
                      color: Brand.text,
                    ),
                  ),
                ],
                const SizedBox(height: 20),
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: Brand.panel,
                    borderRadius: BorderRadius.circular(Brand.radius + 6),
                    border: Border.all(color: Brand.line),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Icon(Icons.key_rounded, size: 18, color: Brand.sand),
                          const SizedBox(width: 8),
                          Text(
                            tr('profile.publicKey'),
                            style: GoogleFonts.manrope(
                              fontWeight: FontWeight.w700,
                              fontSize: 14,
                              color: Brand.text,
                            ),
                          ),
                          const Spacer(),
                          IconButton(
                            onPressed: () => _copyPublicKey(context),
                            icon: const Icon(Icons.copy_rounded, size: 18, color: Brand.sand),
                            tooltip: tr('profile.copyKey'),
                            visualDensity: VisualDensity.compact,
                          ),
                        ],
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(
                          color: Brand.moss.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(Brand.radius),
                          border: Border.all(color: Brand.moss.withValues(alpha: 0.35)),
                        ),
                        child: Text(
                          tr('profile.keyFormat'),
                          style: GoogleFonts.manrope(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: Brand.moss,
                          ),
                        ),
                      ),
                      const SizedBox(height: 10),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: Brand.inkSoft,
                          borderRadius: BorderRadius.circular(Brand.radius),
                        ),
                        child: Text(
                          _getCompressedPublicKey(_profile.publicKey),
                          style: GoogleFonts.manrope(
                            fontSize: 12,
                            height: 1.4,
                            color: Brand.text,
                          ),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        tr('profile.keyNote'),
                        style: GoogleFonts.manrope(
                          fontSize: 12,
                          height: 1.4,
                          color: Brand.muted,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 24),
                _sectionTitle(tr('profile.wallet')),
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: Brand.panel,
                    borderRadius: BorderRadius.circular(Brand.radius + 6),
                    border: Border.all(color: Brand.line),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              _walletLoading ? tr('common.loading') : DFormat.exact(_dBalance ?? 0),
                              style: GoogleFonts.syne(
                                fontSize: 28,
                                fontWeight: FontWeight.w800,
                                color: Brand.sand,
                              ),
                            ),
                          ),
                          IconButton(
                            tooltip: tr('common.refresh'),
                            onPressed: _walletLoading ? null : _loadWallet,
                            icon: const Icon(Icons.refresh_rounded, color: Brand.muted),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Text(
                        tr('profile.walletNote'),
                        style: GoogleFonts.manrope(color: Brand.muted, fontSize: 12, height: 1.4),
                      ),
                      RenewalWarning(margin: const EdgeInsets.only(top: 12), onTopUp: _showTopUpDialog),
                      _usageSummary(),
                      const SizedBox(height: 16),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          FilledButton.icon(
                            onPressed: _showTopUpDialog,
                            icon: const Icon(Icons.add_rounded, size: 18),
                            label: Text(tr('profile.topup')),
                            style: FilledButton.styleFrom(
                              backgroundColor: Brand.sand,
                              foregroundColor: Brand.ink,
                            ),
                          ),
                          OutlinedButton.icon(
                            onPressed: () => showMyTopUps(context),
                            icon: const Icon(Icons.receipt_long_rounded, size: 18),
                            label: Text(tr('topup.list.title')),
                            style: OutlinedButton.styleFrom(
                              foregroundColor: Brand.text,
                              side: const BorderSide(color: Brand.line),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 24),
                _sectionTitle(tr('profile.creator')),
                const SizedBox(height: 4),
                Text(
                  tr('profile.creatorNote'),
                  style: GoogleFonts.manrope(color: Brand.muted, fontSize: 12, height: 1.4),
                ),
                const SizedBox(height: 12),
                _settingsGroup([
                  _settingsTile(
                    icon: Icons.workspace_premium_outlined,
                    title: tr('profile.plan.title'),
                    value: _planValue(),
                    onTap: _showPlanDialog,
                  ),
                  _settingsTile(
                    icon: Icons.speed_rounded,
                    title: tr('profile.cap.button'),
                    value: tr('profile.cap.sub'),
                    onTap: _showEgressCapDialog,
                  ),
                  _settingsTile(
                    icon: Icons.account_balance_outlined,
                    title: tr('profile.redeem.title'),
                    value: tr('profile.redeem.sub'),
                    onTap: _showRedeemDialog,
                  ),
                ]),
                const SizedBox(height: 24),
                _sectionTitle(tr('profile.security')),
                const SizedBox(height: 12),
                _settingsGroup([
                  _settingsTile(
                    icon: _pqPublished == true ? Icons.verified_user_outlined : Icons.shield_outlined,
                    title: tr('pq.title'),
                    value: _pqPublished == null || _pqBusy
                        ? tr('pq.checking')
                        : tr(_pqPublished! ? 'pq.on' : 'pq.off'),
                    onTap: _showPqDialog,
                  ),
                  _settingsTile(
                    icon: Icons.key_rounded,
                    title: tr('rotate.title'),
                    value: tr('rotate.sub'),
                    onTap: _showRotateDialog,
                  ),
                ]),
                const SizedBox(height: 28),
                OutlinedButton.icon(
                  onPressed: _handleLogout,
                  icon: const Icon(Icons.logout_rounded, color: Brand.danger),
                  label: Text(
                    tr('logout.normal'),
                    style: GoogleFonts.manrope(
                      color: Brand.danger,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  style: OutlinedButton.styleFrom(
                    side: BorderSide(color: Brand.danger.withValues(alpha: 0.35)),
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    minimumSize: const Size.fromHeight(48),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _sectionTitle(String text) => Text(
        text,
        style: GoogleFonts.syne(fontSize: 18, fontWeight: FontWeight.w700, color: Brand.text),
      );

  /// The current subscription price, or "off".
  String _planValue() {
    final plan = _usage?['plan'] as Map<String, dynamic>?;
    final price = plan?['pricePerMonthD'] as num?;
    if (plan == null || plan['active'] != true || price == null || price <= 0) return tr('profile.plan.off');
    return tr('profile.usage.planShort', {'d': DFormat.d(price)});
  }

  Widget _settingsGroup(List<Widget> tiles) => Container(
        decoration: BoxDecoration(
          color: Brand.panel,
          borderRadius: BorderRadius.circular(Brand.radius + 6),
          border: Border.all(color: Brand.line),
        ),
        child: Column(
          children: [
            for (var i = 0; i < tiles.length; i++) ...[
              if (i > 0) const Divider(height: 1, thickness: 1, color: Brand.line),
              tiles[i],
            ],
          ],
        ),
      );

  Widget _settingsTile({
    required IconData icon,
    required String title,
    required String value,
    required VoidCallback onTap,
  }) =>
      ListTile(
        onTap: onTap,
        leading: Icon(icon, color: Brand.sand),
        title: Text(title, style: GoogleFonts.manrope(color: Brand.text, fontWeight: FontWeight.w600)),
        subtitle: Text(value, style: GoogleFonts.manrope(color: Brand.muted, fontSize: 12)),
        trailing: const Icon(Icons.chevron_right_rounded, color: Brand.muted),
      );
} 