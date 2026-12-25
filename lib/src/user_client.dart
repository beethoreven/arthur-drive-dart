/// 登入的人（或經由連結的人）用的用戶端：走公開入口的 /web/v1，跟網頁用同一套 API。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'errors.dart';
import 'models.dart';
import 'rules.dart' as rules;
import 'transport.dart';
import 'web_mark.dart';

/// 登入後拿到的阿舍雲登入憑證。
class Session {
  const Session({required this.token, required this.email, this.name, required this.role});

  factory Session.fromJson(Map json) => Session(
        token: json['token'] as String,
        email: json['email'] as String,
        name: json['name'] as String?,
        role: (json['role'] as String?) ?? 'user',
      );

  final String token;
  final String email;
  final String? name;
  final String role;

  Map<String, Object?> toJson() => {'token': token, 'email': email, 'name': name, 'role': role};
}

/// 服務的基本資訊（不用登入）。
class ServiceInfo {
  const ServiceInfo({required this.version, required this.googleClientId, required this.loginReady, this.minAppVersion});

  factory ServiceInfo.fromJson(Map json) => ServiceInfo(
        version: (json['version'] as String?) ?? '',
        googleClientId: json['google_client_id'] as String?,
        loginReady: json['login_ready'] == true,
        minAppVersion: json['min_app_version'] as String?,
      );

  final String version;
  final String? googleClientId;
  final bool loginReady;

  /// 服務設的 App 最低版本（null＝不限制）。App 低於它時，其他請求會被回 426。
  final String? minAppVersion;
}

/// 同一批的請求（上傳一個資料夾、批次下載）：服務把它們的活動紀錄合成一筆。
class Batch {
  const Batch(this.id, this.root);

  /// 新的一批：識別是隨機的 UUID（第 4 版）。
  factory Batch.create(String root) {
    final random = Random.secure();
    final bytes = [for (var i = 0; i < 16; i++) random.nextInt(256)];
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    final hex = [for (final b in bytes) b.toRadixString(16).padLeft(2, '0')].join();
    return Batch(
        '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}',
        root);
  }

  /// 用戶端產生，一批一個（例如 UUID）。
  final String id;

  /// 那個資料夾在這個空間裡的路徑；空字串是空間的最上層（在最上層勾選好幾個下載時）。
  final String root;

  Map<String, String> get headers => {
        'X-Arthur-Batch': id,
        'X-Arthur-Batch-Root': Uri.encodeComponent(rules.normalizePath(root, allowRoot: true)),
      };
}

/// 縮圖：[bytes] 是 WebP；帶的 ETag 跟服務的一樣（304）時 [bytes] 是 null，沿用手上那份。
class Thumbnail {
  const Thumbnail(this.bytes, this.etag);

  final Uint8List? bytes;
  final String? etag;

  bool get notModified => bytes == null;
}

typedef Progress = void Function(int done, int total);

/// 資料夾資訊最多等多久。
const statsTimeout = Duration(minutes: 5);

class UserClient {
  UserClient({required Uri baseUrl, required String userAgent, HttpClient? httpClient})
      : transport = Transport(baseUrl: baseUrl, userAgent: userAgent, client: httpClient);

  final Transport transport;

  String? get token => transport.token;
  set token(String? value) => transport.token = value;

  /// 經由連結時的隨機碼（null＝不是經由連結）。
  String? get link => transport.link;
  set link(String? value) => transport.link = value;

  /// 帶登入憑證的請求被回 401 時呼叫（例如叫出登入畫面）。成功時要已經換好 [token]。
  set reauthenticate(Future<void> Function()? handler) => transport.reauthenticate = handler;

  /// 任何請求被回 426（App 版本太舊）時呼叫。
  set onAppTooOld(void Function(AppTooOld error)? handler) => transport.onAppTooOld = handler;

  // ------------------------------------------------------------ 登入

  Future<ServiceInfo> ping() async =>
      ServiceInfo.fromJson(await transport.json('GET', '/web/v1/ping', retryOn401: false, timeout: const Duration(seconds: 6)) as Map);

