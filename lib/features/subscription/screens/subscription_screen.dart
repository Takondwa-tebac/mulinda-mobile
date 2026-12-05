import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/network/api_exception.dart';
import '../../../core/router/routes.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/semantic_colors.dart';
import '../../auth/providers/auth_controller.dart';
import '../../referral/data/referral_repository.dart';
import '../data/subscription_models.dart';
import '../data/subscription_repository.dart';
import '../widgets/paywall_sheet.dart';
import '../widgets/top_up_card.dart';
import '../checkout_flow.dart';

class SubscriptionScreen extends ConsumerStatefulWidget {
  const SubscriptionScreen({super.key});

  @override
  ConsumerState<SubscriptionScreen> createState() => _SubscriptionScreenState();
}

class _SubscriptionScreenState extends ConsumerState<SubscriptionScreen> {
  String? _resuming;
  int _currentPage = 1;
  bool _isLoadingMore = false;
  bool _hasMorePages = true;

  Future<void> _refresh() async {
    setState(() {
      _currentPage = 1;
      _hasMorePages = true;
    });
    ref.invalidate(invoicesProvider);
    await ref.read(authControllerProvider.notifier).refresh();
    await ref.read(invoicesProvider((status: null, page: 1)).future);
  }

  Future<void> _loadMoreInvoices() async {
    if (_isLoadingMore || !_hasMorePages) return;

    setState(() => _isLoadingMore = true);
    try {
      final nextPage = _currentPage + 1;
      final moreInvoices = await ref
          .read(subscriptionRepositoryProvider)
          .invoices(status: null, page: nextPage);

      if (moreInvoices.length < 10) {
        setState(() => _hasMorePages = false);
      }

      setState(() => _currentPage = nextPage);
    } finally {
      setState(() => _isLoadingMore = false);
    }
  }

  /// Reopen checkout for a pending/failed invoice and re-verify on return.
  Future<void> _completePayment(InvoiceModel invoice) async {
    setState(() => _resuming = invoice.id);
    try {
      // No stored URL (rare) — regenerate a fresh checkout for the same period.
      final target = invoice.checkoutUrl != null
          ? invoice
          : await ref.read(subscriptionRepositoryProvider).checkout(invoice.period);
      if (!mounted) return;
      final outcome = await runCheckout(context, ref, target);
      if (!mounted) return;
      if (outcome != null) {
        announceCheckoutOutcome(context, outcome, onRetry: () => _completePayment(invoice));
      }
      await _refresh();
    } on ApiException catch (e) {
      _snack(e.displayMessage, error: true);
    } finally {
      if (mounted) setState(() => _resuming = null);
    }
  }

