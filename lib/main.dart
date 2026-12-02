import 'dart:async';

import 'package:app_links/app_links.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_crashlytics/firebase_crashlytics.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'core/analytics/analytics.dart';
import 'core/localization/ny_localizations.dart';
import 'core/notifications/in_app_banner.dart';
import 'core/notifications/notification_service.dart';
import 'core/notifications/push_service.dart';
import 'core/router/app_router.dart';
import 'core/router/routes.dart';
import 'core/offline/offline_prefetch.dart';
import 'core/offline/offline_status.dart';
import 'core/offline/offline_mode.dart';
import 'core/offline/prefs.dart';
import 'core/offline/trusted_clock.dart';
import 'core/offline/offline_sync_runner.dart';
import 'core/security/app_lock.dart';
import 'core/security/screenshot_protection.dart';
import 'features/capture/data/receipt_outbox.dart';
import 'features/capture/data/sms_auto_capture.dart';
import 'features/capture/data/sms_background_sync.dart';
import 'features/capture/data/sms_manual_scanner.dart';
import 'features/capture/data/sms_outbox.dart';
import 'core/theme/app_theme.dart';
import 'core/theme/theme_mode_controller.dart';
import 'features/auth/providers/auth_controller.dart';
import 'features/insights/data/insights_repository.dart';
import 'features/referral/data/referral_capture.dart';
import 'features/home_widget/today_widget_sync.dart';
import 'firebase_options.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await EasyLocalization.ensureInitialized();
  try {
    // iOS reads its config from GoogleService-Info.plist (added in Xcode), so it
    // needs no generated options; other platforms use firebase_options.dart.
    await Firebase.initializeApp(
      options: !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS
          ? null
          : DefaultFirebaseOptions.currentPlatform,
    );
    _reportCrashes();
  } catch (e) {
    // Expected only where Firebase is not configured (desktop dev). On a phone
    // this means no push, crash reports or on-device receipt scanning, as in
    // 1.3.0 when R8 stripped Crashlytics; see android/app/proguard-rules.pro.
    debugPrint('Firebase unavailable: $e');
  }
  await NotificationService.init();
  final prefs = await SharedPreferences.getInstance();
  TrustedClock.observeDevice(prefs);
  await SmsBackgroundSync.init();

  // Resume automatic SMS capture if the user previously opted in. No-op when
  // disabled, unsupported, or signed out.
  unawaited(SmsAutoCapture.instance.maybeStart());

  // Catch missed SMS on app open. Only runs for users who opted in to
  // auto-capture, never prompts, and only reads inbox messages after the
  // server-side baseline, so existing users never get history re-imported.
  // Anything captured while offline is synced first.
  unawaited(SmsManualScanner.instance.scanFinancialSms());

  runApp(
    EasyLocalization(
      supportedLocales: const [Locale('ny'), Locale('en')],
      path: 'assets/translations',
      fallbackLocale: const Locale('en'),
      startLocale: const Locale('en'), // English is the default language.
      child: ProviderScope(
        overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
        child: const MulindaApp(),
      ),
    ),
  );
}

/// Send uncaught errors to Crashlytics: Flutter framework errors (build,
/// layout, paint) and anything thrown outside it (async gaps, platform
/// channels). Debug builds keep collection off so local crashes stay local.
void _reportCrashes() {
  final crashlytics = FirebaseCrashlytics.instance;
  unawaited(crashlytics.setCrashlyticsCollectionEnabled(!kDebugMode));
  FlutterError.onError = (details) {
    FlutterError.presentError(details);
    crashlytics.recordFlutterFatalError(details);
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    crashlytics.recordError(error, stack, fatal: true);
    return true;
  };
}

class MulindaApp extends ConsumerStatefulWidget {
  const MulindaApp({super.key});

  @override
  ConsumerState<MulindaApp> createState() => _MulindaAppState();
}

