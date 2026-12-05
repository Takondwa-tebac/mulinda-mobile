import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/device/device_id.dart';
import '../../../core/network/api_exception.dart';
import '../../../core/network/dio_client.dart';

/// The person's invite code, link and score (`GET /referral`).
class ReferralInfo {
  const ReferralInfo({
    required this.code,
    required this.link,
    required this.signedUp,
    required this.rewarded,
    required this.daysEarned,
    this.rewardDays,
    this.friendDays,
    this.trialDays,
    this.paidBonusDays,
    this.maxRewards,
    this.enabled = true,
    this.shareText = const {},
  });

  final String code;
  final String link;

  /// Friends who created an account with the code.
  final int signedUp;

  /// Of those, the ones whose first money message arrived (both rewarded).
  final int rewarded;
  final int daysEarned;

  /// Premium days this user gets per friend who starts tracking (more for
  /// people who pay); null when the API did not say.
  final int? rewardDays;

  /// Extra days a friend gets on top of their own free trial.
  final int? friendDays;

  /// The normal free trial, in days.
  final int? trialDays;

  /// Extra days this user gets when a friend first pays.
  final int? paidBonusDays;

  /// The most friends this user can be rewarded for.
  final int? maxRewards;

  /// False when invites are switched off: hide the invite entry and offer.
  /// Older servers do not send it, so missing means on.
  final bool enabled;

  /// Days of free Premium the friend gets in all (their trial plus the
  /// invite days), or null when the API did not send both.
  int? get friendTotalDays => friendDays == null || trialDays == null ? null : trialDays! + friendDays!;

  /// The invite message by language code (`en`, `ny`).
  final Map<String, String> shareText;

  /// Friends who signed up but whose first money message has not arrived yet.
  int get waiting {
    final w = signedUp - rewarded;
    return w < 0 ? 0 : w;
  }

  /// The invite message in [languageCode], else English, else just the link.
  String shareMessage(String languageCode) => shareMessageOrNull(languageCode) ?? link;

  /// The API's invite message in [languageCode], else English, else null.
  String? shareMessageOrNull(String languageCode) => shareText[languageCode] ?? shareText['en'];

  factory ReferralInfo.fromJson(Map<String, dynamic> json) {
    int asInt(Object? v) => int.tryParse(v?.toString() ?? '') ?? 0;
    // A positive whole number, else null (missing on older servers).
    int? days(Object? v) {
      final n = int.tryParse(v?.toString() ?? '');
      return n == null || n <= 0 ? null : n;
    }

    final share = json['share_text'];
    return ReferralInfo(
      code: json['code']?.toString() ?? '',
      link: json['link']?.toString() ?? '',
      signedUp: asInt(json['signed_up']),
      rewarded: asInt(json['rewarded']),
      daysEarned: asInt(json['days_earned']),
      rewardDays: int.tryParse(json['reward_days']?.toString() ?? ''),
      friendDays: days(json['friend_days']),
      trialDays: days(json['trial_days']),
      paidBonusDays: days(json['paid_bonus_days']),
      maxRewards: days(json['max_rewards']),
      enabled: !const {'false', '0'}.contains(json['enabled']?.toString()),
      shareText: share is Map
          ? {
              for (final e in share.entries)
                if (e.value != null && e.value.toString().isNotEmpty) e.key.toString(): e.value.toString(),
            }
          : const {},
    );
  }
}

class ReferralRepository {
  const ReferralRepository(this._dio, {Future<String?> Function() deviceId = DeviceId.read}) : _deviceId = deviceId;

  final Dio _dio;

  /// This phone's id, sent with a claim so the server can spot invites farmed
  /// from one phone (see [DeviceId]).
  final Future<String?> Function() _deviceId;

  Future<ReferralInfo> info() async {
    try {
      final res = await _dio.get('/v1/referral');
      return ReferralInfo.fromJson((res.data['data'] as Map).cast<String, dynamic>());
    } on DioException catch (e) {
      throw ApiException.fromDio(e);
    }
  }

  /// Attach a code that arrived after sign-up (Play Install Referrer, a link
  /// opened later). The server ignores unknown or own codes and accounts
  /// that are too old or already referred.
  Future<void> claim(String code) async {
    String? deviceId;
    try {
      deviceId = await _deviceId();
    } catch (_) {
      deviceId = null;
    }
    try {
      await _dio.post('/v1/referral/claim', data: {'code': code, ...DeviceId.field(deviceId)});
    } on DioException catch (e) {
      throw ApiException.fromDio(e);
    }
  }
}

final referralRepositoryProvider = Provider<ReferralRepository>(
  (ref) => ReferralRepository(ref.read(dioProvider)),
);

final referralInfoProvider = FutureProvider.autoDispose<ReferralInfo>(
  (ref) => ref.read(referralRepositoryProvider).info(),
);

/// Whether to show "Invite friends" entries. Hidden only once the API says
/// invites are off; while loading, offline or on an older server they show.
final referralEnabledProvider = Provider.autoDispose<bool>(
  (ref) => ref.watch(referralInfoProvider).valueOrNull?.enabled ?? true,
);
