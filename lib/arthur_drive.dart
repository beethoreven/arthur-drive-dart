/// 阿舍雲（Arthur Drive）的 Dart 用戶端。
///
/// - [UserClient]：登入的人與經由連結的人，走公開入口的 /web/v1（阿舍雲端硬碟 App 用）。
/// - [TransferQueue]：上傳與下載的佇列，連不上時照服務的清醒時段再試，上傳一律續傳。
library;

export 'src/errors.dart';
export 'src/links.dart';
export 'src/models.dart';
export 'src/queue.dart';
export 'src/rules.dart'
    show
        Span,
        Outcome,
        classify,
        backoff,
        nextProbe,
        nextWindow,
        checkName,
        normalizeName,
        normalizePath,
        joinPath,
        parentPath,
        baseName,
        formatBytes;
export 'src/transport.dart' show CancelToken, Transport;
export 'src/user_client.dart';
