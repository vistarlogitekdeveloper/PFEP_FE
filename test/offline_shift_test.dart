import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:pfep_frontend/app.dart';
import 'package:pfep_frontend/core/api.dart';
import 'package:pfep_frontend/core/offline_queue.dart';
import 'package:pfep_frontend/data/providers.dart';
import 'package:pfep_frontend/ui/session_check.dart';

const _sections = [
  {
    'key': 'part',
    'label': 'Part',
    'photo': 'part',
    'fields': [
      {'key': 'length', 'label': 'Length', 'type': 'number', 'required': true, 'enabled': true},
      {'key': 'note', 'label': 'Note', 'type': 'text', 'required': false, 'enabled': true},
    ],
  },
];

Map<String, dynamic> _record({int version = 1, Map<String, dynamic> data = const {}}) => {
      'id': 'r1',
      'sn': 1,
      'customerId': 'c1',
      'partNo': 'P-1',
      'description': 'Bracket',
      'vendorId': 'v1',
      'vendorName': 'Vendor',
      'status': 'Pending',
      'version': version,
      'data': data,
      'computed': <String, dynamic>{},
      'photos': {'part': null},
      'missingPhotos': ['part'],
    };

/// A server with one collector and one record. [up] false: no signal.
class _Server implements HttpClientAdapter {
  bool up = true;
  int? refuse;
  final asked = <String>[];

  @override
  Future<ResponseBody> fetch(RequestOptions o, Stream<Uint8List>? body, Future<void>? cancel) async {
    asked.add('${o.method} ${o.path}');
    if (!up) throw DioException.connectionError(requestOptions: o, reason: 'no signal');
    if (refuse != null) return _answer(refuse!, {'error': 'Please sign in again'});
    return switch ('${o.method} ${o.path}') {
      'POST /auth/login' => _answer(200, {'token': 't1', 'user': _user}),
      'GET /auth/me' => _answer(200, {
          'user': _user,
          'customers': [
            {'id': 'c1', 'name': 'Customer One'},
          ],
          'scoped': true,
        }),
      'GET /sync/ping' => _answer(200, {'ok': true}),
      'GET /sync/bootstrap' => _answer(200, {
          'syncedAt': 1,
          'sections': _sections,
          'photoTypes': <Object>[],
          'parts': <Object>[],
          'records': [_record()],
        }),
      'GET /customers/c1/field-config' => _answer(200, {'sections': _sections, 'photoTypes': <Object>[]}),
      'GET /my/work' => _answer(200, {
          'totals': {'assigned': 1, 'done': 0, 'pending': 1, 'rejected': 0, 'missingPhotos': 0},
          'next': [_record()],
          'recent': <Object>[],
        }),
      'POST /sync/batch' => await _batch(body!),
      _ => _answer(404, {'error': 'unknown'}),
    };
  }

  static const _user = {'id': 'u1', 'username': 'sk', 'name': 'Sandeep K', 'role': 'Collector'};

  Future<ResponseBody> _batch(Stream<Uint8List> body) async {
    final ops = (jsonDecode(utf8.decode(await body.expand((b) => b).toList())) as Map)['ops'] as List;
    return _answer(200, {
      'applied': ops.length,
      'duplicates': 0,
      'failed': 0,
      'results': [
        for (final op in ops) {'opId': (op as Map)['opId'], 'ok': true},
      ],
    });
  }

  ResponseBody _answer(int status, Object body) => ResponseBody.fromString(jsonEncode(body), status, headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      });

  @override
  void close({bool force = false}) {}
}

