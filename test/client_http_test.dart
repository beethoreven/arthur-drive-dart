// 對一個本機的假伺服器送真的 HTTP 請求：看用戶端送出的標頭、怎麼讀回應。
import 'dart:convert';
import 'dart:io';

import 'package:arthur_drive/arthur_drive.dart';
import 'package:test/test.dart';

void main() {
  late HttpServer server;
  late UserClient client;
  final seen = <HttpRequest>[];
  late Future<void> Function(HttpRequest request) handle;

  setUp(() async {
    seen.clear();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      seen.add(request);
      await handle(request);
    });
    client = UserClient(baseUrl: Uri.parse('http://127.0.0.1:${server.port}'), userAgent: 'ArthurDriveApp/1.1.0 (Windows 10)');
    client.token = 't';
  });
  tearDown(() async {
    client.close();
    await server.close(force: true);
  });

  Future<void> reply(HttpRequest request, int status, [Object? body, Map<String, String> headers = const {}]) async {
    request.response.statusCode = status;
    headers.forEach(request.response.headers.set);
    if (body != null) {
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(body));
    }
    await request.response.close();
  }

  test('新的一批的識別是 UUID 格式，每次不同', () {
    final a = Batch.create('相簿'), b = Batch.create('相簿');
    expect(a.id, matches(RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$')));
    expect(a.id, isNot(b.id));
    expect(a.root, '相簿');
  });

  test('在空間最上層的一批：根目錄是空字串，標頭照樣帶（不丟例外）', () {
    final top = Batch.create('');
    expect(top.headers['X-Arthur-Batch'], top.id);
    expect(top.headers['X-Arthur-Batch-Root'], '');
    expect(const Batch('b', '/').headers['X-Arthur-Batch-Root'], '');
  });

  test('ping 帶服務設的 App 最低版本；沒設是 null', () async {
    handle = (r) => reply(r, 200, {'version': '1.1.0', 'login_ready': true, 'min_app_version': '1.1.0'});
    expect((await client.ping()).minAppVersion, '1.1.0');
    handle = (r) => reply(r, 200, {'version': '1.1.0', 'login_ready': true, 'min_app_version': null});
    expect((await client.ping()).minAppVersion, isNull);
  });

  test('426 變成 AppTooOld（帶最低版本），並通知 onAppTooOld', () async {
    AppTooOld? told;
    client.onAppTooOld = (e) => told = e;
    handle = (r) => reply(r, 426, {'error': 'app_too_old', 'message': '要先更新', 'min': '1.2.0'});
    final error = await client.me().then<Object?>((_) => null, onError: (Object e) => e);
    expect(error, isA<AppTooOld>());
    expect((error as AppTooOld).min, '1.2.0');
    expect(told, same(error));
  });

  test('縮圖：200 拿到內容與 ETag；帶 If-None-Match 時 304 沿用；415 回 null', () async {
    handle = (r) async {
      if (r.uri.path.endsWith('/thumbnail/%E7%9B%B8%E7%B0%BF/a.jpg') == false) return reply(r, 404, {'error': 'not_found'});
      if (r.headers.value('if-none-match') == '"5-9"') return reply(r, 304, null, {'ETag': '"5-9"'});
      r.response.headers.set('ETag', '"5-9"');
      r.response.headers.contentType = ContentType('image', 'webp');
      r.response.add([1, 2, 3]);
      await r.response.close();
    };
    final first = await client.thumbnail('drive', '相簿/a.jpg');
    expect(first!.bytes, [1, 2, 3]);
    expect(first.etag, '"5-9"');
    expect(seen.last.headers.value('authorization'), 'Bearer t');
    final again = await client.thumbnail('drive', '相簿/a.jpg', etag: first.etag);
    expect(again!.notModified, isTrue);

    handle = (r) => reply(r, 415, {'error': 'no_thumbnail'});
    expect(await client.thumbnail('drive', 'x.heic'), isNull);
  });

  test('批次的兩個標頭帶在開續傳與換下載票的請求上，資料夾路徑 percent-encode', () async {
    handle = (r) async {
      await r.drain<void>();
      if (r.uri.path.endsWith('/resumable')) {
        return reply(r, 201, {'id': 'u1', 'path': '相簿/a.txt', 'size': 1, 'offset': 0, 'sha256': 'x'});
      }
      return reply(r, 404, {'error': 'not_found', 'message': '不在了'});
    };
    const batch = Batch('b-1', '相簿 2026');
    await client.startUpload('drive', '相簿 2026/a.txt', 1, 'x', batch: batch);
    expect(seen.last.headers.value('x-arthur-batch'), 'b-1');
    expect(seen.last.headers.value('x-arthur-batch-root'), '%E7%9B%B8%E7%B0%BF%202026');
    expect(Uri.decodeComponent(seen.last.headers.value('x-arthur-batch-root')!), '相簿 2026');

    final dir = await Directory.systemTemp.createTemp('arthur-drive-batch');
    addTearDown(() => dir.delete(recursive: true));
    await expectLater(client.download('drive', '相簿 2026/a.txt', File('${dir.path}/a.txt'), batch: batch),
        throwsA(isA<ArthurDriveException>()));
    expect(seen.last.uri.path, endsWith('/tickets'));
    expect(seen.last.headers.value('x-arthur-batch'), 'b-1');

    await client.startUpload('drive', 'b.txt', 1, 'x');
    expect(seen.last.headers.value('x-arthur-batch'), isNull, reason: '單獨的檔案不帶');
  });

  test('下載的檔案在 Windows 上帶「從網路來的」標記，其他系統只有檔案本身', () async {
    handle = (r) async {
      if (r.uri.path.endsWith('/tickets')) return reply(r, 200, {'url': '/web/v1/download/x', 'expires_in': 60});
      r.response.contentLength = 5;
      r.response.write('hello');
      await r.response.close();
    };
    final dir = await Directory.systemTemp.createTemp('arthur-drive-mark');
    addTearDown(() => dir.delete(recursive: true));
    final file = await client.download('drive', '報告.docx', File('${dir.path}${Platform.pathSeparator}報告.docx'));
    expect(await file.readAsString(), 'hello');
    expect(await dir.list().length, 1);
    if (Platform.isWindows) {
      expect(await File('${file.path}:Zone.Identifier').readAsString(), '[ZoneTransfer]\r\nZoneId=3\r\n');
    }
  });
}
