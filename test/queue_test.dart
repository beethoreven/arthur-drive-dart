import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:arthur_drive/arthur_drive.dart';
import 'package:test/test.dart';

/// 不連網路的用戶端：每一步交給測試決定什麼時候回來。
class FakeClient extends UserClient {
  FakeClient(this.log, {this.account}) : super(baseUrl: Uri.parse('http://127.0.0.1:9'), userAgent: 'test');

  final List<String> log;
  final String? account;
  Completer<void>? startGate;
  Completer<void>? sendGate;
  Object? Function()? cancelError;
  Object? Function()? startError;
  final batches = <Batch?>[];
  int nextId = 1;

  @override
  Future<RemoteUpload> startUpload(String space, String path, int size, String sha256,
      {bool overwrite = false, Batch? batch}) async {
    log.add('start:$account');
    batches.add(batch);
    if (startGate != null) await startGate!.future;
    final error = startError?.call();
    if (error != null) throw error;
    return RemoteUpload(id: 'u${nextId++}', path: path, size: size, offset: 0, sha256: sha256);
  }

  @override
  Future<UploadResult> sendUpload(RemoteUpload upload, File file, {Progress? onProgress, CancelToken? cancel}) async {
    log.add('send:${upload.id}');
    final gate = sendGate;
    if (gate != null) {
      // 像真的傳輸：按了取消就中斷，除非這一段已經送完（gate 先完成）。
      while (!gate.isCompleted) {
        if (cancel?.isCancelled ?? false) throw const CancelledException();
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }
    return UploadResult(path: upload.path, size: upload.size, state: 'created');
  }

  @override
  Future<void> cancelUpload(String id) async {
    log.add('cancel:$id');
    final error = cancelError?.call();
    if (error != null) throw error;
  }
}

class MemorySecrets implements SecretStore {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
  @override
  Future<void> delete(String key) async => values.remove(key);
}

Future<void> until(bool Function() condition, {Duration timeout = const Duration(seconds: 5)}) async {
  final end = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(end)) fail('等太久');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  late Directory dir;
  late File store;
  late File source;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('arthur-drive-queue');
    store = File('${dir.path}/queue.json');
    source = File('${dir.path}/a.txt');
    await source.writeAsString('hello');
  });
  tearDown(() async {
    try {
      await dir.delete(recursive: true);
    } on FileSystemException {
      // 測試留下的暫存檔：系統會清
    }
  });

  group('帳號', () {
    test('登出後換別的帳號登入：原本帳號的工作停著等，不會用新帳號送；原本的帳號回來才繼續', () async {
      final log = <String>[];
      String? current = 'b@example.com';
      final queue = TransferQueue(
        store: store,
        clientFor: (link, account) => FakeClient(log, account: account),
        currentAccount: () => current,
      );
      await queue.start();
      final job = queue.addUpload(
          space: 'drive', spaceName: '雲端硬碟', remotePath: 'a.txt', localPath: source.path, account: 'a@example.com');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(job.state, JobState.waitingForAccount);
      expect(job.message, contains('a@example.com'));
      expect(log, isEmpty, reason: '不能用 b 的帳號送 a 的工作');

      current = 'A@example.com';
      queue.accountChanged();
      await until(() => job.state == JobState.done);
      expect(log.first, 'start:a@example.com');
      await queue.stop();
    });

    test('不用登入的工作（公開連結）不管誰登入都照做，而且不帶帳號', () async {
      final log = <String>[];
      final queue = TransferQueue(
        store: store,
        clientFor: (link, account) => FakeClient(log, account: account),
        currentAccount: () => 'b@example.com',
      );
      await queue.start();
      final job = queue.addUpload(space: 'link', spaceName: '連結', remotePath: 'a.txt', localPath: source.path, link: 'code');
      await until(() => job.state == JobState.done);
      expect(log.first, 'start:null');
      await queue.stop();
    });

    test('舊版沒有記帳號的工作：當成讀進來時登入的帳號，並重寫佇列檔', () async {
      await store.writeAsString(jsonEncode([
        {
          'id': 'old1',
          'kind': 'upload',
          'space': 'drive',
          'space_name': '雲端硬碟',
          'remote_path': 'a.txt',
          'local_path': '/nowhere/a.txt',
          'state': 'cancelled',
          'created_at': '2026-12-06T01:00:00.000Z',
        }
      ]));
      final queue = TransferQueue(
        store: store,
        clientFor: (link, account) => FakeClient([], account: account),
        currentAccount: () => 'a@example.com',
      );
      await queue.start();
      expect(queue.jobs.single.account, 'a@example.com');
      final saved = jsonDecode(await store.readAsString()) as Map;
      expect((saved['jobs'] as List).single['account'], 'a@example.com');
      await queue.stop();
    });
  });

  group('連結的隨機碼', () {
    test('佇列檔裡不放隨機碼；重開時從 SecretStore 找回來', () async {
      final secrets = MemorySecrets();
      final first = TransferQueue(store: store, clientFor: (link, account) => FakeClient([]), secrets: secrets);
      first.addUpload(
          space: 'link', spaceName: '連結', remotePath: 'a.txt', localPath: source.path, link: 'secret-code', skipped: '略過');
      await first.stop();
      final text = await store.readAsString();
      expect(text, isNot(contains('secret-code')));
      expect(secrets.values.values, contains('secret-code'));

      final again = TransferQueue(store: store, clientFor: (link, account) => FakeClient([]), secrets: secrets);
      await again.start();
      expect(again.jobs.single.link, 'secret-code');
      // 清掉結束的工作後，沒人用的隨機碼也刪掉。
      again.clearFinished();
      await until(() => secrets.values.isEmpty);
      await again.stop();
    });

    test('舊版佇列檔裡的隨機碼搬進 SecretStore，重寫的檔案不再有它', () async {
      await store.writeAsString(jsonEncode([
        {
          'id': 'old1',
          'kind': 'download',
          'space': 'link',
          'space_name': '連結',
          'remote_path': 'a.txt',
          'local_path': '${dir.path}/out.txt',
          'link': 'plain-code',
          'state': 'failed',
          'message': '舊的失敗',
          'created_at': '2026-12-06T01:00:00.000Z',
        }
      ]));
      final secrets = MemorySecrets();
      final queue = TransferQueue(store: store, clientFor: (link, account) => FakeClient([]), secrets: secrets);
      await queue.start();
      expect(queue.jobs.single.link, 'plain-code');
      expect(secrets.values[TransferQueue.secretKey(linkRefOf('plain-code'))], 'plain-code');
      expect(await store.readAsString(), isNot(contains('plain-code')));
      await queue.stop();
    });

    test('找不到隨機碼的工作標成失敗並說明，不會當成不是經由連結去送', () async {
      final log = <String>[];
      final first = TransferQueue(store: store, clientFor: (link, account) => FakeClient(log), secrets: MemorySecrets());
      first.addUpload(space: 'link', spaceName: '連結', remotePath: 'a.txt', localPath: source.path, link: 'gone');
      await first.stop();
      final again = TransferQueue(store: store, clientFor: (link, account) => FakeClient(log), secrets: MemorySecrets());
      await again.start();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(again.jobs.single.state, JobState.failed);
      expect(again.jobs.single.message, TransferQueue.lostLinkMessage);
      again.retry(again.jobs.single.id);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(again.jobs.single.state, JobState.failed, reason: '重試也一樣，不會不帶連結送出');
      expect(log, isEmpty);
      await again.stop();
    });
  });

  group('佇列檔', () {
    test('同時存好幾次也不會寫壞', () async {
      final queue = TransferQueue(store: store, clientFor: (link, account) => FakeClient([]));
      for (var i = 0; i < 50; i++) {
        queue.addUpload(space: 'drive', spaceName: '雲端硬碟', remotePath: 'f$i.txt', localPath: source.path, skipped: '略過');
      }
      await Future.wait([queue.stop(), queue.stop(), queue.stop(), queue.stop()]);
      final saved = jsonDecode(await store.readAsString()) as Map;
      expect((saved['jobs'] as List).length, 50);
      expect(File('${store.path}.tmp').existsSync(), isFalse);
    });

    test('讀不懂的佇列檔改名留著，不刪', () async {
      await store.writeAsString('[{"id": "x", 壞掉');
      final queue = TransferQueue(store: store, clientFor: (link, account) => FakeClient([]));
      await queue.start();
      expect(queue.jobs, isEmpty);
      expect(queue.setAside, isNotNull);
      expect(await queue.setAside!.readAsString(), '[{"id": "x", 壞掉');
      await queue.stop();
    });
  });

  group('批次與版本', () {
    test('上傳資料夾的批次帶到開上傳的請求，也存進佇列檔（version 3），重開後還在', () async {
      final client = FakeClient([]);
      final queue = TransferQueue(store: store, clientFor: (link, account) => client);
      await queue.start();
      final job = queue.addUpload(
          space: 'drive', spaceName: '雲端硬碟', remotePath: '相簿/a.txt', localPath: source.path, batch: const Batch('b1', '相簿'));
      await until(() => job.state == JobState.done);
      expect(client.batches.single?.id, 'b1');
      expect(client.batches.single?.root, '相簿');
      await queue.stop();
      final saved = jsonDecode(await store.readAsString()) as Map;
      expect(saved['version'], 3);
      expect((saved['jobs'] as List).single['batch_id'], 'b1');

      final again = TransferQueue(store: store, clientFor: (link, account) => client);
      await again.start();
      expect(again.jobs.single.batch?.root, '相簿');
      await again.stop();
    });

    test('算檢查碼時說明裡寫百分比，一路往上到 100%；算完說明清掉，done／total 不拿來表示這一段', () async {
      final big = File('${dir.path}/big.bin');
      await big.writeAsBytes(List<int>.filled(4 * 1024 * 1024, 7));
      final client = FakeClient([]);
      final queue = TransferQueue(store: store, clientFor: (link, account) => client);
      final messages = <String>[];
      final doneWhileHashing = <int>[];
      final sub = queue.changes.listen((jobs) {
        for (final job in jobs) {
          final message = job.message;
          if (message != null && message.startsWith('正在計算檢查碼…') && message != '正在計算檢查碼…') {
            messages.add(message);
            doneWhileHashing.add(job.done);
          }
        }
      });
      await queue.start();
      final job = queue.addUpload(space: 'drive', spaceName: '雲端硬碟', remotePath: 'big.bin', localPath: big.path);
      await until(() => job.state == JobState.done);
      await sub.cancel();
      await queue.stop();
      final percents = [for (final m in messages) int.parse(RegExp(r'(\d+)%$').firstMatch(m)!.group(1)!)];
      expect(percents.length, greaterThan(1), reason: '分好幾塊讀，要看到好幾個百分比');
      expect(percents, orderedEquals([...percents]..sort()), reason: '只往上');
      expect(percents.toSet().length, percents.length, reason: '同一個數字不重複通知');
      expect(percents.last, 100);
      expect(doneWhileHashing.every((done) => done == 0), isTrue, reason: '算檢查碼時 done 不動');
      expect(job.message, isNull);
    });

    test('version 2 的佇列檔照樣讀得懂，沒有批次', () async {
      await store.writeAsString(jsonEncode({
        'version': 2,
        'jobs': [
          {
            'id': 'v2',
            'kind': 'download',
            'space': 'drive',
            'space_name': '雲端硬碟',
            'remote_path': 'a.txt',
            'local_path': '/nowhere/a.txt',
            'account': null,
            'state': 'cancelled',
            'created_at': '2026-12-06T01:00:00.000Z',
          }
        ],
        'discards': [],
      }));
      final queue = TransferQueue(store: store, clientFor: (link, account) => FakeClient([]));
      await queue.start();
      expect(queue.jobs.single.id, 'v2');
      expect(queue.jobs.single.batch, isNull);
      expect(queue.setAside, isNull);
      await queue.stop();
    });

    test('服務說 App 太舊（426）：工作不算失敗、留在佇列，佇列停下來', () async {
      final client = FakeClient([])..startError = () => AppTooOld(426, 'app_too_old', '要先更新', extra: {'min': '1.1.0'});
      final queue = TransferQueue(store: store, clientFor: (link, account) => client);
      await queue.start();
      final first = queue.addUpload(space: 'drive', spaceName: '雲端硬碟', remotePath: 'a.txt', localPath: source.path);
      await until(() => queue.waitingForUpdate);
      final second = queue.addUpload(space: 'drive', spaceName: '雲端硬碟', remotePath: 'b.txt', localPath: source.path);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(first.state, JobState.queued);
      expect(second.state, JobState.queued);
      expect(client.log.where((e) => e.startsWith('start')).length, 1, reason: '停下來之後不再送');
      await queue.stop();
    });

    test('426 之後服務把最低版本降下來：resumeAfterUpdate 後佇列接著傳', () async {
      final client = FakeClient([])..startError = () => AppTooOld(426, 'app_too_old', '要先更新', extra: {'min': '1.1.0'});
      final queue = TransferQueue(store: store, clientFor: (link, account) => client);
      await queue.start();
      final first = queue.addUpload(space: 'drive', spaceName: '雲端硬碟', remotePath: 'a.txt', localPath: source.path);
      await until(() => queue.waitingForUpdate);
      final second = queue.addUpload(space: 'drive', spaceName: '雲端硬碟', remotePath: 'b.txt', localPath: source.path);

      client.startError = null;
      queue.resumeAfterUpdate();
      expect(queue.waitingForUpdate, isFalse);
      await until(() => first.state == JobState.done && second.state == JobState.done);
      await queue.stop();
    });
  });

  group('登入失效只停同一個身分', () {
    test('A 帳號的工作被回 401：B 帳號與公開連結的工作照跑，A 的其他工作一起等；A 重新登入後繼續', () async {
      final log = <String>[];
      var aExpired = true;
      // 不給 currentAccount（不分帳號），才能讓 A、B 兩個帳號的工作在同一個佇列裡同時能跑。
      final queue = TransferQueue(
        store: store,
        clientFor: (link, account) => FakeClient(log, account: account)
          ..startError = () => sameAccount(account, 'a@example.com') && aExpired
              ? ArthurDriveException(401, 'unauthorized', '登入已失效')
              : null,
        secrets: MemorySecrets(),
      );
      await queue.start();
      TransferJob add(String name, {String? account, String? link}) => queue.addUpload(
          space: 'drive', spaceName: '雲端硬碟', remotePath: name, localPath: source.path, account: account, link: link);

      final a1 = add('a1.txt', account: 'a@example.com');
      await until(() => a1.state == JobState.needsLogin);
      final b1 = add('b1.txt', account: 'b@example.com');
      final pub = add('p1.txt', link: 'public-link-code');
      final a2 = add('a2.txt', account: 'A@example.com');
      await until(() => b1.state == JobState.done && pub.state == JobState.done);
      expect(a2.state, JobState.needsLogin, reason: '同一個帳號（不分大小寫）的工作一起等，不再送');
      expect(log.where((e) => e == 'start:a@example.com' || e == 'start:A@example.com').length, 1);
      expect(queue.waitingForLogin, isTrue);
      expect(queue.waitingForLoginAs(account: 'a@example.com'), isTrue);
      expect(queue.waitingForLoginAs(account: 'b@example.com'), isFalse);
      expect(queue.waitingForLoginAs(link: 'public-link-code'), isFalse);
      expect(queue.waitingForLoginAs(link: 'public-link-code', account: 'a@example.com'), isFalse,
          reason: '經由連結＋A 帳號是另一個身分');

      aExpired = false;
      queue.resumeAfterLogin();
      await until(() => a1.state == JobState.done && a2.state == JobState.done);
      expect(queue.waitingForLogin, isFalse);
      await queue.stop();
    });

    test('公開連結的工作被回 401（連結改成要登入）：一般登入的工作照跑', () async {
      final log = <String>[];
      final queue = TransferQueue(
        store: store,
        clientFor: (link, account) => FakeClient(log, account: account)
          ..startError = () => link != null ? ArthurDriveException(401, 'login_required', '要登入') : null,
        secrets: MemorySecrets(),
        currentAccount: () => 'a@example.com',
      );
      await queue.start();
      final pub = queue.addUpload(
          space: 'drive', spaceName: '雲端硬碟', remotePath: 'p.txt', localPath: source.path, link: 'locked-link');
      await until(() => pub.state == JobState.needsLogin);
      final mine = queue.addUpload(
          space: 'drive', spaceName: '雲端硬碟', remotePath: 'm.txt', localPath: source.path, account: 'a@example.com');
      await until(() => mine.state == JobState.done);
      expect(queue.waitingForLoginAs(link: 'locked-link'), isTrue);
      expect(queue.waitingForLoginAs(account: 'a@example.com'), isFalse);
      await queue.stop();
    });
  });

  group('取消', () {
    test('開上傳的請求還在路上時取消：回來後請服務丟掉那個上傳', () async {
      final log = <String>[];
      final client = FakeClient(log)..startGate = Completer<void>();
      final queue = TransferQueue(store: store, clientFor: (link, account) => client);
      await queue.start();
      final job = queue.addUpload(space: 'drive', spaceName: '雲端硬碟', remotePath: 'a.txt', localPath: source.path);
      await until(() => log.contains('start:null'));
      await queue.cancel(job.id);
      client.startGate!.complete();
      await until(() => log.contains('cancel:u1'));
      expect(job.state, JobState.cancelled);
      expect(log, isNot(contains('send:u1')));
      await queue.stop();
    });

    test('取消的同時剛好傳完：維持取消，說明已經傳完', () async {
      final log = <String>[];
      final client = FakeClient(log)..sendGate = Completer<void>();
      final queue = TransferQueue(store: store, clientFor: (link, account) => client);
      await queue.start();
      final job = queue.addUpload(space: 'drive', spaceName: '雲端硬碟', remotePath: 'a.txt', localPath: source.path);
      await until(() => log.contains('send:u1'));
      client.sendGate!.complete(); // 最後一段已經送完、回應還在路上
      await queue.cancel(job.id);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(job.state, JobState.cancelled);
      expect(job.message, contains('已經傳完'));
      await queue.stop();
    });

    test('請服務丟掉失敗（忙）就記下來，之後再請', () async {
      final log = <String>[];
      var busy = true;
      final client = FakeClient(log)
        ..sendGate = Completer<void>()
        ..cancelError = () => busy ? ArthurDriveException(503, 'busy', '忙') : null;
      final queue = TransferQueue(store: store, clientFor: (link, account) => client);
      await queue.start();
      final job = queue.addUpload(space: 'drive', spaceName: '雲端硬碟', remotePath: 'a.txt', localPath: source.path);
      await until(() => log.contains('send:u1'));
      await queue.cancel(job.id);
      expect(queue.pendingDiscards.single.uploadId, 'u1');
      expect(queue.pendingDiscards.single.nextTry, isNotNull);
      await queue.stop();

      // 重開後照樣記得
      busy = false;
      final again = TransferQueue(store: store, clientFor: (link, account) => client);
      await again.start();
      expect(again.pendingDiscards.single.uploadId, 'u1');
      again.retryNow();
      await until(() => again.pendingDiscards.isEmpty);
      expect(log.where((l) => l == 'cancel:u1').length, 2);
      await again.stop();
    });
  });

  group('重新登入', () {
    late HttpServer server;
    var requests = 0;
    setUp(() async {
      requests = 0;
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        requests++;
        request.response
          ..statusCode = 401
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'error': 'unauthorized', 'message': '登入已失效'}));
        await request.response.close();
      });
    });
    tearDown(() => server.close(force: true));

    test('重新登入換成別的帳號（丟錯）或沒換好憑證：原本的請求不再送', () async {
      final client = UserClient(baseUrl: Uri.parse('http://127.0.0.1:${server.port}'), userAgent: 'test')..token = 'old';
      client.reauthenticate = () async => throw ArthurDriveException(401, 'account_changed', '換了帳號');
      await expectLater(client.delete('drive', 'a.txt'), throwsA(isA<ArthurDriveException>().having((e) => e.code, 'code', 'account_changed')));
      expect(requests, 1);

      client.token = 'old';
      client.reauthenticate = () async => client.token = null;
      await expectLater(client.delete('drive', 'a.txt'), throwsA(isA<ArthurDriveException>().having((e) => e.status, 'status', 401)));
      expect(requests, 2);
      client.close();
    });
  });
}