  /// 用 Google 的 ID token 換阿舍雲的登入憑證。經由不公開的連結時會帶著連結（[link]）。
  Future<Session> login(String googleIdToken) async {
    final reply = await transport.json(
      'POST',
      '/web/v1/auth/login',
      body: {'credential': googleIdToken, if (link != null) 'link': link},
      auth: false,
      retryOn401: false,
    );
    final session = Session.fromJson(reply as Map);
    token = session.token;
    return session;
  }

  Future<void> logout() async {
    try {
      await transport.json('POST', '/web/v1/auth/logout', retryOn401: false, timeout: const Duration(seconds: 6));
    } on Exception {
      // 登出時連不上沒關係：本機一樣忘掉憑證。
    }
    token = null;
  }

  /// 登出這個帳號在所有裝置上的登入（包括這裡）。失敗就丟出錯誤、這裡的憑證照留著（還是登入的）；
  /// 成功回傳作廢了幾個登入，並忘掉這裡的憑證。
  Future<int> logoutAll() async {
    final reply = await transport.json('POST', '/web/v1/auth/logout-all', retryOn401: false, timeout: const Duration(seconds: 15));
    token = null;
    final revoked = reply is Map ? reply['revoked'] : null;
    return revoked is int ? revoked : 0;
  }

  Future<Me> me() async => Me.fromJson(await transport.json('GET', '/web/v1/me', retryOn401: false) as Map);

  Future<LinkInfo> linkInfo() async => LinkInfo.fromJson(await transport.json('GET', '/web/v1/link', retryOn401: false) as Map);

  /// 打開舊的分享網址（#space=s12）而自己不是那一筆的成員時，問要從哪裡打開：擁有者拿到雲端硬碟裡的位置，
  /// 其他人拿到自己看得到它的那個空間（例如有上層資料夾的人）。找不到或沒權限是 404 item_not_found。
  Future<ShareLocation> shareLocation(int shareId) async =>
      ShareLocation.fromJson(await transport.json('GET', '/web/v1/shares/$shareId/location') as Map);

  /// 網址 #item=<代號> 對目前登入的人要從哪裡打開。不存在、不見了、在垃圾桶、沒有權限，一律是
  /// 404 item_not_found（同一句話，不透露是哪一種）。
  Future<ItemPlace> itemPlace(String code) async {
    // 格式不對的一定找不到，不送出：「.」「..」放進路徑會被化簡成另一個 API 位置（還帶著登入憑證）。
    if (!isItemCode(code)) throw ArthurDriveException(404, 'item_not_found', '找不到這個項目，或你目前登入的帳號沒有權限');
    return ItemPlace.fromJson(await transport.json('GET', '/web/v1/items/${Uri.encodeComponent(code)}') as Map);
  }

  /// 網址代號的格式：服務發的 16 位元組隨機碼（base64url，22 個字）。
  static bool isItemCode(String code) => RegExp(r'^[A-Za-z0-9_-]{22}$').hasMatch(code);

  /// 一個位置的網址代號（給「複製網址」）：網址是網頁網址加上 #item=<代號>。
  Future<String> itemCode(String space, String path) async {
    final reply = await transport.json('POST', spacePath(space, 'item', path)) as Map;
    return _itemOf(reply);
  }

  static String _itemOf(Map reply) {
    final item = reply['item'];
    if (item is String && item.isNotEmpty) return item;
    throw ArthurDriveException(502, 'bad_reply', '阿舍雲的回應格式不對');
  }

  // ------------------------------------------------------------ 瀏覽與整理

  String spacePath(String space, String kind, [String path = '']) {
    final tail = rules.encodePath(path);
    return '/web/v1/spaces/${Uri.encodeComponent(space)}/$kind${tail.isEmpty ? '' : '/$tail'}';
  }

  Future<Listing> list(String space, String path) async {
    final listing = Listing.fromJson(await transport.json('GET', spacePath(space, 'entries', path)) as Map);
    listing.entries.sort(compareEntries);
    return listing;
  }

