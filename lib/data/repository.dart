import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../core/api.dart';
import '../core/offline_copy.dart';
import '../core/offline_queue.dart';
import '../models/models.dart';

/// Every call the app makes to the Node backend lives here, so the widgets stay
/// free of transport details and the offline path has one place to live.
class PfepRepository {
  PfepRepository(this.api);

  final ApiClient api;
  final OfflineQueue queue = OfflineQueue.instance;

  /* ------------------------------------------------------------------ auth */

  Future<({String token, AppUser user})> login(String username, String password, {String? device}) async {
    final j = await api.post('/auth/login', body: {
      'username': username,
      'password': password,
      'device': ?device,
    }) as Map<String, dynamic>;
    return (token: '${j['token']}', user: AppUser.fromJson(Map<String, dynamic>.from(j['user'])));
  }

  /// The person signed in, as the server's JSON; see [readMe].
  Future<Map<String, dynamic>> me() async => await api.get('/auth/me') as Map<String, dynamic>;

  static ({AppUser user, List<Customer> customers}) readMe(Map<String, dynamic> j) => (
        user: AppUser.fromJson(Map<String, dynamic>.from(j['user'])),
        customers: (j['customers'] as List).map((e) => Customer.fromJson(Map<String, dynamic>.from(e))).toList(),
      );

  /// Self-service password change. The backend verifies the current password and
  /// applies the length policy; a wrong current password comes back as a 403 and
  /// a too-short new one as a 400, both surfaced to the dialog as [ApiException].
  Future<void> changePassword(String currentPassword, String newPassword) =>
      api.post('/auth/change-password', body: {
        'currentPassword': currentPassword,
        'newPassword': newPassword,
      });

  /* ------------------------------------------------------------- customers */

  Future<List<Customer>> customers() async {
    final j = await api.get('/customers') as List;
    return j.map((e) => Customer.fromJson(Map<String, dynamic>.from(e))).toList();
  }

  Future<Customer> createCustomer(Map<String, dynamic> body) async =>
      Customer.fromJson(Map<String, dynamic>.from(await api.post('/customers', body: body)));

  Future<Customer> updateCustomer(String id, Map<String, dynamic> body) async =>
      Customer.fromJson(Map<String, dynamic>.from(await api.patch('/customers/$id', body: body)));

  /* ---------------------------------------------------------------- vendors */

  Future<List<Vendor>> vendors({String? q}) async {
    final j = await api.get('/vendors', query: {'q': q}) as List;
    return j.map((e) => Vendor.fromJson(Map<String, dynamic>.from(e))).toList();
  }

  Future<Vendor> createVendor(Map<String, dynamic> body) async =>
      Vendor.fromJson(Map<String, dynamic>.from(await api.post('/vendors', body: body)));

  /// BRD 4.3 - whether the server can measure distances at all.
  Future<DistanceStatus> distanceStatus() async =>
      DistanceStatus.fromJson(Map<String, dynamic>.from(await api.get('/vendors/distance/status')));

  /// Measures this vendor from the customer's plant and stores the result with
  /// its provenance. Explicit, never automatic: it can overwrite a surveyed
  /// number, so it stays something an admin asks for.
  Future<Vendor> measureVendorDistance(String vendorId, String customerId) async =>
      Vendor.fromJson(Map<String, dynamic>.from(
          await api.post('/vendors/$vendorId/distance', body: {'customerId': customerId})));

  Future<Vendor> updateVendor(String id, Map<String, dynamic> body) async =>
      Vendor.fromJson(Map<String, dynamic>.from(await api.patch('/vendors/$id', body: body)));

  /* ------------------------------------------------------------------ parts */

  Future<List<Part>> parts(String customerId, {String? q}) async {
    final j = await api.get('/customers/$customerId/parts', query: {'q': q}) as List;
    return j.map((e) => Part.fromJson(Map<String, dynamic>.from(e))).toList();
  }

  Future<Uint8List> partTemplate() => api.download('/parts/template.xlsx');

