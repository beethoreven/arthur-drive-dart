/// 傳輸佇列：上傳與下載排隊一件一件做，連不上就等到下一次再試，App 關掉再打開也接得回來。
///
/// 設計跟 Python 版 arthur_drive 用戶端的離線佇列相同：
/// - 連不上（電腦睡著、不在線上）不是這一件的問題：整個佇列等到下一次再試的時間（照服務的清醒時段，
///   [rules.nextProbe]），「現在重試」可以提早。
/// - 服務有回應但暫時做不到（忙、空間滿、內部錯誤）：這一件照 [rules.backoff] 拉長間隔再試。
/// - 服務拒絕（沒有權限、名稱不對、已有同名的檔案）：這一件標成失敗，寫上服務給的原因，不再試。
/// - 登入失效：整個佇列停下來，等重新登入（[resumeAfterLogin]）。
/// - 上傳一律走續傳：服務記得收到哪裡，斷線、App 被關掉之後從那裡接著送。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'errors.dart';
import 'models.dart';
import 'rules.dart' as rules;
import 'transport.dart';
import 'user_client.dart';

enum JobKind { upload, download }

enum JobState {
  /// 排隊中（或等下一次再試）。
  queued,

  /// 正在傳。
  running,

  /// 連不上阿舍雲，等下一次再試。
  offline,

  /// 登入失效，等重新登入。
  needsLogin,

  /// 服務拒絕了，不會再試（[TransferJob.message] 寫原因）。
  failed,
  done,
  cancelled;

  bool get finished => this == done || this == failed || this == cancelled;
}

class TransferJob {
  TransferJob({
    required this.id,
    required this.kind,
    required this.space,
    required this.spaceName,
    required this.remotePath,
    required this.localPath,
    this.link,
    this.localAccess,
    this.overwrite = false,
    this.state = JobState.queued,
    this.uploadId,
    this.sha256,
    this.total = -1,
    this.done = 0,
    this.message,
    this.attempts = 0,
    this.nextTry,
    DateTime? createdAt,
    this.result,
  }) : createdAt = createdAt ?? DateTime.now().toUtc();

  factory TransferJob.fromJson(Map json) => TransferJob(
        id: json['id'] as String,
        kind: JobKind.values.byName(json['kind'] as String),
        space: json['space'] as String,
        spaceName: (json['space_name'] as String?) ?? '',
        remotePath: json['remote_path'] as String,
        localPath: json['local_path'] as String,
        link: json['link'] as String?,
        localAccess: json['local_access'] as String?,
        overwrite: json['overwrite'] == true,
        state: JobState.values.byName(json['state'] as String),
        uploadId: json['upload_id'] as String?,
        sha256: json['sha256'] as String?,
        total: (json['total'] as num?)?.toInt() ?? -1,
        done: (json['done'] as num?)?.toInt() ?? 0,
        message: json['message'] as String?,
        attempts: (json['attempts'] as num?)?.toInt() ?? 0,
        nextTry: json['next_try'] == null ? null : DateTime.parse(json['next_try'] as String),
        createdAt: DateTime.parse(json['created_at'] as String),
        result: json['result'] as String?,
      );

  final String id;
  final JobKind kind;
  final String space;

  /// 給人看的空間名稱（例如「我的雲端硬碟」、分享的名稱）。
  final String spaceName;
  final String remotePath;

  /// 上傳：要送的檔案；下載：要存到哪裡。
  final String localPath;

  /// 經由連結時的隨機碼。
  final String? link;

  /// 重開 App 後要重新取得本機檔案存取權時用的資料（由 App 決定內容，例如 Mac 沙盒的 security-scoped bookmark）；
  /// 佇列只負責存著，重開時交給 [TransferQueue.regainAccess]。
  final String? localAccess;
  final bool overwrite;
  JobState state;
  String? uploadId;
  String? sha256;
  int total;
  int done;
  String? message;
  int attempts;
  DateTime? nextTry;
  final DateTime createdAt;

  /// 完成時的結果（例如 created、replaced、unchanged）。
  String? result;

  String get name => rules.baseName(remotePath);

  double? get fraction => total > 0 ? min(1.0, done / total) : null;

  Map<String, Object?> toJson() => {
        'id': id,
        'kind': kind.name,
        'space': space,
        'space_name': spaceName,
        'remote_path': remotePath,
        'local_path': localPath,
        'link': link,
        'local_access': localAccess,
        'overwrite': overwrite,
        'state': state.name,
        'upload_id': uploadId,
        'sha256': sha256,
        'total': total,
        'done': done,
        'message': message,
        'attempts': attempts,
        'next_try': nextTry?.toIso8601String(),
        'created_at': createdAt.toIso8601String(),
        'result': result,
      };
}