  Future<bool> mkdir(String space, String path) async {
    final reply = await transport.json('POST', '/web/v1/spaces/${Uri.encodeComponent(space)}/folders',
        body: {'path': rules.normalizePath(path)});
    return (reply as Map)['created'] == true;
  }

  Future<String> rename(String space, String path, String newName) async {
    final name = rules.normalizeName(newName);
    final problem = rules.checkName(name);
    if (problem != null) throw ArgumentError(problem);
    final reply = await transport.json('POST', '/web/v1/spaces/${Uri.encodeComponent(space)}/rename',
        body: {'path': path, 'name': name});
    return (reply as Map)['path'] as String;
  }

  Future<String> move(String space, String path, String toFolder) async {
    final reply = await transport.json('POST', '/web/v1/spaces/${Uri.encodeComponent(space)}/move',
        body: {'path': path, 'to': toFolder});
    return (reply as Map)['path'] as String;
  }

  /// 刪除（進阿舍雲的垃圾桶，擁有者可以救回）。
  Future<void> delete(String space, String path) async {
    await transport.json('DELETE', spacePath(space, 'entries', path));
  }

  /// 資料夾資訊：總大小、所有層的資料夾數與檔案數（空路徑＝那個空間的最上層）。
  ///
  /// 服務沒有時間上限（整個雲端硬碟要走過每一個檔案），所以等得比一般的請求久；
  /// 等不到時丟 OfflineException(timeout)，呼叫的人要當成「花太久了」，不是離線。
  Future<FolderStats> stats(String space, String path, {Duration timeout = statsTimeout}) async =>
      FolderStats.fromJson(await transport.json('GET', spacePath(space, 'stats', path), timeout: timeout) as Map);

  /// 從 path（空＝空間的最上層）往所有子資料夾找名稱含有 query 的項目（不分大小寫）。
  Future<SearchResults> search(String space, String path, String query) async {
    final q = Uri.encodeQueryComponent(rules.normalizeName(query.trim()));
    return SearchResults.fromJson(await transport.json('GET', '${spacePath(space, 'search', path)}?q=$q') as Map);
  }

  // ------------------------------------------------------------ 下載與預覽

  /// 下載到 destination。中途斷線時從斷點接著下載（最多 [rules.downloadResumes] 次），之後丟出最後的錯誤。
  ///
  /// 內容先寫進 `<destination>.part`，下載完才改名；`.part` 已經有內容時從那裡接著下載
  /// （檔案在服務那邊改過了就從頭來）。
  Future<File> download(String space, String path, File destination,
      {Progress? onProgress, CancelToken? cancel, Batch? batch}) async {
    final part = File('${destination.path}.part');
    var resumes = 0;
    String? validator;
    while (true) {
      cancel?.throwIfCancelled();
      final have = await part.exists() ? await part.length() : 0;
      try {
        final ticket = await transport.json('POST', '/web/v1/spaces/${Uri.encodeComponent(space)}/tickets',
            body: {'path': path}, cancel: cancel, headers: batch?.headers ?? const {});
        final ticketUrl = (ticket as Map)['url'] as String;
        final headers = <String, String>{
          if (have > 0) 'Range': 'bytes=$have-',
          if (have > 0 && validator != null) 'If-Range': validator,
        };
        final response = await transport.open('GET', ticketUrl, headers: headers, cancel: cancel, auth: false);
        if (response.statusCode == 416) {
          // 已經收齊了（或檔案變小了）：從頭來。
          await response.drain<void>();
          await part.writeAsBytes(const [], flush: true);
          validator = null;
          continue;
        }
        if (response.statusCode != 200 && response.statusCode != 206) throw await transport.errorOf(response);
        validator = response.headers.value('etag') ?? response.headers.value('last-modified');
        final resumed = response.statusCode == 206;
        final total = resumed ? _totalFromRange(response.headers.value('content-range')) ?? -1 : response.contentLength;
        var done = resumed ? have : 0;
        final sink = part.openWrite(mode: resumed ? FileMode.append : FileMode.write);
        try {
          await transport.readWithStall(response, (chunk) {
            sink.add(chunk);
            done += chunk.length;
            onProgress?.call(done, total);
          }, cancel: cancel);
        } finally {
          await sink.flush();
          await sink.close();
        }
        if (total >= 0 && done != total) throw OfflineException(OfflineReason.network, '下載不完整');
        // 換成正式的名稱之前就標好：看得到檔案時標記一定已經在了。
        await markFromInternet(part);
        if (await destination.exists()) await destination.delete();
        return await part.rename(destination.path);
      } on OfflineException {
        if (++resumes > rules.downloadResumes) rethrow;
        await Future<void>.delayed(Duration(seconds: resumes));
      }
    }
  }