  /// BRD 4.1 - two-phase upload: validate, show the report, then commit.
  Future<ImportReport> importPartMaster({
    required String customerId,
    required Uint8List bytes,
    required String filename,
    bool commit = false,
    bool replace = false,
  }) async {
    final form = FormData.fromMap({
      'file': MultipartFile.fromBytes(bytes, filename: filename),
      'commit': commit.toString(),
      'replace': replace.toString(),
    });
    final j = await api.upload('/customers/$customerId/parts/import', form);
    return ImportReport.fromJson(Map<String, dynamic>.from(j));
  }

  Future<void> addPart(String customerId, Map<String, dynamic> body) =>
      api.post('/customers/$customerId/parts', body: body);

  /// Deletes a part and, by cascade, its vendor mappings and PFEP records.
  /// Admin only server-side; returns { partNo, recordsRemoved }.
  Future<Map<String, dynamic>> deletePart(String customerId, String partId) async =>
      Map<String, dynamic>.from(await api.delete('/customers/$customerId/parts/$partId'));

  /* ----------------------------------------------------------- field config */

  Future<FieldConfig> fieldConfig(String customerId) async =>
      FieldConfig.fromJson(Map<String, dynamic>.from(await _kept('/customers/$customerId/field-config')));

  Future<void> toggleField(String customerId, String section, String key,
          {bool? enabled, bool? required}) =>
      api.patch('/customers/$customerId/field-config/$section/$key', body: {
        'enabled': ?enabled,
        'required': ?required,
      });

  Future<void> addField(String customerId, String section, Map<String, dynamic> body) =>
      api.post('/customers/$customerId/field-config/$section', body: body);

  /* ---------------------------------------------------------------- records */

  Future<List<PfepRecord>> records(
    String customerId, {
    String? status,
    String? q,
    bool mine = false,
  }) async {
    final query = {'status': status, 'q': q, if (mine) 'mine': 'true'};
    final path = '/customers/$customerId/records';
    // A collector's own list is kept for the time without signal; a whole
    // customer's, thousands of rows, is not.
    final j = (mine ? await _kept(path, query: query) : await api.get(path, query: query)) as List;
    return j.map((e) => PfepRecord.fromJson(Map<String, dynamic>.from(e))).toList();
  }

  /// A record with what waits on this device already in it. Without a
  /// connection it comes from this device.
  Future<PfepRecord> record(String id) async {
    try {
      final j = Map<String, dynamic>.from(await api.get('/records/$id'));
      await _copy?.put('record.$id', j);
      return _withWaiting(j);
    } on ApiException catch (e) {
      if (!e.isOffline) rethrow;
      final kept = await keptRecord(id);
      if (kept != null) return kept;
      throw ApiException('No connection, and this record is not on this device. '
          'The records assigned to you are downloaded while there is a connection.');
    }
  }

  /// A record from this device alone, or null.
  Future<PfepRecord?> keptRecord(String id) async {
    final copy = _copy;
    if (copy == null) return null;
    final found = <Map<String, dynamic>>[];
    if (await copy.get('record.$id') case final Map j) found.add(Map<String, dynamic>.from(j));
    for (final customerId in await _shifts(copy)) {
      final shift = await copy.get('shift.$customerId');
      if (shift is! Map) continue;
      for (final r in shift['records'] as List) {
        if ((r as Map)['id'] == id) found.add({...Map<String, dynamic>.from(r), 'sections': shift['sections']});
      }
    }
    if (found.isEmpty) return null;
    int version(Map<String, dynamic> j) => (j['version'] as num?)?.toInt() ?? 0;
    return _withWaiting(found.reduce((a, b) => version(b) > version(a) ? b : a));
  }

  PfepRecord _withWaiting(Map<String, dynamic> j) =>
      PfepRecord.fromJson(withWaiting(j, queue.forRecord('${j['id']}')));

  OfflineCopy? get _copy {
    final user = queue.userId;
    return user == null ? null : OfflineCopy(user);
  }

  Future<List<String>> _shifts(OfflineCopy copy) async =>
      [for (final id in (await copy.get('shifts') as List?) ?? const []) '$id'];

  /// GET, and without a connection the last answer to the same question.
  Future<dynamic> _kept(String path, {Map<String, dynamic>? query}) async {
    final what = '$path ${query ?? ''}';
    try {
      final j = await api.get(path, query: query);
      await _copy?.put(what, j);
      return j;
    } on ApiException catch (e) {
      final j = e.isOffline ? await _copy?.get(what) : null;
      if (j == null) rethrow;
      return j;
    }
  }

