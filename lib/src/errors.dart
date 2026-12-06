/// 錯誤：阿舍雲回的（[ArthurDriveException]）與連不上（[OfflineException]）。
library;

/// 阿舍雲服務回了錯誤。[message] 是服務寫好的中文，可以直接給人看。
class ArthurDriveException implements Exception {
  ArthurDriveException(
    this.status,
    this.code,
    this.message, {
    this.retryAfter,
    Map<String, Object?>? extra,
  }) : extra = extra ?? const {};

  /// HTTP 狀態碼。
  final int status;

  /// 服務的錯誤代碼，例如 `not_found`、`exists`、`login_required`。
  final String code;
  final String message;

  /// 服務建議幾秒後再試（`Retry-After`）。
  final int? retryAfter;

  /// 回應裡其他的欄位（例如 `offset`、`suggested_name`）。
  final Map<String, Object?> extra;

  /// 登入憑證無效或過期（要重新登入）。
  bool get isUnauthorized => status == 401 && code != 'login_required';

  /// 連得到，但阿舍雲說「現在很忙」：等一下再試就好，不是離線。
  bool get isBusy => status == 429 || code == 'busy';

  @override
  String toString() => 'ArthurDriveException($status $code: $message)';
}

/// 這個 App 的版本低於服務設的最低版本（426 `app_too_old`）：要先更新才能用。
class AppTooOld extends ArthurDriveException {
  AppTooOld(super.status, super.code, super.message, {super.retryAfter, super.extra});

  /// 服務要求的最低版本（例如 `1.1.0`）。
  String? get min => extra['min'] as String?;
}

/// 為什麼連不上阿舍雲。
enum OfflineReason {
  /// 連線（或等回應）超過時間。
  timeout,

  /// 連線失敗（沒有網路、DNS 查不到、被拒絕）。
  network,

  /// 回應不是阿舍雲服務給的（例如 Tailscale 有回應，但電腦上的服務沒開）。
  notArthurDrive,

  /// 阿舍雲的公開入口暫時關閉。
  publicDisabled,
}

/// 連不上阿舍雲（電腦可能睡著或不在線上）。這種錯誤留著之後再試，不是這次請求本身的問題。
class OfflineException implements Exception {
  OfflineException(this.reason, [this.detail]);

  final OfflineReason reason;
  final String? detail;

  String get message => switch (reason) {
        OfflineReason.timeout => '阿舍雲沒有回應',
        OfflineReason.network => '連不到阿舍雲',
        OfflineReason.notArthurDrive => '阿舍雲的服務現在沒有在執行',
        OfflineReason.publicDisabled => '阿舍雲暫時不對外開放',
      };

  @override
  String toString() => 'OfflineException(${reason.name}${detail == null ? '' : ': $detail'})';
}

/// 呼叫的人自己取消了（例如關掉預覽、按了取消上傳）。
class CancelledException implements Exception {
  const CancelledException();

  @override
  String toString() => 'CancelledException';
}

/// 給人看的一句話。
String describeError(Object error) {
  if (error is OfflineException) return '阿舍雲現在不在線上（${error.message}）';
  if (error is ArthurDriveException) {
    if (error.status == 429 && error.retryAfter != null) {
      return '${error.message}（約 ${error.retryAfter} 秒後）';
    }
    return error.message;
  }
  if (error is CancelledException) return '已取消';
  return error.toString();
}
