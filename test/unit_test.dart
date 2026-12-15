import 'dart:convert';
import 'dart:io';

import 'package:arthur_drive/arthur_drive.dart';
import 'package:test/test.dart';

void main() {
  group('規則', () {
    test('回應分類跟 Python 版相同', () {
      expect(classify(200, null, method: 'GET'), Outcome.ok);
      expect(classify(404, 'not_found', method: 'DELETE'), Outcome.ok, reason: '要刪的本來就不在');
      expect(classify(502, null, method: 'GET'), Outcome.offline, reason: '不是阿舍雲的回應');
      expect(classify(503, 'public_disabled', method: 'GET'), Outcome.offline);
      expect(classify(401, 'unauthorized', method: 'GET'), Outcome.auth);
      expect(classify(429, 'rate_limited', method: 'GET'), Outcome.retry);
      expect(classify(507, 'quota_exceeded', method: 'PUT'), Outcome.retry);
      expect(classify(403, 'no_access', method: 'GET'), Outcome.reject);
    });

    test('重試間隔加倍、有上限、尊重 Retry-After', () {
      double mid() => 0.5;
      expect(backoff(1, rng: mid), const Duration(seconds: 30));
      expect(backoff(2, rng: mid), const Duration(seconds: 60));
      expect(backoff(20, rng: mid), const Duration(hours: 1));
      expect(backoff(1, retryAfter: 90, rng: mid), const Duration(seconds: 90));
    });

    test('連不上時照清醒時段決定下一次再試', () {
      double mid() => 0.5;
      final now = DateTime.utc(2026, 12, 6, 3);
      expect(nextProbe(now, null, mid), now.add(const Duration(minutes: 5)), reason: '不知道時段');
      final inWindow = [Span(now.subtract(const Duration(hours: 1)), now.add(const Duration(hours: 1)))];
      expect(nextProbe(now, inWindow, mid), now.add(const Duration(minutes: 2)));
      final soon = now.add(const Duration(minutes: 3));
      final upcoming = [Span(soon, soon.add(const Duration(hours: 2)))];
      expect(nextProbe(now, upcoming, mid), soon.add(const Duration(seconds: 45)), reason: '時段開始後 45 秒');
    });

    test('名稱照 Windows 的規則檢查、轉成 NFC', () {
      expect(checkName('報告.pdf'), isNull);
      expect(checkName('a:b'), isNotNull);
      expect(checkName('CON'), isNotNull);
      expect(checkName('con.txt'), isNotNull);
      expect(checkName('結尾.'), isNotNull);
      expect(normalizePath('/相片//'.replaceAll('//', '/')), '相片');
      expect(normalizeName('é'), 'é');
      expect(() => normalizePath(r'a\b'), throwsArgumentError);
      expect(() => normalizePath('a/../b'), throwsArgumentError);
      expect(normalizePath('', allowRoot: true), '');
    });
  });

  group('網址', () {
    test('跟網頁的 route.js 同一套', () {
      final link = DriveRoute.fromUri(Uri.parse('https://x.github.io/arthur-drive-web/#link=abc&path=a%2Fb'));
      expect(link.link, 'abc');
      expect(link.space, 'link');
      expect(link.path, 'a/b');
      final share = DriveRoute.parse('#space=s12&path=%E7%9B%B8%E7%89%87');
      expect(share.shareId, 12);
      expect(share.path, '相片');
      expect(DriveRoute.parse('').space, isNull);
      expect(DriveRoute.parse(share.toFragment()), share);
      expect(const DriveRoute(space: 'drive').shareId, isNull);
    });

    test('項目的網址：#item=<代號>', () {
      final item = DriveRoute.fromUri(Uri.parse('https://x.github.io/arthur-drive-web/#item=AbC-_123'));
      expect(item.item, 'AbC-_123');
      expect(item.space, isNull);
      expect(item.isLink, isFalse);
      expect(item.toFragment(), 'item=AbC-_123');
      expect(DriveRoute.parse(item.toFragment()), item);
      expect(DriveRoute.parse('#link=L&item=X').isLink, isTrue, reason: '連結優先');
      expect(UserClient.isItemCode('AbCdEfGhIjKlMnOpQr-_12'), isTrue);
      for (final bad in ['..', '.', 'AbCdEfGhIjKlMnOpQr-_1', 'AbCdEfGhIjKlMnOpQr-.12', '']) {
        expect(UserClient.isItemCode(bad), isFalse, reason: bad);
      }
    });
  });

  group('資料', () {
    test('資料夾在前、數字照數值排', () {
      Entry e(String name, {bool dir = false}) => Entry(name: name, path: name, isDir: dir, typeName: '');
      final items = [e('第10集'), e('第2集'), e('B', dir: true), e('a.txt')]..sort(compareEntries);
      expect(items.map((x) => x.name).toList(), ['B', 'a.txt', '第2集', '第10集']);
      expect(naturalCompare('第2集', '第10集'), lessThan(0));
    });

    test('解析清單與時段', () {
      final listing = Listing.fromJson({
        'type': 'dir',
        'name': '相片',
        'path': '相片',
        'role': 'editor',
        'entries': [
          {'name': 'a.jpg', 'type': 'file', 'type_name': 'JPEG 影像', 'size': 10, 'mtime': '2026-12-06T01:00:00Z', 'preview': 'image'},
          {'name': '舊', 'type': 'dir', 'type_name': '資料夾', 'mtime': '2026-12-06T01:00:00Z', 'preview': null},
        ],
      });
      expect(listing.role, Role.editor);
      expect(listing.entries.first.path, '相片/a.jpg');
      expect(listing.entries.first.preview, PreviewKind.image);
      final schedule = Schedule.fromJson({
        'windows': [
          {'start': '2026-12-06T01:00:00Z', 'end': '2026-12-06T16:00:00Z'}
        ],
        'awake_until': '2026-12-06T16:00:00Z',
      });
      expect(schedule.windows.single.end, DateTime.utc(2026, 12, 6, 16));
    });
  });

  test('請求太多（429）是等一下再試，不是離線也不是登出', () {
    expect(classify(429, 'rate_limited', method: 'GET'), Outcome.retry);
    final e = ArthurDriveException(429, 'rate_limited', '請求太多，稍後再試', retryAfter: 30);
    expect(describeError(e), '請求太多，稍後再試（約 30 秒後）');
    expect(backoff(1, retryAfter: 30, rng: () => 0.5), greaterThanOrEqualTo(const Duration(seconds: 30)));
  });

  test('資料夾資訊照服務的欄位解析，缺的當 0', () {
    final stats = FolderStats.fromJson({'path': '2026', 'size': 3435973837, 'folders': 12, 'files': 345});
    expect([stats.path, stats.size, stats.folders, stats.files], ['2026', 3435973837, 12, 345]);
    final empty = FolderStats.fromJson({'path': ''});
    expect([empty.size, empty.folders, empty.files], [0, 0, 0]);
    expect([stats.truncated, empty.truncated], [false, false], reason: '舊版的服務沒有 truncated：當成算完了');
    expect(FolderStats.fromJson({'path': '', 'truncated': true}).truncated, isTrue);
  });

  group('佇列', () {
    test('略過的上傳直接記成取消並寫原因，不會送出', () async {
      final dir = await Directory.systemTemp.createTemp('arthur-drive-queue');
      addTearDown(() => dir.delete(recursive: true));
      var asked = 0;
      final queue = TransferQueue(
        store: File('${dir.path}/queue.json'),
        clientFor: (link, account) {
          asked++;
          throw StateError('不該送出');
        },
      );
      await queue.start();
      final job = queue.addUpload(
          space: 'drive', spaceName: '雲端硬碟', remotePath: 'a.txt', localPath: '${dir.path}/a.txt', skipped: '已略過（有同名的檔案）');
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(job.state, JobState.cancelled);
      expect(job.message, '已略過（有同名的檔案）');
      expect(asked, 0);
      await queue.stop();
    });

    test('重開時取不回檔案存取權的上傳標成失敗並說明，取得回來的照常排隊', () async {
      final dir = await Directory.systemTemp.createTemp('arthur-drive-queue');
      addTearDown(() => dir.delete(recursive: true));
      final store = File('${dir.path}/queue.json');
      // 連不上的位址：照常排隊的那件只會變成等待連線。
      UserClient offline(String? link, String? account) => UserClient(baseUrl: Uri.parse('http://127.0.0.1:9'), userAgent: 'test');
      final first = TransferQueue(store: store, clientFor: offline, schedule: () => null);
      // 不 start：只用來把兩件工作寫進佇列檔。
      final lost = first.addUpload(space: 'drive', spaceName: '雲端硬碟', remotePath: 'a.txt', localPath: '/x/a.txt', localAccess: 'bad');
      final kept = first.addUpload(space: 'drive', spaceName: '雲端硬碟', remotePath: 'b.txt', localPath: '/x/b.txt', localAccess: 'good');
      final plain = first.addUpload(space: 'drive', spaceName: '雲端硬碟', remotePath: 'c.txt', localPath: '/x/c.txt');
      await first.stop();
      expect((jsonDecode(await store.readAsString()) as Map)['jobs'], contains(containsPair('local_access', 'bad')));

      final asked = <String>[];
      final again = TransferQueue(
        store: store,
        clientFor: offline,
        regainAccess: (job) async {
          asked.add(job.localAccess!);
          return job.localAccess == 'good';
        },
      );
      await again.start();
      final byId = {for (final j in again.jobs) j.id: j};
      expect(asked, ['bad', 'good'], reason: '沒有存取資料的不用問');
      expect(byId[lost.id]!.state, JobState.failed);
      expect(byId[lost.id]!.message, TransferQueue.lostAccessMessage);
      expect(byId[kept.id]!.state, isNot(JobState.failed));
      expect(byId[plain.id]!.state, isNot(JobState.failed));
      await again.stop();
    });
  });
}