  /// Saves field values. When the phone is offline the edit is queued and the
  /// caller gets `null` back, meaning "kept locally, will sync".
  Future<PfepRecord?> saveData(
    String recordId,
    Map<String, dynamic> data, {
    int? version,
    String? device,
    String label = '',
    bool allowQueue = true,
  }) async {
    try {
      final j = await api.patch('/records/$recordId', body: {
        'data': data,
        'version': ?version,
        'device': ?device,
      });
      return PfepRecord.fromJson(Map<String, dynamic>.from(j));
    } on ApiException catch (e) {
      if (e.isOffline && allowQueue) {
        await _keep(QueuedOp(
          opId: _opId(),
          type: 'data',
          recordId: recordId,
          data: data,
          device: device,
          queuedAt: DateTime.now().millisecondsSinceEpoch,
          label: label.isEmpty ? '${data.length} field(s)' : label,
        ));
        return null;
      }
      rethrow;
    }
  }

  Future<PfepRecord?> submit(String recordId, {String? device, String label = ''}) async {
    try {
      final j = await api.post('/records/$recordId/submit', body: {'device': device});
      return PfepRecord.fromJson(Map<String, dynamic>.from(j));
    } on ApiException catch (e) {
      if (e.isOffline) {
        await _keep(QueuedOp(
          opId: _opId(),
          type: 'submit',
          recordId: recordId,
          device: device,
          capturedAt: DateTime.now().millisecondsSinceEpoch,
          queuedAt: DateTime.now().millisecondsSinceEpoch,
          label: label.isEmpty ? 'Submission' : label,
        ));
        return null;
      }
      rethrow;
    }
  }

  Future<PfepRecord> approve(String recordId, {String? note}) async =>
      PfepRecord.fromJson(Map<String, dynamic>.from(
          await api.post('/records/$recordId/approve', body: {'note': note})));

  Future<PfepRecord> reject(String recordId, String note, {List<String> clearPhotos = const []}) async =>
      PfepRecord.fromJson(Map<String, dynamic>.from(await api.post('/records/$recordId/reject', body: {
        'note': note,
        'clearPhotos': clearPhotos,
      })));

  Future<PfepRecord> assign(String recordId, String? userId) async =>
      PfepRecord.fromJson(Map<String, dynamic>.from(
          await api.post('/records/$recordId/assign', body: {'userId': userId})));

  /* ----------------------------------------------------------------- photos */

  /// BRD 4.5 - the app posts the bytes; the *server* names the file from the
  /// record's part number, vendor and photo type. The client never chooses a
  /// filename, which is what makes a mismatched photo structurally impossible.
  Future<PfepRecord?> uploadPhoto({
    required String recordId,
    required String photoType,
    required Uint8List bytes,
    required String filename,
    String mime = 'image/jpeg',
    int? capturedAt,
    String label = '',
  }) async {
    try {
      final form = FormData.fromMap({
        'photo': MultipartFile.fromBytes(bytes, filename: filename),
        'capturedAt': '${capturedAt ?? DateTime.now().millisecondsSinceEpoch}',
      });
      await api.upload('/records/$recordId/photos/$photoType', form);
      return record(recordId);
    } on ApiException catch (e) {
      if (e.isOffline) {
        await _keep(QueuedOp(
          opId: _opId(),
          type: 'photo',
          recordId: recordId,
          photoType: photoType,
          base64: base64Encode(bytes),
          mime: mime,
          capturedAt: capturedAt ?? DateTime.now().millisecondsSinceEpoch,
          queuedAt: DateTime.now().millisecondsSinceEpoch,
          label: label.isEmpty ? '$photoType photo' : label,
        ));
        return null;
      }
      rethrow;
    }
  }

  Future<PfepRecord> deletePhoto(String recordId, String photoType) async {
    await api.delete('/records/$recordId/photos/$photoType');
    return record(recordId);
  }

  /* -------------------------------------------------------------- dashboard */

  Future<Dashboard> dashboard(String customerId) async =>
      Dashboard.fromJson(Map<String, dynamic>.from(await api.get('/customers/$customerId/dashboard')));

