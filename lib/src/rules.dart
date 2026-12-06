/// 用戶端的規則：逾時、什麼時候再試、重試的間隔、回應怎麼分類、路徑怎麼檢查。
///
/// 純計算，不碰網路與磁碟；數字跟 Python 版的 arthur_drive 用戶端相同。
///
/// 參考：
/// - 重試拉長間隔並加抖動：AWS Architecture Blog「Exponential Backoff And Jitter」。
/// - 對方不通時先停止嘗試、隔一段時間再探：Martin Fowler「CircuitBreaker」。
library;

import 'dart:math';

import 'package:unorm_dart/unorm_dart.dart' as unorm;

// ---------------------------------------------------------------- 逾時

/// 連線（含 TLS 握手）多久沒成功就放棄。電腦睡著時就是在這裡等到逾時。
const connectTimeout = Duration(seconds: 5);

/// 等回應的開頭最多多久（一般的請求）。
const responseTimeout = Duration(seconds: 20);

/// 連上之後，多久沒有任何進度（送出或收到資料）就放棄。
const stallTimeout = Duration(seconds: 30);

// ---------------------------------------------------------------- 什麼時候再試

/// 時段開始後等多久再試（給電腦被叫醒、網路連上的時間）。
const probeAfterWindowStart = Duration(seconds: 45);
const probeInWindow = Duration(seconds: 120);
const probeOutsideWindow = Duration(seconds: 600);
const probeUnknownSchedule = Duration(seconds: 300);

/// 每次間隔隨機 ±20%，免得好幾台裝置同時湧進來。
const jitter = 0.2;

/// 服務有回應但暫時做不到（空間已滿、內部錯誤）時的重試間隔：30 秒起，每次加倍，最多 1 小時。
const backoffBase = Duration(seconds: 30);
const backoffMax = Duration(hours: 1);

/// 續傳的上傳每一段送多少。斷線時最多重送這麼多。
const uploadChunk = 8 * 1024 * 1024;

/// 下載中斷時，同一次下載最多從斷點接續幾次（之後交給佇列照離線處理）。
const downloadResumes = 3;

final _random = Random();

Duration jittered(Duration delay, [double Function()? rng]) {
  final r = (rng ?? _random.nextDouble)();
  return delay * (1 + jitter * (2 * r - 1));
}

/// 服務的清醒時段（UTC）。
class Span {
  const Span(this.start, this.end);
  final DateTime start;
  final DateTime end;

  bool contains(DateTime t) => !t.isBefore(start) && t.isBefore(end);
}

/// 手上的時段資料還涵蓋現在嗎（服務只給接下來 14 天）。
bool scheduleKnown(DateTime now, List<Span>? windows) =>
    windows != null && windows.isNotEmpty && now.isBefore(windows.last.end);

Span? currentWindow(DateTime now, List<Span>? windows) {
  for (final w in windows ?? const <Span>[]) {
    if (w.contains(now)) return w;
  }
  return null;
}

/// 現在所在的時段，或下一個時段。
Span? nextWindow(DateTime now, List<Span>? windows) {
  for (final w in windows ?? const <Span>[]) {
    if (w.end.isAfter(now)) return w;
  }
  return null;
}

/// 連不上之後，下一次什麼時候再試。now 與 windows 都是 UTC。
DateTime nextProbe(DateTime now, List<Span>? windows, [double Function()? rng]) {
  if (!scheduleKnown(now, windows)) return now.add(jittered(probeUnknownSchedule, rng));
  if (currentWindow(now, windows) != null) return now.add(jittered(probeInWindow, rng));
  var candidate = now.add(jittered(probeOutsideWindow, rng));
  for (final w in windows!) {
    if (w.start.isAfter(now)) {
      final atStart = w.start.add(jittered(probeAfterWindowStart, rng));
      if (atStart.isBefore(candidate)) candidate = atStart;
      break;
    }
  }
  return candidate;
}