  /// 預覽用：把檔案內容整個讀回來（只給服務說能預覽的種類，服務會擋太大的）。
  Future<List<int>> previewBytes(String space, String path, {Progress? onProgress, CancelToken? cancel}) async {
    final response = await transport.open('GET', spacePath(space, 'content', path), cancel: cancel);
    if (response.statusCode == 401 && token != null && transport.reauthenticate != null) {
      await response.drain<void>();
      await transport.reauthenticateOrThrow();
      return previewBytes(space, path, onProgress: onProgress, cancel: cancel);
    }
    if (response.statusCode != 200) throw await transport.errorOf(response);
    final builder = BytesBuilder(copy: false);
    await transport.readWithStall(response, (chunk) {
      builder.add(chunk);
      onProgress?.call(builder.length, response.contentLength);
    }, cancel: cancel);
    return builder.takeBytes();
  }

  /// 圖片的縮圖（長邊 320 px 的 WebP，由服務產生）。沒有縮圖（不是圖片、太大、做不出來）回 null，
  /// 呼叫的人改顯示一般圖示、不要重試。帶 [etag]（上次拿到的）時，沒變就回 [Thumbnail.notModified]。
  Future<Thumbnail?> thumbnail(String space, String path, {String? etag, CancelToken? cancel}) async {
    final response = await transport.open('GET', spacePath(space, 'thumbnail', path),
        headers: {if (etag != null) 'If-None-Match': etag}, cancel: cancel);
    if (response.statusCode == 401 && token != null && transport.reauthenticate != null) {
      await response.drain<void>();
      await transport.reauthenticateOrThrow();
      return thumbnail(space, path, etag: etag, cancel: cancel);
    }
    if (response.statusCode == 304) {
      await response.drain<void>();
      return Thumbnail(null, response.headers.value('etag') ?? etag);
    }
    if (response.statusCode == 415) {
      await response.drain<void>();
      return null;
    }
    if (response.statusCode != 200) throw await transport.errorOf(response);
    final builder = BytesBuilder(copy: false);
    await transport.readWithStall(response, builder.add, cancel: cancel);
    return Thumbnail(builder.takeBytes(), response.headers.value('etag'));
  }

  // ------------------------------------------------------------ 上傳

  /// 上傳前先問：權限、大小、空間、位置都在送出內容之前回答；同名的檔案回 true（讓畫面先問要不要覆蓋）。
  Future<bool> uploadCheck(String space, String path, int size) async {
    final reply = await transport.json('POST', '/web/v1/spaces/${Uri.encodeComponent(space)}/uploads',
        body: {'path': rules.normalizePath(path), 'size': size});
    return (reply as Map)['exists'] == true;
  }

  /// 開一個可以續傳的上傳。
  /// 上傳一個資料夾時每個檔案帶同一個 [batch]（之後的 PATCH 不用帶，服務記在這個續傳上）。
  Future<RemoteUpload> startUpload(String space, String path, int size, String sha256,
      {bool overwrite = false, Batch? batch}) async {
    final reply = await transport.json('POST', '/web/v1/spaces/${Uri.encodeComponent(space)}/resumable',
        body: {'path': rules.normalizePath(path), 'size': size, 'sha256': sha256, 'overwrite': overwrite},
        headers: batch?.headers ?? const {});
    return RemoteUpload.fromJson(reply as Map);
  }