void main() {
  late _Server server;

  ProviderContainer app() => ProviderContainer(
        overrides: [
          apiClientProvider.overrideWithValue(ApiClient(baseUrl: 'http://pfep.test/api', adapter: server)),
        ],
      );

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    server = _Server();
    await OfflineQueue.instance.useUser('nobody');
    await OfflineQueue.instance.useUser(null);
  });

  /// Signs in with signal, gets the shift, and closes the app.
  Future<void> workDayStarts() async {
    final c = app();
    c.read(sessionProvider);
    await pumpEventQueue();
    await c.read(sessionProvider.notifier).signIn('sk', 'pw');
    c.read(connectivityProvider);
    await pumpEventQueue();
    await c.read(myWorkProvider.future);
    c.dispose();
    await OfflineQueue.instance.useUser(null);
  }

  Future<ProviderContainer> opened() async {
    final c = app();
    addTearDown(c.dispose);
    c.read(sessionProvider);
    await pumpEventQueue();
    return c;
  }

  test('without signal the app opens for the person who was signed in', () async {
    await workDayStarts();
    server.up = false;
    final c = await opened();
    final s = c.read(sessionProvider);
    expect((s.user?.id, s.confirmed, s.kept), ('u1', false, null));
    expect(s.activeCustomer?.name, 'Customer One');
    expect((await c.read(myWorkProvider.future)).assigned, 1);
  });

  test('a record that was never opened can be filled in and submitted without signal', () async {
    await workDayStarts();
    server.up = false;
    final c = await opened();
    final repo = c.read(repositoryProvider);

    var record = await repo.record('r1');
    expect(record.sections.single.label, 'Part');
    expect(record.validation!.ok, isFalse);
    expect(record.validation!.missingFields.single.label, 'Length');

    await repo.saveData('r1', {'length': 10});
    await repo.uploadPhoto(recordId: 'r1', photoType: 'part', bytes: Uint8List(9), filename: 'x.jpg');
    record = await repo.record('r1');
    expect(record.data['length'], 10);
    expect(record.missingPhotos, isEmpty);
    expect(record.validation!.ok, isTrue, reason: 'or Submit stays grey');
    expect(await repo.submit('r1'), isNull);

    server.up = true;
    await c.read(connectivityProvider.notifier).check();
    expect(c.read(sessionProvider).confirmed, isTrue);
    expect(OfflineQueue.instance.isEmpty, isTrue);
  });

  test('nothing is sent before the server has confirmed the person', () async {
    await workDayStarts();
    server.up = false;
    final c = await opened();
    await c.read(repositoryProvider).saveData('r1', {'length': 10});

    server
      ..up = true
      ..refuse = 401
      ..asked.clear();
    await c.read(connectivityProvider.notifier).check();
    expect(server.asked, ['GET /auth/me']);
    expect(c.read(sessionProvider).signedIn, isFalse);
    // Their work waits on the device for the next time they sign in.
    await OfflineQueue.instance.useUser('u1');
    expect(OfflineQueue.instance.length, 1);
  });

  test('after signing out nothing opens without signal, and the copies are gone', () async {
    await workDayStarts();
    final c = await opened();
    await c.read(sessionProvider.notifier).signOut();
    final left = (await SharedPreferences.getInstance()).getKeys().where((k) => k.contains('copy'));
    expect(left, isEmpty);
    server.up = false;
    final next = await opened();
    expect(next.read(sessionProvider).signedIn, isFalse);
  });

  test('a session the server has not confirmed for more than a week waits for it', () async {
    await workDayStarts();
    final prefs = await SharedPreferences.getInstance();
    final kept = jsonDecode(prefs.getString(SessionNotifier.profileKey)!) as Map<String, dynamic>;
    kept['at'] = DateTime.now().subtract(const Duration(days: 8)).millisecondsSinceEpoch;
    await prefs.setString(SessionNotifier.profileKey, jsonEncode(kept));
    server.up = false;
    final c = await opened();
    expect(c.read(sessionProvider).kept, KeptSession.unreachable);
  });

  test('a record that is not on the device says so', () async {
    await workDayStarts();
    server.up = false;
    final c = await opened();
    await expectLater(
      c.read(repositoryProvider).record('r99'),
      throwsA(isA<ApiException>().having((e) => e.message, 'message', contains('not on this device'))),
    );
  });

  testWidgets('no "cannot reach the server" page for someone who can work', (tester) async {
    await tester.runAsync(workDayStarts);
    server.up = false;
    final c = app();
    addTearDown(c.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: c,
      child: const MaterialApp(home: SessionCheck(child: Text('the app'))),
    ));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.text('the app'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  for (final (host, ribbon) in [
    ('https://api.vistarlogitek.com', findsNothing),
    ('https://uat-api.vistarlogitek.com', findsOneWidget),
  ]) {
    testWidgets('TEST ribbon at $host: ${ribbon == findsNothing ? 'no' : 'yes'}', (tester) async {
      await tester.pumpWidget(ProviderScope(
        overrides: [
          apiClientProvider.overrideWithValue(ApiClient(baseUrl: '$host/api/v1/pfep', adapter: server)),
        ],
        child: const PfepApp(),
      ));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byWidgetPredicate((w) => w is Banner && w.message == 'TEST'), ribbon);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 6));
    });
  }
}