/// 給佇列一個用戶端：帶好登入憑證與（經由連結時的）連結。
typedef ClientFor = UserClient Function(String? link);

class TransferQueue {
  TransferQueue({required this.store, required this.clientFor, this.schedule, this.regainAccess, DateTime Function()? clock})
      : _clock = clock ?? (() => DateTime.now().toUtc());

  /// 重開時，還沒傳完、帶 [TransferJob.localAccess] 的上傳先交給它重新取得檔案的存取權；
  /// 回 false（或丟錯）的那件標成失敗並說明，不會默默卡住。
  final Future<bool> Function(TransferJob job)? regainAccess;

  /// 重新取得存取權失敗時，那一件寫的原因。
  static const lostAccessMessage = '重開 App 後讀不到這個檔案（沒有存取權）：請重新拖進來上傳';

  /// 佇列存在這個 JSON 檔（App 關掉再打開時讀回來）。
  final File store;
  final ClientFor clientFor;

  /// 服務最近一次告訴我們的清醒時段（決定連不上時多久再試）。
  Schedule? Function()? schedule;
  final DateTime Function() _clock;

  final _jobs = <TransferJob>[];
  final _changes = StreamController<List<TransferJob>>.broadcast();
  final _random = Random();
  Completer<void>? _wake;
  CancelToken? _running;
  String? _runningId;
  bool _started = false;
  bool _stopped = false;
  bool _needsLogin = false;
  Timer? _saveTimer;

  /// 每次有變化（含進度）都送出目前的全部工作。
  Stream<List<TransferJob>> get changes => _changes.stream;

  List<TransferJob> get jobs => List.unmodifiable(_jobs);

  bool get waitingForLogin => _needsLogin;

  /// 讀回上次的佇列並開始處理。
  Future<void> start() async {
    if (_started) return;
    _started = true;
    if (await store.exists()) {
      try {
        final data = jsonDecode(await store.readAsString()) as List;
        for (final item in data) {
          final job = TransferJob.fromJson(item as Map);
          if (job.state == JobState.running || job.state == JobState.offline) job.state = JobState.queued;
          if (job.state == JobState.needsLogin) job.state = JobState.queued;
          _jobs.add(job);
        }
      } on Object {
        // 壞掉的佇列檔：從空的開始（不讓 App 打不開）。
      }
    }
    final regain = regainAccess;
    if (regain != null) {
      for (final job in _jobs) {
        if (job.kind != JobKind.upload || job.state.finished || job.localAccess == null) continue;
        bool ok;
        try {
          ok = await regain(job);
        } on Object {
          ok = false;
        }
        if (!ok) {
          job
            ..state = JobState.failed
            ..message = lostAccessMessage;
          _changed();
        }
      }
    }
    _emit();
    unawaited(_loop());
  }

  Future<void> stop() async {
    _stopped = true;
    _running?.cancel();
    _wakeUp();
    await _save();
  }

  TransferJob addUpload({
    required String space,
    required String spaceName,
    required String remotePath,
    required String localPath,
    String? link,
    bool overwrite = false,
    String? skipped,
    String? localAccess,
  }) =>
      _add(TransferJob(
        id: _newId(),
        kind: JobKind.upload,
        space: space,
        spaceName: spaceName,
        remotePath: rules.normalizePath(remotePath),
        localPath: localPath,
        link: link,
        localAccess: localAccess,
        overwrite: overwrite,
        // 使用者決定不傳的（例如同名的檔案選了略過）：直接記成取消並寫原因，傳輸頁照樣列出來。
        state: skipped == null ? JobState.queued : JobState.cancelled,
        message: skipped,
      ));

  TransferJob addDownload({
    required String space,
    required String spaceName,
    required String remotePath,
    required String localPath,
    String? link,
  }) =>
      _add(TransferJob(
        id: _newId(),
        kind: JobKind.download,
        space: space,
        spaceName: spaceName,
        remotePath: remotePath,
        localPath: localPath,
        link: link,
      ));

  /// 取消一件（正在傳的會中斷；上傳會請服務丟掉收到一半的內容）。
  Future<void> cancel(String id) async {
    final job = _find(id);
    if (job == null || job.state.finished) return;
    final wasRunning = _runningId == id;
    if (wasRunning) _running?.cancel();
    job.state = JobState.cancelled;
    job.message = '已取消';
    _changed();
    if (job.kind == JobKind.upload && job.uploadId != null) {
      final client = clientFor(job.link);
      try {
        await client.cancelUpload(job.uploadId!);
      } on Object {
        // 連不上就算了：服務 7 天後自己清掉。
      }
    }
    // 正在下載的那一件，`.part` 還開著（Windows 上刪不掉）：等它真的停下來，由 _run 刪。
    if (job.kind == JobKind.download && !wasRunning) await _deletePart(job);
  }