  /// 服務收到哪裡（找不到這個上傳時丟 not_found）。
  Future<RemoteUpload> uploadStatus(String id) async =>
      RemoteUpload.fromJson(await transport.json('GET', '/web/v1/resumable/$id') as Map);

  /// 請服務丟掉一個續傳（已經不在了也算成功）。服務忙（例如還在收那個上傳）或連不上就丟出錯誤：
  /// 呼叫的人要記下來之後再請（[TransferQueue] 會這樣做），不要當成丟掉了。
  Future<void> cancelUpload(String id) async {
    try {
      await transport.json('DELETE', '/web/v1/resumable/$id');
    } on ArthurDriveException catch (e) {
      if (e.code != 'not_found') rethrow;
    }
  }

  /// 從 offset 接著送檔案，一段一段（[rules.uploadChunk]）。全部送完回傳存好的結果。
  ///
  /// 位置對不上（offset_mismatch）時照服務說的位置重新開始；斷線時丟 [OfflineException]，
  /// 呼叫的人之後用 [uploadStatus] 問位置再呼叫一次。
  Future<UploadResult> sendUpload(RemoteUpload upload, File file, {Progress? onProgress, CancelToken? cancel}) async {
    var offset = upload.offset;
    while (true) {
      cancel?.throwIfCancelled();
      final end = offset + rules.uploadChunk < upload.size ? offset + rules.uploadChunk : upload.size;
      final length = end - offset;
      final response = await transport.open(
        'PATCH',
        '/web/v1/resumable/${upload.id}',
        headers: {'Upload-Offset': '$offset', 'Content-Type': 'application/offset+octet-stream'},
        body: file.openRead(offset, end),
        contentLength: length,
        cancel: cancel,
        onSent: (sent) => onProgress?.call(offset + sent, upload.size),
      );
      final text = await response.transform(utf8.decoder).join().timeout(rules.stallTimeout);
      if (response.statusCode == 401 && token != null && transport.reauthenticate != null) {
        await transport.reauthenticateOrThrow();
        continue;
      }
      if (response.statusCode != 200) {
        final error = transport.errorFrom(response, text);
        if (error is ArthurDriveException && error.code == 'offset_mismatch' && error.extra['offset'] is int) {
          offset = error.extra['offset'] as int;
          continue;
        }
        throw error;
      }
      final reply = jsonDecode(text) as Map;
      offset = (reply['offset'] as num).toInt();
      onProgress?.call(offset, upload.size);
      if (reply['done'] == true) return UploadResult.fromJson(reply['result'] as Map);
    }
  }

  /// 一次做完：算檢查碼、開上傳、送完。傳到一半斷線時丟 [OfflineException]（要續傳請用 [TransferQueue]）。
  Future<UploadResult> uploadFile(String space, String path, File file,
      {bool overwrite = false, Progress? onProgress, CancelToken? cancel, Batch? batch}) async {
    final size = await file.length();
    final digest = await sha256OfFile(file, cancel: cancel);
    final upload = await startUpload(space, path, size, digest, overwrite: overwrite, batch: batch);
    return sendUpload(upload, file, onProgress: onProgress, cancel: cancel);
  }

  void close() => transport.close();
}

/// 檔案的 SHA-256（十六進位）。服務收齊後用它核對，內容一樣的重傳也不重算用量。
Future<String> sha256OfFile(File file, {CancelToken? cancel, Progress? onProgress}) async {
  final total = await file.length();
  var done = 0;
  final output = _DigestSink();
  final input = sha256.startChunkedConversion(output);
  await for (final chunk in file.openRead()) {
    cancel?.throwIfCancelled();
    input.add(chunk);
    done += chunk.length;
    onProgress?.call(done, total);
  }
  input.close();
  return output.value.toString();
}

class _DigestSink implements Sink<Digest> {
  late Digest value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}

int? _totalFromRange(String? header) {
  final match = RegExp(r'/(\d+)$').firstMatch(header ?? '');
  return match == null ? null : int.parse(match.group(1)!);
}
