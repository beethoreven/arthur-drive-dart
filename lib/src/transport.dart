/// 跟阿舍雲公開入口說話的唯一出口：逾時、錯誤分類、登入憑證、連結、取消。
///
/// - 連不到、逾時、回應不是阿舍雲給的 → [OfflineException]（留著之後再試）。
/// - 阿舍雲回的錯誤（JSON 的 {error, message}）→ [ArthurDriveException]。
/// - 帶登入憑證的請求被回 401：呼叫 [Transport.reauthenticate] 換新的憑證，再送一次（只在這裡做）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'errors.dart';
import 'rules.dart' as rules;

/// 取消一個進行中的請求（例如關掉預覽、按了取消上傳）。
class CancelToken {
  bool _cancelled = false;
  final _listeners = <void Function()>[];

  bool get isCancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final listener in List.of(_listeners)) {
      listener();
    }
    _listeners.clear();
  }

  void _listen(void Function() listener) {
    if (_cancelled) {
      listener();
    } else {
      _listeners.add(listener);
    }
  }

  void _unlisten(void Function() listener) => _listeners.remove(listener);

  void throwIfCancelled() {
    if (_cancelled) throw const CancelledException();
  }
}

class Transport {
  Transport({required Uri baseUrl, required this.userAgent, HttpClient? client})
      : baseUrl = Uri.parse(baseUrl.toString().replaceAll(RegExp(r'/+$'), '')),
        _client = client ?? HttpClient() {
    _client
      ..connectionTimeout = rules.connectTimeout
      ..idleTimeout = const Duration(seconds: 15)
      ..userAgent = userAgent
      ..autoUncompress = true;
  }

  final Uri baseUrl;

  /// 例如 `ArthurDriveApp/0.1.0 (Android 15)`：服務照它在活動紀錄標出 App。
  final String userAgent;
  final HttpClient _client;

  /// 阿舍雲發的登入憑證（Authorization: Bearer）。
  String? token;

  /// 經由連結時，連結的隨機碼（X-Arthur-Link）。
  String? link;

  /// 帶憑證的請求被回 401 時呼叫：成功就已經換好 [token]；使用者不登入就丟錯。
  /// 重新登入的是另一個帳號時也一定要丟錯：原本的請求是替原本的帳號送的，不能用新帳號再送一次。
  Future<void> Function()? reauthenticate;

  /// 任何請求被回 426（App 版本低於服務設的最低版本）時呼叫，例如換成「需要更新」的畫面。
  /// 該請求照樣丟出 [AppTooOld]。
  void Function(AppTooOld error)? onAppTooOld;

  /// 重新登入（[reauthenticate]）；回來時沒有換好憑證就當成登入失效，不重送。
  Future<void> reauthenticateOrThrow() async {
    await reauthenticate!();
    if (token == null) throw ArthurDriveException(401, 'unauthorized', '登入已失效');
  }

  Uri url(String path) => Uri.parse('$baseUrl$path');

  Map<String, String> authHeaders({bool auth = true}) => {
        if (auth && link != null) 'X-Arthur-Link': link!,
        if (auth && token != null) 'Authorization': 'Bearer $token',
      };

  /// 送一個 JSON 請求，回傳解析好的 JSON（204 回 null）。
  Future<Object?> json(
    String method,
    String path, {
    Object? body,
    bool auth = true,
    bool retryOn401 = true,
    Duration timeout = rules.responseTimeout,
    CancelToken? cancel,
    Map<String, String> headers = const {},
  }) async {
    final extraHeaders = headers;
    headers = {...authHeaders(auth: auth), ...extraHeaders};
    final sentToken = headers.containsKey('Authorization');
    final bytes = body == null ? null : utf8.encode(jsonEncode(body));
    final response = await open(
      method,
      path,
      headers: {...headers, if (bytes != null) 'Content-Type': 'application/json'},
      body: bytes,
      timeout: timeout,
      cancel: cancel,
      auth: false,
    );
    if (response.statusCode == 401 && sentToken && retryOn401 && reauthenticate != null) {
      await _drain(response);
      await reauthenticateOrThrow();
      return json(method, path,
          body: body, auth: auth, retryOn401: false, timeout: timeout, cancel: cancel, headers: extraHeaders);
    }
    final text = await _readText(response, timeout);
    if (response.statusCode < 200 || response.statusCode >= 300) throw errorFrom(response, text);
    if (response.statusCode == 204 || text.isEmpty) return null;
    try {
      return jsonDecode(text);
    } on FormatException {
      throw OfflineException(OfflineReason.notArthurDrive, '回應不是 JSON');
    }
  }