  void _snack(String msg, {bool error = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(msg),
          backgroundColor: error ? Theme.of(context).colorScheme.error : null,
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    final sub =
        ref.watch(currentUserProvider)?.subscription ??
        const SubscriptionInfo.none();
    final invoicesAsync = ref.watch(
      invoicesProvider((status: null, page: _currentPage)),
    );

    return Scaffold(
      appBar: AppBar(title: Text('subscription.title'.tr())),
      body: SafeArea(
        child: RefreshIndicator(
          onRefresh: _refresh,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 40),
            children: [
              _StatusCard(sub: sub, onSubscribe: () => showPaywall(context, surface: 'subscription_screen')),
              const TopUpCard(surface: 'subscription_screen', margin: EdgeInsets.only(top: AppSpacing.lg)),
              if (ref.watch(referralEnabledProvider)) ...[
                const SizedBox(height: AppSpacing.lg),
                Card(
                  clipBehavior: Clip.antiAlias,
                  child: ListTile(
                    key: const ValueKey('subscription-invite'),
                    leading: Icon(Icons.card_giftcard_outlined, color: context.semantic.brandInk),
                    title: Text('referral.entryTitle'.tr()),
                    subtitle: Text('referral.entrySub'.tr()),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => context.push(Routes.referral),
                  ),
                ),
              ],
              const SizedBox(height: 24),
              Text(
                'subscription.invoices'.tr(),
                style: Theme.of(context).textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                  color: Theme.of(context).colorScheme.primary,
                ),
              ),
              const SizedBox(height: 8),
              invoicesAsync.when(
                loading: () => const Padding(
                  padding: EdgeInsets.symmetric(vertical: 40),
                  child: Center(child: CircularProgressIndicator()),
                ),
                error: (e, _) => _ErrorBlock(
                  message: e is ApiException ? e.displayMessage : e.toString(),
                  onRetry: () => ref.invalidate(invoicesProvider),
                ),
                data: (invoices) => invoices.isEmpty
                    ? Padding(
                        padding: const EdgeInsets.symmetric(vertical: 32),
                        child: Text(
                          'subscription.noInvoices'.tr(),
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.onSurfaceVariant,
                          ),
                        ),
                      )
                    : Column(
                        children: [
                          ...invoices
                              .map(
                                (inv) => _InvoiceTile(
                                  invoice: inv,
                                  resuming: _resuming == inv.id,
                                  onTap: () => _onInvoiceTap(inv),
                                ),
                              )
                              .toList(),
                          if (_hasMorePages)
                            Padding(
                              padding: const EdgeInsets.only(top: 16),
                              child: _isLoadingMore
                                  ? const Center(
                                      child: CircularProgressIndicator(),
                                    )
                                  : TextButton(
                                      onPressed: _loadMoreInvoices,
                                      child: Text('See More'),
                                    ),
                          ),
                        ],
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _onInvoiceTap(InvoiceModel inv) {
    if (inv.isPaid) {
      context.push(Routes.receipt, extra: inv);
    } else if (inv.isResumable) {
      _completePayment(inv);
    }
  }
}

class _StatusCard extends StatelessWidget {
  const _StatusCard({required this.sub, required this.onSubscribe});

  final SubscriptionInfo sub;
  final VoidCallback onSubscribe;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    return Card(
      color: sub.active
          ? scheme.primaryContainer
          : scheme.surfaceContainerHighest,
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  sub.active ? Icons.verified : Icons.lock_open_outlined,
                  color: sub.active
                      ? scheme.onPrimaryContainer
                      : scheme.primary,
                ),
                const SizedBox(width: 10),
                Text(
                  sub.active
                      ? (sub.isTrial
                            ? 'subscription.trialActive'.tr()
                            : '${sub.planLabel ?? ''} · ${'subscription.active'.tr()}')
                      : 'subscription.free'.tr(),
                  style: TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 16,
                    color: sub.active
                        ? scheme.onPrimaryContainer
                        : scheme.onSurface,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              sub.active && sub.endsAt != null
                  ? '${'subscription.renewsOrEnds'.tr()} ${_fmtDate(sub.endsAt!)}'
                  : 'subscription.freeBlurb'.tr(),
              style: TextStyle(
                color: sub.active
                    ? scheme.onPrimaryContainer.withValues(alpha: 0.85)
                    : scheme.onSurfaceVariant,
                fontSize: 13,
              ),
            ),
            const SizedBox(height: 16),
            // SMS counter for free tier users
            if (!sub.active) ...[
              _SmsCounterCard(sub: sub),
              const SizedBox(height: 16),
            ],
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: onSubscribe,
                icon: const Icon(Icons.workspace_premium),
                label: Text(
                  sub.active
                      ? 'subscription.extend'.tr()
                      : sub.trialAvailable == true
                      ? (sub.trialDays == null
                            ? 'upgrade.trial.startNoDays'.tr()
                            : 'upgrade.trial.startDays'.tr(namedArgs: {'days': '${sub.trialDays}'}))
                      : 'subscription.subscribe'.tr(),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _fmtDate(DateTime d) {
    final l = d.toLocal();
    return '${l.day}/${l.month}/${l.year}';
  }
}

class _SmsCounterCard extends StatelessWidget {
  const _SmsCounterCard({required this.sub});

  final SubscriptionInfo sub;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final smsCapture = sub.smsCapture;

    if (smsCapture == null || !smsCapture.isLimited) {
      return const SizedBox.shrink();
    }

    return Card(
      color: scheme.surfaceContainerHighest,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  Icons.sms_outlined,
                  color: scheme.primary,
                  size: 20,
                ),
                const SizedBox(width: 8),
                Text(
                  'subscription.sms.cardTitle'.tr(),
                  style: TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 14,
                    color: scheme.onSurface,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            LinearProgressIndicator(
              value: smsCapture.usagePercentage / 100,
              backgroundColor: scheme.outlineVariant,
              valueColor: AlwaysStoppedAnimation<Color>(
                smsCapture.usagePercentage >= 90
                    ? scheme.error
                    : scheme.primary,
              ),
            ),
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  'subscription.sms.usedOf'.tr(namedArgs: {'used': '${smsCapture.used}', 'limit': '${smsCapture.limit}'}),
                  style: TextStyle(
                    fontSize: 12,
                    color: scheme.onSurfaceVariant,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                Text(
                  '${smsCapture.usagePercentage.toStringAsFixed(0)}%',
                  style: TextStyle(
                    fontSize: 12,
                    color: smsCapture.usagePercentage >= 90
                        ? scheme.error
                        : scheme.primary,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
            if (smsCapture.remaining <= 2) ...[
              const SizedBox(height: 8),
              Text(
                smsCapture.remaining == 0
                    ? (smsCapture.resetsAt == null
                        ? 'subscription.sms.usedUp'.tr()
                        : 'subscription.sms.usedUpUntil'.tr(namedArgs: {
                            'date': DateFormat('d MMMM', context.locale.languageCode).format(smsCapture.resetsAt!),
                          }))
                    : 'subscription.sms.remaining'.tr(namedArgs: {
                        'remaining': '${smsCapture.remaining}',
                        'limit': '${smsCapture.limit}',
                      }),
                style: TextStyle(
                  fontSize: 11,
                  color: scheme.error,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _InvoiceTile extends StatelessWidget {
  const _InvoiceTile({
    required this.invoice,
    required this.resuming,
    required this.onTap,
  });

  final InvoiceModel invoice;
  final bool resuming;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final (color, label, icon) = _statusVisual(context, invoice.status);

    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      clipBehavior: Clip.antiAlias,
      child: ListTile(
        onTap: (invoice.isPaid || invoice.isResumable) && !resuming
            ? onTap
            : null,
        leading: CircleAvatar(
          backgroundColor: color.withValues(alpha: 0.15),
          foregroundColor: color,
          child: Icon(icon, size: 18),
        ),
        title: Text(
          '${invoice.periodLabel} · ${invoice.amount.formatted}',
          style: const TextStyle(fontWeight: FontWeight.w600),
        ),
        subtitle: Text(
          invoice.createdAt != null ? _fmtDate(invoice.createdAt!) : label,
          style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 12),
        ),
        trailing: resuming
            ? const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2.5),
              )
            : invoice.isResumable
            ? TextButton(
                onPressed: onTap,
                child: Text('subscription.complete'.tr()),
              )
            : invoice.isPaid
            ? Icon(Icons.receipt_long_outlined, color: scheme.onSurfaceVariant)
            : _Chip(label: label, color: color),
      ),
    );
  }

  (Color, String, IconData) _statusVisual(BuildContext context, String status) {
    final scheme = Theme.of(context).colorScheme;
    return switch (status) {
      'paid' => (
        scheme.primary,
        'subscription.statusPaid'.tr(),
        Icons.check_circle,
      ),
      'comped' => (
        scheme.tertiary,
        'subscription.statusGift'.tr(),
        Icons.card_giftcard,
      ),
      'pending' => (
        Colors.orange,
        'subscription.statusPending'.tr(),
        Icons.schedule,
      ),
      'failed' => (
        scheme.error,
        'subscription.statusFailed'.tr(),
        Icons.error_outline,
      ),
      'cancelled' => (
        scheme.onSurfaceVariant,
        'subscription.statusCancelled'.tr(),
        Icons.cancel_outlined,
      ),
      _ => (scheme.onSurfaceVariant, status, Icons.receipt_long_outlined),
    };
  }

  String _fmtDate(DateTime d) {
    final l = d.toLocal();
    return '${l.day}/${l.month}/${l.year}';
  }
}

class _Chip extends StatelessWidget {
  const _Chip({required this.label, required this.color});
  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: color,
          fontSize: 11,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}

class _ErrorBlock extends StatelessWidget {
  const _ErrorBlock({required this.message, required this.onRetry});
  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 32),
      child: Column(
        children: [
          const Icon(Icons.wifi_off_outlined, size: 40),
          const SizedBox(height: 12),
          Text(message, textAlign: TextAlign.center),
          const SizedBox(height: 12),
          OutlinedButton(onPressed: onRetry, child: Text('common.retry'.tr())),
        ],
      ),
    );
  }
}