  Future<void> _deletePart(TransferJob job) async {
    try {
      final part = File('${job.localPath}.part');
      if (await part.exists()) await part.delete();
    } on FileSystemException {
      // 刪不掉就留著：下次下載到同一個位置會接著用或蓋掉。
    }
  }

  /// 失敗的那件重新排隊。
  void retry(String id) {
    final job = _find(id);
    if (job == null || job.state == JobState.running || job.state == JobState.done) return;
    job
      ..state = JobState.queued
      ..message = null
      ..attempts = 0
      ..nextTry = null;
    _changed();
    _wakeUp();
  }

  /// 不等下一次再試的時間，現在就試（例如使用者按了「現在重試」、或 App 回到前景）。
  void retryNow() {
    var changed = false;
    for (final job in _jobs) {
      if ((job.state == JobState.queued && job.nextTry != null) || job.state == JobState.offline) {
        job
          ..nextTry = null
          ..state = JobState.queued;
        changed = true;
      }
    }
    // 沒有在等的就什麼都不做：桌面版每次視窗拿到焦點都會呼叫，不要每次都寫一次佇列檔。
    if (!changed) return;
    _changed();
    _wakeUp();
  }

  /// 重新登入之後呼叫：等登入的工作繼續。
  void resumeAfterLogin() {
    _needsLogin = false;
    for (final job in _jobs) {
      if (job.state == JobState.needsLogin) job.state = JobState.queued;
    }
    _changed();
    _wakeUp();
  }

  /// 清掉已經結束的（完成、失敗、取消）。
  void clearFinished() {
    _jobs.removeWhere((job) => job.state.finished);
    _changed();
  }

  // ------------------------------------------------------------ 內部

  TransferJob _add(TransferJob job) {
    _jobs.add(job);
    _changed();
    _wakeUp();
    return job;
  }

  TransferJob? _find(String id) {
    for (final job in _jobs) {
      if (job.id == id) return job;
    }
    return null;
  }

  String _newId() =>
      '${_clock().microsecondsSinceEpoch.toRadixString(36)}${_random.nextInt(1 << 32).toRadixString(36)}';

  Future<void> _loop() async {
    while (!_stopped) {
      final job = _next();
      if (job == null) {
        await _sleepUntilNeeded();
        continue;
      }
      await _run(job);
    }
  }

  TransferJob? _next() {
    if (_needsLogin) return null;
    final now = _clock();
    for (final job in _jobs) {
      if (job.state == JobState.queued && (job.nextTry == null || !job.nextTry!.isAfter(now))) return job;
    }
    return null;
  }

  Future<void> _sleepUntilNeeded() async {
    DateTime? earliest;
    for (final job in _jobs) {
      if ((job.state == JobState.queued || job.state == JobState.offline) && job.nextTry != null) {
        if (earliest == null || job.nextTry!.isBefore(earliest)) earliest = job.nextTry;
      }
    }
    _wake = Completer<void>();
    final futures = <Future<void>>[_wake!.future];
    if (earliest != null) {
      var wait = earliest.difference(_clock());
      if (wait < Duration.zero) wait = Duration.zero;
      // 最多睡 10 分鐘：電腦睡眠、時鐘調整之後不會睡過頭太久。
      if (wait > const Duration(minutes: 10)) wait = const Duration(minutes: 10);
      futures.add(Future<void>.delayed(wait));
    }
    await Future.any(futures);
    _wake = null;
    for (final job in _jobs) {
      if (job.state == JobState.offline && (job.nextTry == null || !job.nextTry!.isAfter(_clock()))) {
        job.state = JobState.queued;
      }
    }
  }

  void _wakeUp() {
    final wake = _wake;
    if (wake != null && !wake.isCompleted) wake.complete();
  }

