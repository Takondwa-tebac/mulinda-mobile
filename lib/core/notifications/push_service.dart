import 'dart:async';

import 'package:dio/dio.dart';
import 'package:firebase_crashlytics/firebase_crashlytics.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, debugPrint, defaultTargetPlatform;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/insights/data/insights_repository.dart';
import '../../features/onboarding/first_run.dart';
import '../../features/auth/providers/auth_controller.dart';
import '../../features/capture/data/inbox_repository.dart';
import '../../features/subscription/data/subscription_repository.dart';
import '../device/device_id.dart';
import '../network/dio_client.dart';
import '../router/routes.dart';
import 'in_app_banner.dart';
import 'notification_router.dart';

/// Firebase Cloud Messaging: foreground display, tap-to-open, and device-token
/// registration (which happens once the user is authenticated, since the
/// /v1/devices endpoint is protected).
class PushService {
  PushService._();
  static final instance = PushService._();

  bool _wired = false;

  /// Wire message listeners once. Best-effort — never throws.
  Future<void> init(WidgetRef ref) async {
    if (_wired) return;
    _wired = true;
    try {
      // The permission itself is asked later (see [requestPermission]), not
      // on the very first launch before the app has shown any value.
      final fm = FirebaseMessaging.instance;

      // Foreground: Android shows no system notification for an FCM message
      // while the app is open, so show an in-app banner (not a second, local
      // notification) with "View", and refresh the relevant data.
      FirebaseMessaging.onMessage.listen((m) {
        final n = m.notification;
        final title = n?.title ?? m.data['title']?.toString();
        if (title != null && title.isNotEmpty) {
          showPushBanner(
            title: title,
            body: n?.body ?? m.data['body']?.toString(),
            onView: () => NotificationRouter.instance.open(ref, m.data),
          );
        }
        _refreshFromData(ref, m.data);
      });

      // Background tap: route to the correct screen.
      FirebaseMessaging.onMessageOpenedApp.listen(
        (m) => _navigate(ref, m.data),
      );

      // Cold-start tap.
      final initial = await fm.getInitialMessage();
      if (initial != null) _navigate(ref, initial.data);

      fm.onTokenRefresh.listen((t) => _registerToken(ref, t));
    } catch (_) {
      // FCM unavailable (no Google Play services / unsupported platform).
    }
  }

  /// Ask to show notifications. Best-effort; a no-op once answered.
  Future<void> requestPermission() async {
    try {
      await FirebaseMessaging.instance.requestPermission().timeout(_firebaseTimeout);
    } catch (e, s) {
      _report(e, s, 'requestPermission');
    }
  }

  /// Register this device's FCM token with the backend. Call when authenticated.
  /// On a restored session the notification permission is asked here; right
  /// after a sign in it waits until the first-run journey has shown the user
  /// their money (see FirstImportScreen). It runs again each time the profile
  /// loads (app start and every return to the app), so a failure is retried.
  Future<void> registerToken(WidgetRef ref) async {
    if (!ref.read(firstRunProvider).started) await requestPermission();
    try {
      final token = await FirebaseMessaging.instance.getToken().timeout(_firebaseTimeout);
      if (token != null) await _registerToken(ref, token);
    } catch (e, s) {
      _report(e, s, 'getToken');
    }
  }

  static const _firebaseTimeout = Duration(seconds: 30);

  /// Push failing must never break the app, but it must not be silent either:
  /// in 1.3.0 every Android install stopped registering and nothing showed it.
  /// Logged, and sent to Crashlytics as a non-fatal report.
  static void _report(Object error, StackTrace stack, String step) {
    debugPrint('push: $step failed: $error');
    try {
      unawaited(FirebaseCrashlytics.instance.recordError(error, stack, reason: 'push: $step', fatal: false));
    } catch (_) {
      // Firebase itself is unavailable; the log line above is all there is.
    }
  }

  /// Invalidate this device's FCM token on sign-out so pushes meant for the
  /// previous account can never reach it; a fresh token is issued on next login.
  Future<void> unregister() async {
    // Nothing opened from a notification may carry over to the next account.
    NotificationRouter.instance.clear();
    try {
      await FirebaseMessaging.instance.deleteToken();
    } catch (_) {}
  }

  Future<void> _registerToken(WidgetRef ref, String token) async {
    try {
      final dio = ref.read(dioProvider);
      // Optional: the push token still registers when the id cannot be read.
      final deviceId = await DeviceId.read();
      await dio.post(
        '/v1/devices',
        data: {
          'token': token,
          'platform': defaultTargetPlatform == TargetPlatform.iOS ? 'ios' : 'android',
          ...DeviceId.field(deviceId),
        },
      );
    } on DioException catch (e, s) {
      // No connection, or signed out when a token refresh fires (401): both
      // expected, and the next profile load registers again. Report the rest.
      final status = e.response?.statusCode;
      if (status != null && status != 401) _report(e, s, 'register (HTTP $status)');
    } catch (e, s) {
      _report(e, s, 'register');
    }
  }

  /// Invalidate the appropriate Riverpod provider so the UI refreshes
  /// immediately when a foreground push arrives.
  void _refreshFromData(WidgetRef ref, Map<String, dynamic> data) {
    final type = data['type'] as String?;
    if (type == 'inbox') {
      ref.invalidate(pendingSmsProvider);
      ref.invalidate(pendingReceiptsProvider);
    } else if (isSubscriptionPushType(type)) {
      // A plan switched on, a payment failed, or access is ending: reload the
      // plan and entitlements, and the invoice list.
      ref.read(authControllerProvider.notifier).refresh();
      ref.invalidate(invoicesProvider);
    } else {
      ref.invalidate(unreadInsightsCountProvider);
      ref.invalidate(insightsProvider);
    }
  }

  /// Open the notification's screen (see NotificationRouter): now when the
  /// user is in the app, after sign-in otherwise.
  void _navigate(WidgetRef ref, Map<String, dynamic> data) {
    WidgetsBinding.instance.addPostFrameCallback((_) => NotificationRouter.instance.open(ref, data));
  }
}

/// Push types that open the Subscription screen.
bool isSubscriptionPushType(String? type) => subscriptionPushTypes.contains(type);

/// Where the `audit_export_ready` push opens: the audit trail showing that export.
String auditExportLocation(String? exportId) => exportId == null || exportId.isEmpty
    ? Routes.adminAudit
    : '${Routes.adminAudit}?export=${Uri.encodeQueryComponent(exportId)}';
