import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// BRD 5 - offline mode.
///
/// Vendor yards and line-side areas have poor signal, so every edit, photo and
/// submission is written to this queue first and replayed against
/// `POST /api/sync/batch` when a connection returns. Each entry carries a
/// client-minted `opId`, so replaying a queue twice is a no-op server-side.
///
/// The queue is persisted, which is the part that matters: if the phone dies in
/// a vendor yard the morning's work is still there when it comes back on.
class QueuedOp {
  QueuedOp({
    required this.opId,
    required this.type,
    required this.recordId,
    required this.queuedAt,
    this.data,
    this.photoType,
    this.base64,
    this.mime,
    this.width,
    this.height,
    this.capturedAt,
    this.device,
    this.label = '',
    this.error,
  });

  final String opId;
  final String type; // data | photo | submit
  final String recordId;
  final int queuedAt;
  final Map<String, dynamic>? data;
  final String? photoType;
  final String? base64;
  final String? mime;
  final int? width;
  final int? height;
  final int? capturedAt;
  final String? device;

  /// Human-readable summary shown on the sync screen.
  final String label;

  /// Why the server did not take it, the last time it was sent.
  final String? error;

  bool _replaces(QueuedOp o) => o.recordId == recordId && o.type == type && o.photoType == photoType;

  QueuedOp _with({Map<String, dynamic>? data, String? error}) => QueuedOp(
        opId: opId,
        type: type,
        recordId: recordId,
        queuedAt: queuedAt,
        data: data ?? this.data,
        photoType: photoType,
        base64: base64,
        mime: mime,
        width: width,
        height: height,
        capturedAt: capturedAt,
        device: device,
        label: label,
        error: error,
      );

  int get sizeBytes => (base64?.length ?? 0) * 3 ~/ 4;

  Map<String, dynamic> toWire() => {
        'opId': opId,
        'type': type,
        'recordId': recordId,
        if (data != null) 'data': data,
        if (photoType != null) 'photoType': photoType,
        if (base64 != null) 'base64': base64,
        if (mime != null) 'mime': mime,
        if (width != null) 'width': width,
        if (height != null) 'height': height,
        if (capturedAt != null) 'capturedAt': capturedAt,
        if (device != null) 'device': device,
      };

  Map<String, dynamic> toJson() => {
        ...toWire(),
        'queuedAt': queuedAt,
        'label': label,
        'error': ?error,
      };

  factory QueuedOp.fromJson(Map<String, dynamic> j) => QueuedOp(
        opId: '${j['opId']}',
        type: '${j['type']}',
        recordId: '${j['recordId']}',
        queuedAt: j['queuedAt'] as int? ?? 0,
        data: j['data'] == null ? null : Map<String, dynamic>.from(j['data']),
        photoType: j['photoType'] as String?,
        base64: j['base64'] as String?,
        mime: j['mime'] as String?,
        width: j['width'] as int?,
        height: j['height'] as int?,
        capturedAt: j['capturedAt'] as int?,
        device: j['device'] as String?,
        label: '${j['label'] ?? ''}',
        error: j['error'] as String?,
      );
}

/// The device has no room for more waiting work.
class QueueFull implements Exception {
  const QueueFull();
}

class OfflineQueue extends ChangeNotifier {
  OfflineQueue._();

  // Keyed per user. The queue used to live under one device-global key, which
  // let a user who signed in on a shared device flush the PREVIOUS user's queued
  // ops under their own token. Each user's queue is now its own, so a user's
  // unsynced work is kept across sign-out and restored only for them.
  //
  // One entry per op, and a list of their ids in order: a shift of photos is
  // many megabytes, and as one text all of it was written again for every edit.
  static const _legacyKey = 'pfep.offline.queue.v1';
  static String _whole(String? userId) => '$_legacyKey.${userId ?? 'anon'}';
  static String _ids(String? userId) => 'pfep.offline.queue.v2.${userId ?? 'anon'}';
  static String _opKey(String? userId, String opId) => '${_ids(userId)}.$opId';
  static final OfflineQueue instance = OfflineQueue._();

  final List<QueuedOp> _ops = [];
  bool _loaded = false;
  String? _userId;

  List<QueuedOp> get ops => List.unmodifiable(_ops);
  int get length => _ops.length;
  bool get isEmpty => _ops.isEmpty;
  String? get userId => _userId;
  int get pendingBytes => _ops.fold(0, (s, o) => s + o.sizeBytes);

  /// Point the queue at a user's own stored ops — call after sign-in / session
  /// restore, and with null on sign-out. A no-op if already on that user.
  Future<void> useUser(String? userId) async {
    if (_loaded && _userId == userId) return;
    _userId = userId;
    _loaded = false;
    _ops.clear();
    await _load();
  }