  /// 開一個請求，回傳還沒讀內容的回應（下載、預覽、上傳用）。
  ///
  /// body 可以是 bytes 或 bytes 的串流（給 contentLength）。timeout 只管「等到回應的開頭」；
  /// 之後讀內容由呼叫的人用 [readWithStall] 看有沒有進度。
  Future<HttpClientResponse> open(
    String method,
    String path, {
    Map<String, String> headers = const {},
    Object? body,
    int? contentLength,
    Duration timeout = rules.responseTimeout,
    CancelToken? cancel,
    bool auth = true,
    void Function(int sent)? onSent,
  }) async {
    cancel?.throwIfCancelled();
    HttpClientRequest? request;
    void abort() => request?.abort(const CancelledException());
    cancel?._listen(abort);
    try {
      request = await _client.openUrl(method, url(path)).timeout(rules.connectTimeout);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      for (final entry in {...authHeaders(auth: auth), ...headers}.entries) {
        request.headers.set(entry.key, entry.value);
      }
      if (body is List<int>) {
        request.contentLength = body.length;
        request.add(body);
        onSent?.call(body.length);
      } else if (body is Stream<List<int>>) {
        request.contentLength = contentLength ?? -1;
        var sent = 0;
        await request
            .addStream(body.map((chunk) {
              sent += chunk.length;
              onSent?.call(sent);
              return chunk;
            }).timeout(rules.stallTimeout))
            .timeout(const Duration(days: 1));
      } else {
        request.contentLength = 0;
      }
      return await request.close().timeout(timeout);
    } on CancelledException {
      rethrow;
    } on TimeoutException {
      request?.abort();
      if (cancel?.isCancelled ?? false) throw const CancelledException();
      throw OfflineException(OfflineReason.timeout);
    } on SocketException catch (e) {
      if (cancel?.isCancelled ?? false) throw const CancelledException();
      throw OfflineException(OfflineReason.network, e.message);
    } on HandshakeException catch (e) {
      throw OfflineException(OfflineReason.network, e.message);
    } on HttpException catch (e) {
      if (cancel?.isCancelled ?? false) throw const CancelledException();
      throw OfflineException(OfflineReason.network, e.message);
    } on StateError {
      // request.abort 之後 addStream 會丟 StateError
      if (cancel?.isCancelled ?? false) throw const CancelledException();
      rethrow;
    } finally {
      cancel?._unlisten(abort);
    }
  }

  /// 讀回應的內容，每一塊交給 onChunk。超過 [rules.stallTimeout] 沒有收到資料就當成連不上。
  Future<void> readWithStall(
    HttpClientResponse response,
    FutureOr<void> Function(List<int> chunk) onChunk, {
    CancelToken? cancel,
  }) async {
    final completer = Completer<void>();
    late StreamSubscription<List<int>> subscription;
    void abort() {
      subscription.cancel();
      if (!completer.isCompleted) completer.completeError(const CancelledException());
    }

    subscription = response.timeout(rules.stallTimeout).listen(
      (chunk) async {
        subscription.pause();
        try {
          await onChunk(chunk);
          subscription.resume();
        } catch (e, s) {
          await subscription.cancel();
          if (!completer.isCompleted) completer.completeError(e, s);
        }
      },
      onError: (Object error) {
        subscription.cancel();
        if (completer.isCompleted) return;
        if (error is TimeoutException) {
          completer.completeError(OfflineException(OfflineReason.timeout, '下載時太久沒有收到資料'));
        } else if (error is SocketException || error is HttpException) {
          completer.completeError(OfflineException(OfflineReason.network, error.toString()));
        } else {
          completer.completeError(error);
        }
      },
      onDone: () {
        if (!completer.isCompleted) completer.complete();
      },
      cancelOnError: true,
    );
    cancel?._listen(abort);
    try {
      await completer.future;
    } finally {
      cancel?._unlisten(abort);
    }
  }

  /// 不是 2xx 的回應 → 例外（讀過的內容用 text 帶進來）。
  Exception errorFrom(HttpClientResponse response, String text) {
    final retryAfter = int.tryParse(response.headers.value('retry-after') ?? '');
    Object? data;
    try {
      data = text.isEmpty ? null : jsonDecode(text);
    } on FormatException {
      data = null;
    }
    if (data is! Map || data['error'] is! String) {
      return OfflineException(OfflineReason.notArthurDrive, 'HTTP ${response.statusCode}');
    }
    final code = data['error'] as String;
    if (code == 'public_disabled') return OfflineException(OfflineReason.publicDisabled);
    final extra = <String, Object?>{
      for (final entry in data.entries)
        if (entry.key != 'error' && entry.key != 'message') entry.key.toString(): entry.value,
    };
    if (response.statusCode == 426) {
      final error = AppTooOld(response.statusCode, code,
          data['message'] is String ? data['message'] as String : '這個版本太舊了，要先更新才能用',
          retryAfter: retryAfter, extra: extra);
      onAppTooOld?.call(error);
      return error;
    }
    return ArthurDriveException(
      response.statusCode,
      code,
      data['message'] is String ? data['message'] as String : '阿舍雲回應了錯誤（${response.statusCode}）',
      retryAfter: retryAfter,
      extra: extra,
    );
  }

  /// 讀完一個錯誤回應並轉成例外。
  Future<Exception> errorOf(HttpClientResponse response) async =>
      errorFrom(response, await _readText(response, rules.responseTimeout));

  Future<String> _readText(HttpClientResponse response, Duration timeout) async {
    try {
      return await response.transform(utf8.decoder).join().timeout(rules.stallTimeout);
    } on TimeoutException {
      throw OfflineException(OfflineReason.timeout, '讀回應時太久沒有收到資料');
    } on SocketException catch (e) {
      throw OfflineException(OfflineReason.network, e.message);
    } on HttpException catch (e) {
      throw OfflineException(OfflineReason.network, e.message);
    } on FormatException {
      return '';
    }
  }

  Future<void> _drain(HttpClientResponse response) async {
    try {
      await response.drain<void>().timeout(rules.stallTimeout);
    } catch (_) {
      // 只是丟掉內容
    }
  }

  void close() => _client.close(force: true);
}