  Future<MyWork> myWork({String? customerId}) async =>
      MyWork.fromJson(Map<String, dynamic>.from(await _kept('/my/work', query: {'customer': customerId})));

  Future<List<PfepRecord>> reviewQueue({String? customerId}) async {
    final j = await api.get('/my/review-queue', query: {'customer': customerId}) as Map<String, dynamic>;
    return (j['records'] as List).map((e) => PfepRecord.fromJson(Map<String, dynamic>.from(e))).toList();
  }

  /* ----------------------------------------------------------------- output */

  Future<Uint8List> exportExcel(
    String customerId, {
    String? status,
    String? from,
    String? to,
    String photos = 'thumbnails',
  }) =>
      api.download('/customers/$customerId/export/xlsx',
          query: {'status': status, 'from': from, 'to': to, 'photos': photos});

  Future<Uint8List> exportCsv(String customerId, {String? status, String? from, String? to}) =>
      api.download('/customers/$customerId/export/csv', query: {'status': status, 'from': from, 'to': to});

  Future<({int rows, List<PfepRecord> preview})> exportPreview(
    String customerId, {
    String? status,
    String? from,
    String? to,
  }) async {
    final j = await api.get('/customers/$customerId/export/preview',
        query: {'status': status, 'from': from, 'to': to}) as Map<String, dynamic>;
    return (
      rows: j['rows'] as int,
      preview: (j['records'] as List).map((e) => PfepRecord.fromJson(Map<String, dynamic>.from(e))).toList(),
    );
  }

  Future<LabelPreview> labelPreview(String recordId, String kind) async =>
      LabelPreview.fromJson(Map<String, dynamic>.from(
          await api.get('/records/$recordId/label/preview', query: {'kind': kind})));

  Future<Uint8List> labelFile(String recordId, {required String kind, required String format}) =>
      api.download('/records/$recordId/label', query: {'kind': kind, 'format': format});

  /// BRD 4.8 - the per-customer label formats, plus the token vocabulary and a
  /// worked example for each, which is what makes the editor's preview real.
  Future<LabelTemplateConfig> labelTemplates(String customerId) async =>
      LabelTemplateConfig.fromJson(Map<String, dynamic>.from(
          await api.get('/customers/$customerId/label-templates')));

  Future<LabelTemplate> saveLabelTemplate(String customerId, LabelTemplate template) async =>
      LabelTemplate.fromJson(Map<String, dynamic>.from(await api.put(
        '/customers/$customerId/label-templates/${template.kind}',
        body: template.toJson(),
      )));

  Future<Uint8List> bulkLabels(
    String customerId, {
    required String kind,
    required String format,
    String status = 'Approved',
  }) =>
      api.download('/customers/$customerId/labels',
          query: {'kind': kind, 'format': format, 'status': status});

  /* ------------------------------------------------------------------ audit */

  Future<List<AuditEntry>> audit({String? customerId, String? q, int limit = 200}) async {
    final j = await api.get('/audit', query: {'customer': customerId, 'q': q, 'limit': limit})
        as Map<String, dynamic>;
    return (j['entries'] as List).map((e) => AuditEntry.fromJson(Map<String, dynamic>.from(e))).toList();
  }

  /* ------------------------------------------------------------------ users */

  Future<List<AppUser>> users() async {
    final j = await api.get('/users') as List;
    return j.map((e) => AppUser.fromJson(Map<String, dynamic>.from(e))).toList();
  }

  Future<void> createUser(Map<String, dynamic> body) => api.post('/users', body: body);

  Future<void> updateUser(String id, Map<String, dynamic> body) => api.patch('/users/$id', body: body);

  /* ------------------------------------------------------------------- sync */