  /// Ensure the current user's queue is loaded (used before a flush).
  Future<void> load() async {
    if (_loaded) return;
    await _load();
  }

  Future<void> _load() async {
    _loaded = true;
    final prefs = await SharedPreferences.getInstance();
    await _takeOver(prefs);
    for (final id in prefs.getStringList(_ids(_userId)) ?? const <String>[]) {
      final raw = prefs.getString(_opKey(_userId, id));
      if (raw == null) continue;
      try {
        _ops.add(QueuedOp.fromJson(Map<String, dynamic>.from(jsonDecode(raw) as Map)));
      } catch (_) {
        // One op that cannot be read must not cost the others, or the app.
      }
    }
    notifyListeners();
  }

  /// A queue kept by an earlier version, as one text.
  Future<void> _takeOver(SharedPreferences prefs) async {
    // The oldest was device-global: it goes to the first signed-in user to load
    // after the upgrade - on a single device that is the person who created it -
    // and the shared copy is dropped so no one else flushes it.
    for (final key in [_whole(_userId), if (_userId != null) _legacyKey]) {
      final raw = prefs.getString(key);
      if (raw == null) continue;
      try {
        final ids = prefs.getStringList(_ids(_userId)) ?? [];
        for (final e in jsonDecode(raw) as List) {
          final op = QueuedOp.fromJson(Map<String, dynamic>.from(e as Map));
          await prefs.setString(_opKey(_userId, op.opId), jsonEncode(op.toJson()));
          if (!ids.contains(op.opId)) ids.add(op.opId);
        }
        await prefs.setStringList(_ids(_userId), ids);
      } catch (_) {
        // A corrupt queue must not brick the app; drop it and carry on.
      }
      await prefs.remove(key);
    }
  }

  /// One pending op per record and kind. An edit is added to the one that waits
  /// (each holds only the fields that were changed), a photo that was taken
  /// again replaces the first. Both keep their place, so they still go up
  /// before a submission that was queued after them.
  Future<void> add(QueuedOp op) async {
    final before = List.of(_ops);
    final at = _ops.indexWhere(op._replaces);
    final old = at < 0 ? null : _ops[at];
    if (old == null || op.type == 'submit') {
      if (old != null) _ops.removeAt(at);
      _ops.add(op);
    } else {
      // Under the new id: the old one may be on its way to the server.
      _ops[at] = op.data == null ? op : op._with(data: {...?old.data, ...op.data!});
    }
    try {
      await _store(_ops[_ops.indexWhere((o) => o.opId == op.opId)]);
      await _storeOrder();
    } catch (_) {
      _ops
        ..clear()
        ..addAll(before);
      throw const QueueFull();
    }
    if (old != null) await _forget([old.opId]);
    notifyListeners();
  }

  Future<void> removeIds(Iterable<String> opIds) async {
    final set = opIds.toSet();
    if (set.isEmpty) return;
    _ops.removeWhere((o) => set.contains(o.opId));
    await _storeOrder();
    await _forget(set);
    notifyListeners();
  }

  /// Keep, with each op the server refused, what it said.
  Future<void> setErrors(Map<String, String> errors) async {
    for (var i = 0; i < _ops.length; i++) {
      final error = errors[_ops[i].opId];
      if (error == null || error == _ops[i].error) continue;
      _ops[i] = _ops[i]._with(error: error);
      await _store(_ops[i]);
    }
    notifyListeners();
  }

  /// The next ops to send, in order: as many as fit in [maxBytes], at least one.
  List<QueuedOp> next(Set<String> sent, {int maxBytes = 512 * 1024, int maxOps = 100}) {
    final batch = <QueuedOp>[];
    var bytes = 0;
    for (final op in _ops) {
      if (sent.contains(op.opId)) continue;
      bytes += op.sizeBytes;
      if (batch.isNotEmpty && (bytes > maxBytes || batch.length >= maxOps)) break;
      batch.add(op);
    }
    return batch;
  }

  /// Ops belonging to one record, used to badge it as "waiting to sync".
  List<QueuedOp> forRecord(String recordId) => _ops.where((o) => o.recordId == recordId).toList();

  Future<void> _store(QueuedOp op) async {
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setString(_opKey(_userId, op.opId), jsonEncode(op.toJson()))) throw const QueueFull();
  }

  Future<void> _storeOrder() async {
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setStringList(_ids(_userId), [for (final o in _ops) o.opId])) throw const QueueFull();
  }

  Future<void> _forget(Iterable<String> opIds) async {
    final prefs = await SharedPreferences.getInstance();
    for (final id in opIds) {
      await prefs.remove(_opKey(_userId, id));
    }
  }
}