  Future<void> _run(TransferJob job) async {
    final cancel = CancelToken();
    _running = cancel;
    _runningId = job.id;
    job
      ..state = JobState.running
      ..message = null;
    _changed();
    final client = clientFor(job.link);
    try {
      if (job.kind == JobKind.upload) {
        await _upload(client, job, cancel);
      } else {
        await _download(client, job, cancel);
      }
      job
        ..state = JobState.done
        ..attempts = 0
        ..nextTry = null;
    } on CancelledException {
      if (job.state != JobState.cancelled && !_stopped) job.state = JobState.cancelled;
      if (_stopped && job.state == JobState.running) job.state = JobState.queued;
      if (job.state == JobState.cancelled && job.kind == JobKind.download) await _deletePart(job);
    } on OfflineException catch (e) {
      // 連不上：這一件與其他排隊的都等到下一次再試。
      final next = rules.nextProbe(_clock(), schedule?.call()?.windows);
      for (final other in _jobs) {
        if (other.state == JobState.queued || identical(other, job)) {
          other
            ..state = JobState.offline
            ..nextTry = next;
        }
      }
      job.message = e.message;
    } on ArthurDriveException catch (e) {
      _onServiceError(job, e);
    } on FileSystemException catch (e) {
      job
        ..state = JobState.failed
        ..message = '讀寫本機檔案失敗：${e.message}${e.path == null ? '' : '（${e.path}）'}';
    } on ArgumentError catch (e) {
      job
        ..state = JobState.failed
        ..message = '${e.message}';
    } finally {
      _running = null;
      _runningId = null;
      _changed();
    }
  }

  void _onServiceError(TransferJob job, ArthurDriveException e) {
    if (e.code == 'incomplete') {
      // 送到一半連線斷了，服務已經記下收到哪裡：馬上接著送。
      job
        ..state = JobState.queued
        ..nextTry = null;
      return;
    }
    if (job.kind == JobKind.upload && e.code == 'not_found' && job.uploadId != null) {
      // 服務那邊的續傳不見了（傳完前超過 7 天、或被取消）：從頭開一個新的。
      job
        ..uploadId = null
        ..done = 0
        ..state = JobState.queued;
      return;
    }
    switch (rules.classify(e.status, e.code, method: 'POST')) {
      case rules.Outcome.auth:
        _needsLogin = true;
        job
          ..state = JobState.needsLogin
          ..message = e.message;
      case rules.Outcome.retry:
        job.attempts += 1;
        job
          ..state = JobState.queued
          ..nextTry = _clock().add(rules.backoff(job.attempts, retryAfter: e.retryAfter))
          ..message = e.message;
      default:
        job
          ..state = JobState.failed
          ..message = e.message;
    }
  }

  Future<void> _upload(UserClient client, TransferJob job, CancelToken cancel) async {
    final file = File(job.localPath);
    if (!await file.exists()) throw FileSystemException('找不到要上傳的檔案', job.localPath);
    final size = await file.length();
    job.total = size;
    RemoteUpload? upload;
    if (job.uploadId != null) {
      upload = await client.uploadStatus(job.uploadId!);
      if (upload.size != size) {
        // 本機的檔案在上傳期間被改了：丟掉舊的，從頭來。
        await client.cancelUpload(job.uploadId!);
        job
          ..uploadId = null
          ..sha256 = null;
        upload = null;
      }
    }
    if (upload == null) {
      job.message = '正在計算檢查碼…';
      _changed();
      job.sha256 = await sha256OfFile(file, cancel: cancel);
      job.message = null;
      upload = await client.startUpload(job.space, job.remotePath, size, job.sha256!, overwrite: job.overwrite);
      job.uploadId = upload.id;
      await _save();
    }
    job.done = upload.offset;
    _changed();
    final result = await client.sendUpload(upload, file, cancel: cancel, onProgress: (done, total) {
      job.done = done;
      _progress();
    });
    job
      ..done = size
      ..uploadId = null
      ..result = result.state;
  }

  Future<void> _download(UserClient client, TransferJob job, CancelToken cancel) async {
    final destination = File(job.localPath);
    await destination.parent.create(recursive: true);
    await client.download(job.space, job.remotePath, destination, cancel: cancel, onProgress: (done, total) {
      job
        ..done = done
        ..total = total;
      _progress();
    });
  }

  DateTime _lastProgress = DateTime.fromMillisecondsSinceEpoch(0);

  /// 進度最多每 200 毫秒送一次（不要讓畫面一直重畫）。
  void _progress() {
    final now = DateTime.now();
    if (now.difference(_lastProgress) < const Duration(milliseconds: 200)) return;
    _lastProgress = now;
    _emit();
  }

  void _changed() {
    _emit();
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 300), () => unawaited(_save()));
  }

  void _emit() {
    if (!_changes.isClosed) _changes.add(List.unmodifiable(_jobs));
  }

  Future<void> _save() async {
    _saveTimer?.cancel();
    try {
      await store.parent.create(recursive: true);
      final tmp = File('${store.path}.tmp');
      await tmp.writeAsString(jsonEncode([for (final job in _jobs) job.toJson()]), flush: true);
      await tmp.rename(store.path);
    } on FileSystemException {
      // 存不了下次再存；佇列在記憶體裡照常運作。
    }
  }
}
