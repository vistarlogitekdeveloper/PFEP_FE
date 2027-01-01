import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:pfep_frontend/core/api.dart';
import 'package:pfep_frontend/core/offline_queue.dart';
import 'package:pfep_frontend/data/repository.dart';

/// Answers POST /sync/batch. Every op is applied, unless [refuse] names it.
class _Server implements HttpClientAdapter {
  final batches = <List<Map<String, dynamic>>>[];
  final refuse = <String, String>{};

  /// Drops the connection after this many batches.
  int? cutAfter;
  Completer<void>? wait;

  @override
  Future<ResponseBody> fetch(RequestOptions o, Stream<Uint8List>? body, Future<void>? cancel) async {
    if (o.path != '/sync/batch' || (cutAfter != null && batches.length >= cutAfter!)) {
      throw DioException.connectionError(requestOptions: o, reason: 'no signal');
    }
    final sent = jsonDecode(utf8.decode(await body!.expand((b) => b).toList())) as Map;
    final ops = [for (final op in sent['ops'] as List) Map<String, dynamic>.from(op as Map)];
    batches.add(ops);
    await wait?.future;
    final results = [
      for (final op in ops)
        refuse[op['type']] == null
            ? {'opId': op['opId'], 'ok': true}
            : {'opId': op['opId'], 'ok': false, 'error': refuse[op['type']], 'status': 400},
    ];
    final failed = results.where((r) => r['ok'] == false).length;
    return ResponseBody.fromString(
      jsonEncode({
        'applied': ops.length - failed,
        'duplicates': 0,
        'failed': failed,
        'results': results,
      }),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  late _Server server;
  late PfepRepository repo;
  final queue = OfflineQueue.instance;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    server = _Server();
    repo = PfepRepository(ApiClient(baseUrl: 'http://pfep.test/api', adapter: server));
    await queue.useUser('nobody');
    await queue.useUser('u1');
  });

  Future<void> photo(String type, {int kb = 1}) => repo.uploadPhoto(
        recordId: 'r1',
        photoType: type,
        bytes: Uint8List(kb * 1024),
        filename: 'x.jpg',
      );

  /// What the phone still has after the app was closed and opened again.
  Future<List<QueuedOp>> afterRestart() async {
    await queue.useUser(null);
    await queue.useUser('u1');
    return queue.ops;
  }

  test('sections filled in one after the other without signal are all kept', () async {
    await repo.saveData('r1', {'length': 10, 'width': 5});
    await repo.saveData('r1', {'width': 6, 'height': 7});
    final ops = await afterRestart();
    expect(ops.single.data, {'length': 10, 'width': 6, 'height': 7});
  });

  test('an edit after "submit" still goes before it', () async {
    await repo.saveData('r1', {'length': 10});
    await photo('part');
    await repo.submit('r1');
    await repo.saveData('r1', {'length': 11});
    await photo('part', kb: 3);
    final ops = await afterRestart();
    expect([for (final op in ops) op.type], ['data', 'photo', 'submit']);
    expect(ops.first.data, {'length': 11});
    expect(ops[1].sizeBytes, 3072);
  });

  test('photos go up a few at a time, and one that arrived is not sent again', () async {
    for (final type in ['a', 'b', 'c', 'd']) {
      await photo(type, kb: 400);
    }
    server.cutAfter = 2;
    await expectLater(repo.flushQueue(), throwsA(isA<ApiException>()));
    expect([for (final b in server.batches) b.length], [1, 1]);
    expect([for (final op in await afterRestart()) op.photoType], ['c', 'd']);

    server.cutAfter = null;
    final result = await repo.flushQueue();
    expect(result.applied, 2);
    expect(await afterRestart(), isEmpty);
  });

  test('two flushes at once send everything once', () async {
    await repo.saveData('r1', {'length': 10});
    server.wait = Completer();
    final both = [repo.flushQueue(), repo.flushQueue()];
    await pumpEventQueue();
    server.wait!.complete();
    await Future.wait(both);
    expect(server.batches.length, 1);
  });

  test('an edit made while the queue is being sent is sent as well', () async {
    await repo.saveData('r1', {'length': 10});
    server.wait = Completer();
    final flush = repo.flushQueue();
    await pumpEventQueue();
    await queue.add(QueuedOp(opId: 'later', type: 'data', recordId: 'r1', queuedAt: 1, data: {'length': 12}));
    server.wait!.complete();
    await flush;
    expect(server.batches.expand((b) => b).last['data'], {'length': 12});
    expect(await afterRestart(), isEmpty);
  });

  test('what the server refuses stays, with its reason, and holds nothing else up', () async {
    await repo.saveData('r1', {'length': 10});
    await photo('part');
    server.refuse['data'] = 'This record is approved';
    final result = await repo.flushQueue();
    expect((result.applied, result.failed), (1, 1));
    final left = (await afterRestart()).single;
    expect(left.type, 'data');
    expect(left.error, 'This record is approved');
  });

  test('a queue from before this version is taken over', () async {
    SharedPreferences.setMockInitialValues({
      'pfep.offline.queue.v1.u2': jsonEncode([
        {'opId': 'o1', 'type': 'data', 'recordId': 'r1', 'queuedAt': 1, 'data': {'length': 1}, 'label': 'P1'},
        {'opId': 'o2', 'type': 'submit', 'recordId': 'r1', 'queuedAt': 2, 'label': 'P1'},
      ]),
    });
    await queue.useUser('u2');
    expect([for (final op in queue.ops) op.opId], ['o1', 'o2']);
    await queue.removeIds(['o1']);
    await queue.useUser(null);
    await queue.useUser('u2');
    expect([for (final op in queue.ops) op.opId], ['o2']);
  });
}
