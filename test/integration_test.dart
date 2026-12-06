/// 對拋棄式的阿舍雲服務跑一次（tool/fake_host.py）。
///
/// 要設 ARTHUR_DRIVE_HOST_PYTHON＝阿舍雲服務虛擬環境的 python（例如 …/arthur-drive-host/.venv/Scripts/python.exe）；
/// 沒設就略過。
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:arthur_drive/arthur_drive.dart';
import 'package:test/test.dart';

const ua = 'ArthurDriveApp/0.1.0 (Windows 10)';

void main() {
  final python = Platform.environment['ARTHUR_DRIVE_HOST_PYTHON'];
  if (python == null || python.isEmpty) {
    test('整合測試（略過：沒有設 ARTHUR_DRIVE_HOST_PYTHON）', () {}, skip: true);
    return;
  }

  late Process host;
  late Map<String, dynamic> info;
  late Uri base;
  late Directory scratch;

  setUpAll(() async {
    host = await Process.start(python, ['tool/fake_host.py'], environment: {'PYTHONUTF8': '1'});
    host.stderr.transform(utf8.decoder).listen((_) {});
    final line = await host.stdout.transform(utf8.decoder).transform(const LineSplitter()).first.timeout(const Duration(seconds: 60));
    info = jsonDecode(line) as Map<String, dynamic>;
    base = Uri.parse('http://127.0.0.1:${info['public_port']}');
    scratch = await Directory.systemTemp.createTemp('arthur-drive-dart-');
  });

  tearDownAll(() async {
    await host.stdin.close();
    await host.exitCode.timeout(const Duration(seconds: 20), onTimeout: () {
      host.kill();
      return -1;
    });
    await scratch.delete(recursive: true);
  });

  UserClient client() => UserClient(baseUrl: base, userAgent: ua);

  test('擁有者：登入、列出、上傳（續傳）、下載、改名、刪除', () async {
    final c = client();
    expect((await c.ping()).loginReady, isTrue);
    final session = await c.login('good:owner@example.com');
    expect(session.role, 'owner');
    final me = await c.me();
    expect(me.isOwner, isTrue);
    expect(me.spaces.single.id, 'drive');
    final root = await c.list('drive', '');
    expect(root.entries.where((e) => e.isDir).map((e) => e.name), containsAll(['共用', '公開', '相片']));

    final file = File('${scratch.path}/大檔.bin');
    final data = List<int>.generate(20 * 1024 * 1024 + 123, (i) => i % 251);
    await file.writeAsBytes(data);
    final progress = <int>[];
    final result = await c.uploadFile('drive', '相片/大檔.bin', file, onProgress: (done, _) => progress.add(done));
    expect(result.state, 'created');
    expect(progress.last, data.length);
    expect(await File('${info['data']}/相片/大檔.bin').length(), data.length);

    final again = await c.uploadCheck('drive', '相片/大檔.bin', data.length);
    expect(again, isTrue, reason: '同名的檔案存在');
    final same = await c.uploadFile('drive', '相片/大檔.bin', file, overwrite: true);
    expect(same.state, 'unchanged', reason: '內容一樣不動');

    // 資料夾資訊：跟磁碟上實際的大小與數目一樣。
    var size = 0, folders = 0, files = 0;
    await for (final item in Directory('${info['data']}/相片').list(recursive: true)) {
      if (item is Directory) {
        folders++;
      } else if (item is File) {
        files++;
        size += await item.length();
      }
    }
    final stats = await c.stats('drive', '相片');
    expect([stats.path, stats.size, stats.folders, stats.files], ['相片', size, folders, files]);
    final one = await c.stats('drive', '相片/大檔.bin');
    expect([one.size, one.folders, one.files], [data.length, 0, 1]);
    await expectLater(c.stats('drive', '沒有這個'), throwsA(isA<ArthurDriveException>().having((e) => e.status, 'status', 404)));

    final saved = await c.download('drive', '相片/大檔.bin', File('${scratch.path}/下載.bin'));
    expect(await saved.length(), data.length);

    final preview = await c.previewBytes('drive', '公開/說明.txt');
    expect(utf8.decode(preview), contains('hello'));

    // 往下層搜尋：從最上層找得到子資料夾裡的檔案，path 是完整位置。
    final found = await c.search('drive', '', '說明');
    final hit = found.entries.firstWhere((e) => e.path == '公開/說明.txt');
    expect([hit.name, hit.isDir, found.truncated], ['說明.txt', false, false]);
    expect((await c.search('drive', '公開', '說明')).entries.map((e) => e.path), contains('公開/說明.txt'));
    expect((await c.search('drive', '相片', '說明')).entries, isEmpty);
    await expectLater(c.search('drive', '', '  '), throwsA(isA<ArthurDriveException>().having((e) => e.status, 'status', 400)));
    await expectLater(
        c.search('drive', '公開/說明.txt', '說明'), throwsA(isA<ArthurDriveException>().having((e) => e.status, 'status', 409)));

    await c.mkdir('drive', '新資料夾');
    final renamed = await c.rename('drive', '新資料夾', '改過的名字');
    expect(renamed, '改過的名字');
    await c.delete('drive', '改過的名字');
    expect((await c.list('drive', '')).entries.any((e) => e.name == '改過的名字'), isFalse);
    c.close();
  });

  test('續傳：送一半、問位置、接著送', () async {
    final c = client();
    await c.login('good:owner@example.com');
    final file = File('${scratch.path}/續傳.bin');
    final data = List<int>.generate(9 * 1024 * 1024, (i) => (i * 7) % 256);
    await file.writeAsBytes(data);
    final digest = await sha256OfFile(file);
    final upload = await c.startUpload('drive', '續傳.bin', data.length, digest);
    // 只送前 5 MB（像是送到一半 App 被關掉）：服務記下收到的部分。
    final first = await c.transport.open(
      'PATCH',
      '/web/v1/resumable/${upload.id}',
      headers: {'Upload-Offset': '0', 'Content-Type': 'application/offset+octet-stream'},
      body: data.sublist(0, 5 * 1024 * 1024),
    );
    expect(first.statusCode, 200);
    await first.drain<void>();
    final status = await c.uploadStatus(upload.id);
    expect(status.offset, 5 * 1024 * 1024);
    final result = await c.sendUpload(status, file);
    expect(result.state, 'created');
    expect(await File('${info['data']}/續傳.bin').length(), data.length);
    c.close();
  });

  test('被分享的人只看得到分享，連結照網頁的流程', () async {
    final c = client();
    await c.login('good:friend@example.com');
    final me = await c.me();
    expect(me.spaces.single.name, '共用');
    expect(me.spaces.single.role, Role.editor);
    c.close();

    final visitor = client()..link = info['public_link'] as String;
    final link = await visitor.linkInfo();
    expect(link.role, Role.viewer);
    expect((await visitor.list('link', '')).entries.single.name, '說明.txt');
    visitor.close();

    final signedIn = client()..link = info['signed_in_link'] as String;
    await expectLater(signedIn.linkInfo(), throwsA(isA<ArthurDriveException>().having((e) => e.code, 'code', 'login_required')));
    await signedIn.login('good:stranger@example.com');
    final inbox = await signedIn.linkInfo();
    expect(inbox.role, Role.editor);
    signedIn.close();
  });

  test('登出所有裝置：每個登入都失效，成功才忘掉這裡的憑證', () async {
    final here = client();
    final there = client();
    await here.login('good:friend@example.com');
    await there.login('good:friend@example.com');
    expect(await here.logoutAll(), greaterThanOrEqualTo(2));
    expect(here.token, isNull);
    await expectLater(there.me(), throwsA(isA<ArthurDriveException>().having((e) => e.status, 'status', 401)));

    // 失敗（這裡的憑證已經作廢）：丟出錯誤，憑證照留著。
    final stale = client()..token = 'not-a-real-token';
    await expectLater(stale.logoutAll(), throwsA(isA<ArthurDriveException>()));
    expect(stale.token, 'not-a-real-token');
    for (final c in [here, there, stale]) {
      c.close();
    }
  });

  test('佇列：上傳與下載排隊完成，連不上時等待', () async {
    String? token;
    final login = client();
    token = (await login.login('good:owner@example.com')).token;
    login.close();
    final store = File('${scratch.path}/queue.json');
    final queue = TransferQueue(store: store, clientFor: (link, account) => client()..token = token);
    await queue.start();
    final file = File('${scratch.path}/佇列.txt');
    await file.writeAsString('queued upload');
    final up = queue.addUpload(space: 'drive', spaceName: '我的雲端硬碟', remotePath: '佇列.txt', localPath: file.path);
    final down = queue.addDownload(
        space: 'drive', spaceName: '我的雲端硬碟', remotePath: '公開/說明.txt', localPath: '${scratch.path}/下載的說明.txt');
    await queue.changes.firstWhere((jobs) => jobs.every((j) => j.state.finished)).timeout(const Duration(seconds: 30));
    expect(queue.jobs.firstWhere((j) => j.id == up.id).state, JobState.done);
    expect(queue.jobs.firstWhere((j) => j.id == down.id).state, JobState.done);
    expect(await File('${scratch.path}/下載的說明.txt').readAsString(), contains('hello'));

    final offline = TransferQueue(
      store: File('${scratch.path}/queue2.json'),
      clientFor: (link, account) => UserClient(baseUrl: Uri.parse('http://127.0.0.1:9'), userAgent: ua)..token = token,
    );
    await offline.start();
    offline.addUpload(space: 'drive', spaceName: '我的雲端硬碟', remotePath: '離線.txt', localPath: file.path);
    final waiting = await offline.changes.firstWhere((jobs) => jobs.single.state == JobState.offline).timeout(const Duration(seconds: 30));
    expect(waiting.single.nextTry, isNotNull);
    await offline.stop();
    await queue.stop();
    final reloaded = (jsonDecode(await File('${scratch.path}/queue2.json').readAsString()) as Map)['jobs'] as List;
    expect(reloaded.single['remote_path'], '離線.txt', reason: '佇列存起來，App 重開後接著做');
  });
}
