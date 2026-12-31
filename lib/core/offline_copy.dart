import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// What the server last answered to one person, kept on this device for the
/// time without signal. Gone when they sign out.
class OfflineCopy {
  OfflineCopy(this.userId);

  final String userId;

  String get _prefix => 'pfep.offline.copy.$userId.';

  Future<void> put(String what, Object? json) async {
    final prefs = await SharedPreferences.getInstance();
    try {
      await prefs.setString('$_prefix$what', jsonEncode(json));
    } catch (_) {
      // No room on the device. The entries that wait come first; without this
      // copy the page only says that there is no connection.
    }
  }

  Future<dynamic> get(String what) async {
    final raw = (await SharedPreferences.getInstance()).getString('$_prefix$what');
    if (raw == null) return null;
    try {
      return jsonDecode(raw);
    } catch (_) {
      return null;
    }
  }

  /// Removes everything whose name starts with [start].
  Future<void> clear([String start = '']) async {
    final prefs = await SharedPreferences.getInstance();
    for (final key in prefs.getKeys().where((k) => k.startsWith('$_prefix$start')).toList()) {
      await prefs.remove(key);
    }
  }
}