class _MulindaAppState extends ConsumerState<MulindaApp> with WidgetsBindingObserver {
  final _appLinks = AppLinks();
  StreamSubscription<Uri>? _linkSub;
  ProviderSubscription<AuthState>? _authSub;
  Uri? _pendingLink;
  Timer? _outboxTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // The moment a connection comes back, sync what was queued offline.
    ref.listenManual(isOnlineProvider, (prev, next) {
      if (next.valueOrNull == true && prev?.valueOrNull != true) {
        _flushOutbox();
        _refreshOfflineData();
      }
    });
    // While the app is open, retry queued (offline-captured) SMS every 2 min.
    _outboxTimer = Timer.periodic(const Duration(minutes: 2), (_) => _flushOutbox());
    // Re-try a pending deep link, and register the FCM token, once auth resolves.
    _authSub = ref.listenManual(authControllerProvider, (_, next) {
      if (next.status != AuthStatus.unknown) _flushPendingLink();
      if (next.status == AuthStatus.authenticated) {
        PushService.instance.registerToken(ref);
        _refreshOfflineData();
        _claimReferral();
        ref.read(todayWidgetSyncProvider).schedule(Duration.zero);
      } else if (next.status == AuthStatus.unauthenticated) {
        unawaited(ref.read(todayWidgetSyncProvider).clear());
      }
    });
    _initDeepLinks();
    _checkInstallReferrer();
    PushService.instance.init(ref);
    // Once per app start, while the app is in the foreground.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Analytics.track('app_opened', {'locale': context.locale.languageCode});
    });
  }

  Future<void> _initDeepLinks() async {
    try {
      final initial = await _appLinks.getInitialLink();
      if (initial != null) _onLink(initial);
    } catch (_) {
      // No initial link / unsupported platform.
    }
    _linkSub = _appLinks.uriLinkStream.listen(_onLink, onError: (_) {});
  }

  PendingReferralStore get _referrals => PendingReferralStore(ref.read(sharedPreferencesProvider));

  /// First launch after a Play Store install from an invite: keep the code.
  Future<void> _checkInstallReferrer() async {
    await ReferralCapture.checkInstallReferrer(_referrals);
    _claimReferral();
  }

  /// Already signed in when an invite code arrived: claim it now.
  void _claimReferral() {
    if (!mounted) return;
    unawaited(ReferralCapture.claimPending(ProviderScope.containerOf(context, listen: false), _referrals));
  }

  void _onLink(Uri uri) {
    // An invite link (https://<domain>/i/{code}): keep the code for sign-up.
    final referral = referralCodeFromUri(uri);
    if (referral != null) {
      unawaited(_referrals.save(referral).then((_) => _claimReferral()));
      return;
    }
    final isReset = uri.host == 'reset-password' || uri.pathSegments.contains('reset-password');
    if (isReset) {
      _pendingLink = uri;
      _flushPendingLink();
    }
  }

  void _flushPendingLink() {
    final uri = _pendingLink;
    if (uri == null) return;
    if (ref.read(authControllerProvider).status == AuthStatus.unknown) return; // wait for splash
    _pendingLink = null;

    final target = Uri(
      path: Routes.resetPassword,
      queryParameters: {
        'token': uri.queryParameters['token'] ?? '',
        'email': uri.queryParameters['email'] ?? '',
      },
    ).toString();
    WidgetsBinding.instance.addPostFrameCallback((_) => ref.read(routerProvider).go(target));
  }

  /// Keep the data saved for offline use fresh (offline mode on, signed in, and
  /// the saved copy is more than a couple of hours old).
  void _refreshOfflineData() {
    if (ref.read(currentUserProvider) == null) return;
    unawaited(ref.read(offlinePrefetchProvider.notifier).start());
  }

  /// Send everything captured or changed offline: queued edits first (they can
  /// depend on one another), then SMS.
  Future<void> _flushOutbox() async {
    try {
      if (!mounted) return;
      await runMutationSync(ProviderScope.containerOf(context));
      if (await SmsOutbox.instance.pendingCount() > 0) {
        await SmsOutbox.instance.flush();
      }
      if (await ReceiptOutbox.instance.pendingCount() > 0) {
        await ReceiptOutbox.instance.flush();
      }
    } catch (_) {}
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      // Note the phone's time (it only ever moves the trusted value forward) and
      // re-check whether offline mode is still allowed.
      TrustedClock.observeDevice(ref.read(sharedPreferencesProvider));
      ref.invalidate(offlineModeProvider);
      _flushOutbox();
      _refreshOfflineData();
      ref.read(todayWidgetSyncProvider).schedule();
      // Settings an admin changed meanwhile (screenshots, entitlements).
      if (ref.read(currentUserProvider) != null) {
        unawaited(ref.read(authControllerProvider.notifier).refresh());
        // Notifications that arrived meanwhile (a push is not always delivered
        // to the open app), so the Home bell's unread badge is current.
        ref.invalidate(unreadInsightsCountProvider);
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _outboxTimer?.cancel();
    _linkSub?.cancel();
    _authSub?.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final router = ref.watch(routerProvider);
    final themeMode = ref.watch(themeModeProvider);

    return MaterialApp.router(
      title: 'Mulinda',
      // Lets a push that arrives in the foreground show a banner over any screen.
      scaffoldMessengerKey: rootMessengerKey,
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light,
      darkTheme: AppTheme.dark,
      themeMode: themeMode,
      localizationsDelegates: [
        ...context.localizationDelegates,
        const NyMaterialLocalizations(),
        const NyCupertinoLocalizations(),
      ],
      supportedLocales: context.supportedLocales,
      locale: context.locale,
      routerConfig: router,
      builder: (context, child) => AppLock(
        child: ScreenshotGuard(child: child ?? const SizedBox.shrink()),
      ),
    );
  }
}