  Future<bool> ping() async {
    try {
      await api.get('/sync/ping');
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _keep(QueuedOp op) async {
    try {
      await queue.add(op);
    } on QueueFull {
      throw ApiException(
        'This device has no room for more work without a connection. Sync what is waiting first.',
        statusCode: 507,
      );
    }
  }

  Future<SyncResult>? _flushing;

  /// Replays the offline queue, a few ops at a time: what went up is off the
  /// queue even if the signal goes before the end. Ops the server accepts (or
  /// already knows) are dropped locally; an op held back as incomplete, or
  /// refused, stays queued so the collector can finish it. One flush at a time:
  /// a call during one gets its result.
  Future<SyncResult> flushQueue({String? device}) =>
      _flushing ??= _flush(device).whenComplete(() => _flushing = null);

  Future<SyncResult> _flush(String? device) async {
    await queue.load();
    final user = queue.userId;
    final sent = <String>{};
    var applied = 0, duplicates = 0, failed = 0, held = 0;
    while (true) {
      final batch = queue.next(sent);
      if (batch.isEmpty) break;
      sent.addAll(batch.map((o) => o.opId));

      final j = await api.post('/sync/batch', body: {
        'ops': [for (final op in batch) op.toWire()],
        'device': device,
      }) as Map<String, dynamic>;
      // Someone else signed in meanwhile: the rest is not theirs to send.
      if (queue.userId != user) break;

      final results = (j['results'] as List).cast<Map<String, dynamic>>();
      await queue.removeIds([
        for (final r in results)
          if (r['ok'] == true && r['held'] != true) '${r['opId']}',
      ]);
      await queue.setErrors({
        for (final r in results)
          if (r['held'] == true)
            '${r['opId']}': 'Waits until the record is complete'
          else if (r['ok'] != true)
            '${r['opId']}': '${r['error'] ?? 'Refused by the server'}',
      });
      applied += j['applied'] as int? ?? 0;
      duplicates += j['duplicates'] as int? ?? 0;
      failed += j['failed'] as int? ?? 0;
      held += results.where((r) => r['held'] == true).length;
    }
    return SyncResult(applied: applied, duplicates: duplicates, failed: failed, held: held);
  }

  /// Pulls everything the phone needs to work a whole shift with no signal: the
  /// records assigned to this person and the form they are filled in with.
  Future<void> prepareShift(String customerId) async {
    final copy = _copy;
    if (copy == null) return;
    final j = Map<String, dynamic>.from(await api.get('/sync/bootstrap', query: {'customer': customerId}));
    await _kept('/customers/$customerId/field-config');
    // Newer than any single record kept before.
    await copy.clear('record.');
    await copy.put('shift.$customerId', {
      'at': DateTime.now().millisecondsSinceEpoch,
      'sections': j['sections'],
      'records': j['records'],
    });
    await copy.put('shifts', {...await _shifts(copy), customerId}.toList());
  }

  /// How many records of [customerId] are on this device, and since when.
  Future<({int records, int at})?> shift(String customerId) async {
    final j = await _copy?.get('shift.$customerId');
    if (j is! Map) return null;
    return (records: (j['records'] as List).length, at: (j['at'] as num).toInt());
  }

  /// Forgets what is kept for the person who signs out. Their waiting work stays.
  Future<void> forgetCopies() async => await _copy?.clear();

  String _opId() =>
      '${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}-${identityHashCode(this).toRadixString(36)}';
}

/// [record] as it will be once what waits on this device has gone up, with the
/// server's check whether it is complete: without it a collector could not
/// submit a record they filled in without signal.
Map<String, dynamic> withWaiting(Map<String, dynamic> record, List<QueuedOp> waiting) {
  if (waiting.isEmpty && record['validation'] != null) return record;
  final data = Map<String, dynamic>.from(record['data'] as Map? ?? const {});
  final missingPhotos = [for (final p in record['missingPhotos'] as List? ?? const []) '$p'];
  for (final op in waiting) {
    op.data?.forEach((k, v) => v == null ? data.remove(k) : data[k] = v);
    missingPhotos.remove(op.photoType);
  }
  final missingFields = [
    for (final s in record['sections'] as List? ?? const [])
      if (FieldSection.fromJson(Map<String, dynamic>.from(s as Map)) case final section)
        for (final f in section.active)
          if (f.required && (data[f.key] == null || data[f.key] == ''))
            {'section': section.key, 'sectionLabel': section.label, 'key': f.key, 'label': f.label},
  ];
  return {
    ...record,
    'data': data,
    'missingPhotos': missingPhotos,
    'validation': {
      'ok': missingFields.isEmpty && missingPhotos.isEmpty,
      'missingFields': missingFields,
      'missingPhotos': missingPhotos,
    },
  };
}
