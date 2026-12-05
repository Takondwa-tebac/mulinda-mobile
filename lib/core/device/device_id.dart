import 'dart:async';
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/services.dart';

/// A stable id for this phone. The server stores only a salted hash and uses
/// it to allow one free trial per phone and to spot invite rewards farmed
/// from one phone. Android: the per-app ANDROID_ID. iOS: identifierForVendor.
///
/// Sent as an optional `device_id` on sign-up and sign-in, the invite claim,
/// push-token registration and the trial start. [read] never throws and
/// never waits long: when the id cannot be read it returns null and the
/// request goes without it.
class DeviceId {
  DeviceId._();

  static const _channel = MethodChannel('mulinda/device');

  /// The longest a sign-in may wait for the id.
  static const _timeout = Duration(seconds: 2);

  static Future<String?> read() async {
    try {
      return await _read().timeout(_timeout, onTimeout: () => null);
    } catch (_) {
      // Not available (tests, desktop, an old plugin): no id.
      return null;
    }
  }

  static Future<String?> _read() async {
    if (Platform.isAndroid) {
      final id = await _channel.invokeMethod<String>('androidId');
      return (id == null || id.isEmpty) ? null : id;
    }
    if (Platform.isIOS) {
      final id = (await DeviceInfoPlugin().iosInfo).identifierForVendor;
      return (id == null || id.isEmpty) ? null : id;
    }
    return null;
  }

  /// `{'device_id': id}` when there is one, else empty: spread into a request body.
  static Map<String, String> field(String? id) => id == null || id.isEmpty ? const {} : {'device_id': id};
}