/// 同一件事第 attempts 次失敗後要等多久。retryAfter 是服務建議的秒數。
Duration backoff(int attempts, {int? retryAfter, double Function()? rng}) {
  final factor = pow(2, max(0, attempts - 1)).toInt();
  var base = backoffBase * factor;
  if (base > backoffMax) base = backoffMax;
  var delay = jittered(base, rng);
  if (retryAfter != null && Duration(seconds: retryAfter) > delay) {
    delay = Duration(seconds: retryAfter);
  }
  return delay > backoffMax ? backoffMax : delay;
}

// ---------------------------------------------------------------- 回應分類

enum Outcome { ok, auth, offline, retry, reject }

/// HTTP 回應 → 怎麼處理。code 是阿舍雲的錯誤代碼；null 代表這個回應不是阿舍雲服務給的（當成連不上）。
Outcome classify(int status, String? code, {required String method}) {
  if (status >= 200 && status < 300) return Outcome.ok;
  if (status == 404 && method == 'DELETE' && code == 'not_found') return Outcome.ok;
  if (code == null || code == 'no_route' || code == 'public_disabled') return Outcome.offline;
  if (status == 401) return Outcome.auth;
  if (status == 408 || status == 429 || status >= 500) return Outcome.retry;
  return Outcome.reject;
}

// ---------------------------------------------------------------- 路徑

const _invalidChars = '<>:"/\\|?*';
final _deviceNames = <String>{
  'CON', 'PRN', 'AUX', 'NUL', 'CONIN\$', 'CONOUT\$', 'CLOCK\$',
  for (final s in '0123456789¹²³'.split('')) 'COM$s',
  for (final s in '0123456789¹²³'.split('')) 'LPT$s',
};

/// 檢查一個檔名或資料夾名稱（阿舍雲在 Windows 上，照 Windows 的規則）。不合規則回原因，合規則回 null。
String? checkName(String name) {
  if (name.isEmpty) return '名稱不能是空的';
  if (name == '.' || name == '..') return '名稱不能是 . 或 ..';
  if (name.length > 255) return '名稱太長（最多 255 個字）';
  for (final ch in name.runes) {
    if (ch < 32) return '名稱裡不能有控制字元';
    if (_invalidChars.contains(String.fromCharCode(ch))) return '名稱裡不能有 < > : " / \\ | ? *';
  }
  if (name.endsWith('.') || name.endsWith(' ')) return '名稱的結尾不能是句點或空白';
  final stem = name.split('.').first.trimRight().toUpperCase();
  if (_deviceNames.contains(stem)) return '「$name」是 Windows 保留的名稱';
  return null;
}

/// 把名稱轉成 Unicode NFC（macOS 給的檔名常是 NFD，不轉會變成看起來一樣、其實不同的兩個檔案）。
String normalizeName(String name) => unorm.nfc(name.trim());

/// 整理遠端路徑：用 / 分隔、轉 NFC、每一段都檢查。不合規則丟 [ArgumentError]。
String normalizePath(String raw, {bool allowRoot = false}) {
  if (raw.contains('\\')) throw ArgumentError('遠端路徑請用 / 分隔，不能有反斜線：$raw');
  final text = unorm.nfc(raw).replaceAll(RegExp(r'^/+|/+$'), '');
  if (text.isEmpty) {
    if (allowRoot) return '';
    throw ArgumentError('要指定遠端的位置');
  }
  final segments = text.split('/');
  for (final s in segments) {
    final problem = checkName(s);
    if (problem != null) throw ArgumentError('$problem：$raw');
  }
  return segments.join('/');
}

String joinPath(String folder, String name) => folder.isEmpty ? name : '$folder/$name';

String parentPath(String path) {
  final i = path.lastIndexOf('/');
  return i < 0 ? '' : path.substring(0, i);
}

String baseName(String path) {
  final i = path.lastIndexOf('/');
  return i < 0 ? path : path.substring(i + 1);
}

/// URL 裡的路徑：每一段各自編碼，保留 /。
String encodePath(String path) =>
    path.isEmpty ? '' : path.split('/').map(Uri.encodeComponent).join('/');

String formatBytes(int value) {
  const units = [('GB', 1024 * 1024 * 1024), ('MB', 1024 * 1024), ('KB', 1024)];
  for (final (unit, size) in units) {
    if (value >= size) return '${(value / size).toStringAsFixed(1)} $unit';
  }
  return '$value bytes';
}
