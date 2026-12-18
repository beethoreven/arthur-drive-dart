/// 傳輸佇列：上傳與下載排隊一件一件做，連不上就等到下一次再試，App 關掉再打開也接得回來。
///
/// 設計跟 Python 版 arthur_drive 用戶端的離線佇列相同：
/// - 連不上（電腦睡著、不在線上）不是這一件的問題：整個佇列等到下一次再試的時間（照服務的清醒時段，
///   [rules.nextProbe]），「現在重試」可以提早。
/// - 服務有回應但暫時做不到（忙、空間滿、內部錯誤）：這一件照 [rules.backoff] 拉長間隔再試。
/// - 服務拒絕（沒有權限、名稱不對、已有同名的檔案）：這一件標成失敗，寫上服務給的原因，不再試。
/// - 登入失效：只停同一個身分（同一條連結＋同一個帳號，[identityOf]）的工作，等重新登入（[resumeAfterLogin]）；
///   別的帳號、別的連結（例如公開連結）的工作照常傳。
/// - 上傳一律走續傳：服務記得收到哪裡，斷線、App 被關掉之後從那裡接著送。
/// - 每一件記下排進來時的帳號（[TransferJob.account]）：換了帳號，別人的工作停在
///   [JobState.waitingForAccount]，等原本的帳號登入才繼續，不會用別人的帳號送。
/// - 佇列檔裡不放連結的隨機碼：隨機碼交給 [SecretStore]（例如系統的安全儲存區），佇列檔只記
///   [TransferJob.linkRef]（隨機碼的雜湊，用來找回隨機碼，本身打不開連結）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';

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

  /// 排進來時登入的是別的帳號（[TransferJob.account]）：等那個帳號登入才繼續。
  waitingForAccount,

  /// 服務拒絕了，不會再試（[TransferJob.message] 寫原因）。
  failed,
  done,
  cancelled;

  bool get finished => this == done || this == failed || this == cancelled;
}

/// 兩個帳號（信箱）是不是同一個：不分大小寫。
bool sameAccount(String? a, String? b) => a != null && b != null && a.toLowerCase() == b.toLowerCase();

/// 一件工作的身分：經由哪條連結（隨機碼的雜湊）＋用哪個帳號的登入憑證（不分大小寫）。
/// 登入失效（401）只停同一個身分的工作。
String identityOf({String? linkRef, String? account}) => '${linkRef ?? ''}\n${account?.toLowerCase() ?? ''}';

/// 連結隨機碼的雜湊（佇列檔裡用它代替隨機碼）。
String linkRefOf(String link) => sha256.convert(utf8.encode(link)).toString().substring(0, 32);

/// 存連結隨機碼的地方。純 Dart 不知道系統的安全儲存區在哪裡，由用的人提供（例如 App 用
/// Android Keystore、Windows DPAPI、Mac 鑰匙圈）。
abstract class SecretStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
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
    String? linkRef,
    this.account,
    this.localAccess,
    this.batchId,
    this.batchRoot,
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
    this.accountKnown = true,
  })  : linkRef = linkRef ?? (link == null ? null : linkRefOf(link)),
        createdAt = createdAt ?? DateTime.now().toUtc();

  factory TransferJob.fromJson(Map json) {
    // 舊版的佇列檔直接存隨機碼（'link'）：讀進來後由佇列搬進 SecretStore，重寫的檔案就不再有它。
    final plainLink = json['link'] as String?;
    return TransferJob(
      id: json['id'] as String,
      kind: JobKind.values.byName(json['kind'] as String),
      space: json['space'] as String,
      spaceName: (json['space_name'] as String?) ?? '',
      remotePath: json['remote_path'] as String,
      localPath: json['local_path'] as String,
      link: plainLink,
      linkRef: (json['link_ref'] as String?) ?? (plainLink == null ? null : linkRefOf(plainLink)),
      account: json['account'] as String?,
      accountKnown: json.containsKey('account'),
      localAccess: json['local_access'] as String?,
      batchId: json['batch_id'] as String?,
      batchRoot: json['batch_root'] as String?,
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
  }

  final String id;
  final JobKind kind;
  final String space;

  /// 給人看的空間名稱（例如「我的雲端硬碟」、分享的名稱）。
  final String spaceName;
  final String remotePath;

  /// 上傳：要送的檔案；下載：要存到哪裡。
  final String localPath;

  /// 經由連結時的隨機碼（只在記憶體裡；重開時從 [SecretStore] 用 [linkRef] 找回來）。
  String? link;

  /// 經由連結時，隨機碼的雜湊（null＝不是經由連結）。
  final String? linkRef;

  /// 排進來時用哪個帳號的登入憑證（信箱）；null＝不用登入（經由公開連結）。
  String? account;

  /// 讀進來的佇列檔有沒有記帳號（舊版沒有記）。不存進檔案。
  bool accountKnown;

  /// 重開 App 後要重新取得本機檔案存取權時用的資料（由 App 決定內容，例如 Mac 沙盒的 security-scoped bookmark）；
  /// 佇列只負責存著，重開時交給 [TransferQueue.regainAccess]。
  final String? localAccess;

  /// 同一批（上傳一個資料夾、批次下載）的識別與那個資料夾的路徑：服務把同一批的活動紀錄合成一筆。
  /// 沒有（單獨的檔案）就是 null。
  final String? batchId;
  final String? batchRoot;

  Batch? get batch => batchId == null || batchRoot == null ? null : Batch(batchId!, batchRoot!);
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

  bool get viaLink => linkRef != null;

  /// 這件工作的身分（[identityOf]）。
  String get identity => identityOf(linkRef: linkRef, account: account);

  double? get fraction => total > 0 ? min(1.0, done / total) : null;

  Map<String, Object?> toJson() => {
        'id': id,
        'kind': kind.name,
        'space': space,
        'space_name': spaceName,
        'remote_path': remotePath,
        'local_path': localPath,
        'link_ref': linkRef,
        'account': account,
        'local_access': localAccess,
        'batch_id': batchId,
        'batch_root': batchRoot,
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

/// 取消了、但還沒請服務丟掉的續傳（服務忙、連不上）：之後再請一次。
class PendingDiscard {
  PendingDiscard({
    required this.uploadId,
    this.link,
    String? linkRef,
    this.account,
    this.attempts = 0,
    this.nextTry,
    DateTime? since,
  })  : linkRef = linkRef ?? (link == null ? null : linkRefOf(link)),
        since = since ?? DateTime.now().toUtc();

  factory PendingDiscard.fromJson(Map json) {
    final plainLink = json['link'] as String?;
    return PendingDiscard(
      uploadId: json['upload_id'] as String,
      link: plainLink,
      linkRef: (json['link_ref'] as String?) ?? (plainLink == null ? null : linkRefOf(plainLink)),
      account: json['account'] as String?,
      attempts: (json['attempts'] as num?)?.toInt() ?? 0,
      nextTry: json['next_try'] == null ? null : DateTime.parse(json['next_try'] as String),
      since: DateTime.parse(json['since'] as String),
    );
  }

  final String uploadId;
  String? link;
  final String? linkRef;
  final String? account;
  int attempts;
  DateTime? nextTry;
  final DateTime since;

  Map<String, Object?> toJson() => {
        'upload_id': uploadId,
        'link_ref': linkRef,
        'account': account,
        'attempts': attempts,
        'next_try': nextTry?.toIso8601String(),
        'since': since.toIso8601String(),
      };
}

/// 給佇列一個用戶端：帶好（經由連結時的）連結，與 account 那個帳號的登入憑證（account 是 null 就不帶）。
typedef ClientFor = UserClient Function(String? link, String? account);

class TransferQueue {
  TransferQueue({
    required this.store,
    required this.clientFor,
    this.schedule,
    this.regainAccess,
    this.secrets,
    this.currentAccount,
    DateTime Function()? clock,
  }) : _clock = clock ?? (() => DateTime.now().toUtc());

  /// 重開時，還沒傳完、帶 [TransferJob.localAccess] 的上傳先交給它重新取得檔案的存取權；
  /// 回 false（或丟錯）的那件標成失敗並說明，不會默默卡住。
  final Future<bool> Function(TransferJob job)? regainAccess;

  /// 連結的隨機碼存在這裡。沒給的話隨機碼只留在記憶體：重開後經由連結的工作會標成失敗。
  final SecretStore? secrets;

  /// 現在登入的帳號（信箱，沒登入是 null）。沒給的話不分帳號。
  final String? Function()? currentAccount;

  /// 重新取得存取權失敗時，那一件寫的原因。
  static const lostAccessMessage = '重開 App 後讀不到這個檔案（沒有存取權）：請重新拖進來上傳';

  /// 找不到連結的隨機碼時，那一件寫的原因。
  static const lostLinkMessage = '找不到這個連結的資料：請重新打開連結，再上傳或下載一次';

  /// 取消的續傳請服務丟掉，最多試幾天（服務 7 天後自己會清掉）。
  static const discardGiveUp = Duration(days: 7);

  /// 佇列存在這個 JSON 檔（App 關掉再打開時讀回來）。
  final File store;
  final ClientFor clientFor;

  /// 服務最近一次告訴我們的清醒時段（決定連不上時多久再試）。
  Schedule? Function()? schedule;
  final DateTime Function() _clock;

  final _jobs = <TransferJob>[];
  final _discards = <PendingDiscard>[];
  final _changes = StreamController<List<TransferJob>>.broadcast();
  final _random = Random();
  Completer<void>? _wake;
  CancelToken? _running;
  String? _runningId;
  bool _started = false;
  bool _stopped = false;
  bool _appTooOld = false;
  Timer? _saveTimer;
  Future<void> _saving = Future.value();

  /// 已經交給 [secrets] 的隨機碼（雜湊 → 正在寫或寫好了）。
  final _secretWrites = <String, Future<void>>{};

  /// 讀不懂的佇列檔改名後放在哪裡（沒有就是 null）。
  File? setAside;

  /// 每次有變化（含進度）都送出目前的全部工作。
  Stream<List<TransferJob>> get changes => _changes.stream;

  List<TransferJob> get jobs => List.unmodifiable(_jobs);

  /// 還沒請服務丟掉的續傳（測試與畫面用）。
  List<PendingDiscard> get pendingDiscards => List.unmodifiable(_discards);

  /// 有沒有任何身分的工作在等重新登入。
  bool get waitingForLogin => _jobs.any((job) => job.state == JobState.needsLogin);

  /// 這個身分（經由 [link] 這條連結、用 [account] 的登入憑證；一般登入 link 是 null，公開連結 account 是 null）
  /// 有沒有工作在等重新登入。
  bool waitingForLoginAs({String? link, String? account}) =>
      _blocked(identityOf(linkRef: link == null ? null : linkRefOf(link), account: account));

  bool _blocked(String identity) => _jobs.any((job) => job.state == JobState.needsLogin && job.identity == identity);

  /// 服務說這個 App 版本太舊（426）：佇列停下來，工作原封不動等更新後的 App 接著傳（或服務把最低版本
  /// 降下來之後 [resumeAfterUpdate]）。
  bool get waitingForUpdate => _appTooOld;

  static String secretKey(String linkRef) => 'arthur_drive_link_$linkRef';

  /// 讀回上次的佇列並開始處理。
  Future<void> start() async {
    if (_started) return;
    _started = true;
    var rewrite = await _load();
    rewrite = await _restoreLinks() || rewrite;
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
          rewrite = true;
        }
      }
    }
    if (rewrite) await _save();
    _emit();
    unawaited(_loop());
  }

  /// 讀佇列檔。回 true＝要重寫（舊格式、要搬隨機碼、要補帳號）。
  Future<bool> _load() async {
    if (!await store.exists()) return false;
    try {
      final data = jsonDecode(await store.readAsString());
      final List jobs;
      var discards = const <Object?>[];
      var rewrite = false;
      if (data is List) {
        jobs = data;
        rewrite = true;
      } else {
        jobs = (data as Map)['jobs'] as List;
        discards = (data['discards'] as List?) ?? const [];
      }
      final loaded = [for (final item in jobs) TransferJob.fromJson(item as Map)];
      final loadedDiscards = [for (final item in discards) PendingDiscard.fromJson(item as Map)];
      for (final job in loaded) {
        if (job.state == JobState.running || job.state == JobState.offline) job.state = JobState.queued;
        if (job.state == JobState.needsLogin) job.state = JobState.queued;
        if (!job.accountKnown) {
          // 舊版沒有記帳號，送的時候一律帶當時登入的憑證：當成現在登入的這個帳號
          // （佇列檔是登入著的時候寫的，最可能就是它）。
          job
            ..account = currentAccount?.call()
            ..accountKnown = true;
          rewrite = true;
        }
        if (job.link != null) rewrite = true;
      }
      for (final discard in loadedDiscards) {
        if (discard.link != null) rewrite = true;
      }
      _jobs.addAll(loaded);
      _discards.addAll(loadedDiscards);
      return rewrite;
    } on Object {
      // 讀不懂的佇列檔：改名留著（不刪），從空的開始（不讓 App 打不開）。
      await _setAside();
      return false;
    }
  }

  Future<void> _setAside() async {
    final now = _clock();
    String two(int v) => v.toString().padLeft(2, '0');
    final stamp = '${now.year}${two(now.month)}${two(now.day)}-${two(now.hour)}${two(now.minute)}${two(now.second)}';
    try {
      setAside = await store.rename('${store.path}.broken-$stamp');
    } on FileSystemException {
      // 改名不了就留在原地：下次存佇列時會蓋掉。
    }
  }

  /// 經由連結的工作：舊格式帶著的隨機碼搬進 [secrets]；新格式的從 [secrets] 找回來。
  /// 回 true＝有工作的狀態改了（找不到隨機碼）。
  Future<bool> _restoreLinks() async {
    var changed = false;
    final found = <String, String?>{};
    Future<String?> lookup(String ref) async {
      if (found.containsKey(ref)) return found[ref];
      String? value;
      try {
        value = await secrets?.read(secretKey(ref));
      } on Object {
        value = null;
      }
      return found[ref] = value;
    }

    for (final job in _jobs) {
      final ref = job.linkRef;
      if (ref == null) continue;
      if (job.link != null) {
        _keepSecret(ref, job.link!);
        found[ref] = job.link;
        continue;
      }
      job.link = await lookup(ref);
      if (job.link == null && !job.state.finished) {
        job
          ..state = JobState.failed
          ..message = lostLinkMessage;
        changed = true;
      }
    }
    for (final discard in _discards) {
      final ref = discard.linkRef;
      if (ref == null) continue;
      if (discard.link != null) {
        _keepSecret(ref, discard.link!);
        found[ref] = discard.link;
      } else {
        discard.link = await lookup(ref);
      }
    }
    return changed;
  }

  /// 把隨機碼交給 [secrets]（同一個連結只寫一次）。存佇列檔前會等它寫好。
  void _keepSecret(String ref, String link) {
    final vault = secrets;
    if (vault == null || _secretWrites.containsKey(ref)) return;
    _secretWrites[ref] = vault.write(secretKey(ref), link).catchError((Object _) {
      // 寫不進去：下次有同一個連結的工作時再試。這次重開後這件會標成找不到連結。
      _secretWrites.remove(ref);
    });
  }

  /// 沒有任何工作用到的連結：從 [secrets] 刪掉（在佇列檔不再提到它之後）。
  Future<void> _forgetUnusedLinks(Set<String> refs) async {
    final vault = secrets;
    if (vault == null || refs.isEmpty) return;
    await _save();
    for (final ref in refs) {
      if (_linkInUse(ref)) continue;
      _secretWrites.remove(ref);
      try {
        await vault.delete(secretKey(ref));
      } on Object {
        // 刪不掉就留著：只是一筆用不到的資料。
      }
    }
  }

  bool _linkInUse(String ref) => _jobs.any((j) => j.linkRef == ref) || _discards.any((d) => d.linkRef == ref);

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
    String? account,
    bool overwrite = false,
    String? skipped,
    String? localAccess,
    Batch? batch,
  }) =>
      _add(TransferJob(
        id: _newId(),
        kind: JobKind.upload,
        space: space,
        spaceName: spaceName,
        remotePath: rules.normalizePath(remotePath),
        localPath: localPath,
        link: link,
        account: account,
        localAccess: localAccess,
        batchId: batch?.id,
        batchRoot: batch?.root,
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
    String? account,
    Batch? batch,
  }) =>
      _add(TransferJob(
        id: _newId(),
        kind: JobKind.download,
        space: space,
        spaceName: spaceName,
        remotePath: remotePath,
        localPath: localPath,
        link: link,
        account: account,
        batchId: batch?.id,
        batchRoot: batch?.root,
      ));

  /// 取消一件（正在傳的會中斷；上傳會請服務丟掉收到一半的內容，請不成就之後再請）。
  Future<void> cancel(String id) async {
    final job = _find(id);
    if (job == null || job.state.finished) return;
    final wasRunning = _runningId == id;
    if (wasRunning) _running?.cancel();
    job.state = JobState.cancelled;
    job.message = '已取消';
    final uploadId = job.uploadId;
    // 服務那邊的續傳交給「請服務丟掉」處理；這件之後按重試會從頭開一個新的。
    job.uploadId = null;
    _changed();
    if (job.kind == JobKind.upload && uploadId != null) await _discardRemote(uploadId, job);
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

  /// 請服務丟掉一個續傳；請不成（忙、連不上、現在登入的不是那個帳號）就記下來之後再請。
  Future<void> _discardRemote(String uploadId, TransferJob job) async {
    final pending = PendingDiscard(uploadId: uploadId, link: job.link, linkRef: job.linkRef, account: job.account, since: _clock());
    if (!_accountMatches(pending.account) || (pending.linkRef != null && pending.link == null)) {
      _discards.add(pending);
      _changed();
      return;
    }
    try {
      await clientFor(pending.link, pending.account).cancelUpload(uploadId);
    } on Object catch (e) {
      _retryDiscardLater(pending, e);
      _discards.add(pending);
      _changed();
      _wakeUp();
    }
  }

  void _retryDiscardLater(PendingDiscard pending, Object error) {
    final now = _clock();
    if (error is OfflineException) {
      pending.nextTry = rules.nextProbe(now, schedule?.call()?.windows);
    } else {
      pending.attempts += 1;
      pending.nextTry = now.add(rules.backoff(pending.attempts, retryAfter: error is ArthurDriveException ? error.retryAfter : null));
    }
  }

  /// 到時間的「請服務丟掉」再請一次。
  Future<void> _flushDiscards() async {
    for (final pending in List.of(_discards)) {
      if (_stopped) return;
      final now = _clock();
      if (now.difference(pending.since) > discardGiveUp || (pending.linkRef != null && pending.link == null)) {
        // 服務那邊已經自己清掉了（或找不到連結，送不出去）：不再請。
        _discards.remove(pending);
        _changed();
        continue;
      }
      if (pending.nextTry != null && pending.nextTry!.isAfter(now)) continue;
      if (!_accountMatches(pending.account)) continue;
      try {
        await clientFor(pending.link, pending.account).cancelUpload(pending.uploadId);
        _discards.remove(pending);
      } on Object catch (e) {
        _retryDiscardLater(pending, e);
      }
      _changed();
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
    _reconcileAccounts();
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
    for (final pending in _discards) {
      if (pending.nextTry != null) {
        pending.nextTry = null;
        changed = true;
      }
    }
    // 沒有在等的就什麼都不做：桌面版每次視窗拿到焦點都會呼叫，不要每次都寫一次佇列檔。
    if (!changed) return;
    _changed();
    _wakeUp();
  }

  /// 服務不再說這個 App 太舊之後呼叫（擁有者把最低版本降下來了）：佇列接著傳。
  void resumeAfterUpdate() {
    if (!_appTooOld) return;
    _appTooOld = false;
    _changed();
    _wakeUp();
  }

  /// 重新登入之後呼叫：等登入的工作繼續（排進來時是別的帳號的，照樣等那個帳號）。
  void resumeAfterLogin() {
    for (final job in _jobs) {
      if (job.state == JobState.needsLogin) {
        job
          ..state = JobState.queued
          ..message = null;
      }
    }
    _reconcileAccounts();
    _changed();
    _wakeUp();
  }

  /// 登入的帳號換了（登出、換帳號登入）時呼叫：重新分出哪些工作現在能做。
  void accountChanged() {
    if (_reconcileAccounts()) _changed();
    _wakeUp();
  }

  /// 清掉已經結束的（完成、失敗、取消）。
  void clearFinished() {
    final refs = {for (final job in _jobs) if (job.state.finished && job.linkRef != null) job.linkRef!};
    _jobs.removeWhere((job) => job.state.finished);
    _changed();
    unawaited(_forgetUnusedLinks(refs));
  }

  // ------------------------------------------------------------ 內部

  bool _accountMatches(String? account) {
    final current = currentAccount;
    if (account == null || current == null) return true;
    return sameAccount(account, current());
  }

  /// 排隊中的工作照現在登入的帳號分成「能做」與「等原本的帳號」。回 true＝有改。
  bool _reconcileAccounts() {
    var changed = false;
    final blocked = {for (final job in _jobs) if (job.state == JobState.needsLogin) job.identity};
    for (final job in _jobs) {
      if (blocked.contains(job.identity) && (job.state == JobState.queued || job.state == JobState.offline)) {
        // 同一個身分已經有工作被回 401：這件送出去也一樣，一起等重新登入。
        job
          ..state = JobState.needsLogin
          ..nextTry = null
          ..message = '登入已失效：重新登入後繼續';
        changed = true;
        continue;
      }
      final mine = _accountMatches(job.account);
      if (!mine && (job.state == JobState.queued || job.state == JobState.offline)) {
        job
          ..state = JobState.waitingForAccount
          ..nextTry = null
          ..message = '排進來時登入的是 ${job.account}：等這個帳號登入後繼續';
        changed = true;
      } else if (mine && job.state == JobState.waitingForAccount) {
        job
          ..state = JobState.queued
          ..message = null;
        changed = true;
      }
    }
    return changed;
  }

  TransferJob _add(TransferJob job) {
    if (job.link != null) _keepSecret(job.linkRef!, job.link!);
    _jobs.add(job);
    _reconcileAccounts();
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
      if (_discards.isNotEmpty) await _flushDiscards();
      if (_stopped) break;
      final job = _next();
      if (job == null) {
        await _sleepUntilNeeded();
        continue;
      }
      await _run(job);
    }
  }

  TransferJob? _next() {
    if (_appTooOld) return null;
    if (_reconcileAccounts()) _changed();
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
    var discardNow = false;
    for (final pending in _discards) {
      if (!_accountMatches(pending.account)) continue;
      final at = pending.nextTry;
      if (at == null) {
        discardNow = true;
      } else if (earliest == null || at.isBefore(earliest)) {
        earliest = at;
      }
    }
    if (discardNow) return;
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
    if (job.viaLink && job.link == null) {
      job
        ..state = JobState.failed
        ..message = lostLinkMessage;
      _changed();
      return;
    }
    final cancel = CancelToken();
    _running = cancel;
    _runningId = job.id;
    job
      ..state = JobState.running
      ..message = null;
    _changed();
    final client = clientFor(job.link, job.account);
    try {
      if (job.kind == JobKind.upload) {
        await _upload(client, job, cancel);
      } else {
        await _download(client, job, cancel);
      }
      if (job.state == JobState.cancelled) {
        // 按取消的同時剛好傳完：照樣是取消，但說清楚東西已經在了。
        job.message = job.kind == JobKind.upload ? '已取消，但取消前已經傳完（檔案已存進阿舍雲）' : '已取消，但取消前已經下載完成';
      } else {
        job
          ..state = JobState.done
          ..attempts = 0
          ..nextTry = null;
      }
    } on CancelledException {
      if (job.state != JobState.cancelled && !_stopped) job.state = JobState.cancelled;
      if (_stopped && job.state == JobState.running) job.state = JobState.queued;
      if (job.state == JobState.cancelled && job.kind == JobKind.download) await _deletePart(job);
    } on OfflineException catch (e) {
      if (job.state != JobState.cancelled) {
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
      }
    } on ArthurDriveException catch (e) {
      if (job.state != JobState.cancelled) _onServiceError(job, e);
    } on FileSystemException catch (e) {
      if (job.state != JobState.cancelled) {
        job
          ..state = JobState.failed
          ..message = '讀寫本機檔案失敗：${e.message}${e.path == null ? '' : '（${e.path}）'}';
      }
    } on ArgumentError catch (e) {
      if (job.state != JobState.cancelled) {
        job
          ..state = JobState.failed
          ..message = '${e.message}';
      }
    } finally {
      _running = null;
      _runningId = null;
      _changed();
    }
  }

  void _onServiceError(TransferJob job, ArthurDriveException e) {
    if (e is AppTooOld) {
      // 不算失敗：更新後的 App 讀同一份佇列檔，從這裡接著傳。
      _appTooOld = true;
      job
        ..state = JobState.queued
        ..message = e.message;
      return;
    }
    if (e.code == 'incomplete') {
      // 送到一半連線斷了，服務已經記下收到哪裡：馬上接著送。
      job
        ..state = JobState.queued
        ..nextTry = null;
      return;
    }
    if (job.kind == JobKind.upload && e.code == 'not_found' && job.uploadId != null) {
      // 服務那邊的續傳不見了（傳完前超過 7 天、或被取消）：從頭開一個新的。
      // 只會用排進來時的帳號送（別的帳號的工作在 _next 就被擋下），所以不會變成用別人的帳號重傳。
      job
        ..uploadId = null
        ..done = 0
        ..state = JobState.queued;
      return;
    }
    switch (rules.classify(e.status, e.code, method: 'POST')) {
      case rules.Outcome.auth:
        // 只停這個身分：同一條連結＋帳號的其他工作在 _reconcileAccounts 跟著停，別的身分照常傳。
        job
          ..state = JobState.needsLogin
          ..message = e.message;
        _reconcileAccounts();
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
        final old = job.uploadId!;
        job
          ..uploadId = null
          ..sha256 = null;
        upload = null;
        await _discardRemote(old, job);
      }
    }
    if (upload == null) {
      job.message = '正在計算檢查碼…';
      _changed();
      // 大檔案要讀一陣子：百分比寫在說明裡（不動 done／total，總進度才不會先衝高再掉回 0），數字變了才通知。
      var shown = -1;
      job.sha256 = await sha256OfFile(file, cancel: cancel, onProgress: (done, total) {
        final percent = total > 0 ? done * 100 ~/ total : 100;
        if (percent == shown) return;
        shown = percent;
        job.message = '正在計算檢查碼… $percent%';
        _emit();
      });
      job.message = null;
      upload = await client.startUpload(job.space, job.remotePath, size, job.sha256!,
          overwrite: job.overwrite, batch: job.batch);
      if (job.state == JobState.cancelled) {
        // 開上傳的請求還在路上時按了取消：那時還不知道編號，現在請服務丟掉。
        await _discardRemote(upload.id, job);
        throw const CancelledException();
      }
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
    await client.download(job.space, job.remotePath, destination, cancel: cancel, batch: job.batch,
        onProgress: (done, total) {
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

  /// 存佇列檔。一次只有一個在寫（排在上一個後面），不會兩個同時寫同一個暫存檔而寫壞。
  Future<void> _save() {
    _saveTimer?.cancel();
    final next = _saving.then((_) => _write());
    _saving = next;
    return next;
  }

  Future<void> _write() async {
    try {
      // 隨機碼先寫進 SecretStore，佇列檔才記它的雜湊：中途當掉也不會只剩雜湊、找不回隨機碼。
      if (_secretWrites.isNotEmpty) await Future.wait(_secretWrites.values.toList());
      await store.parent.create(recursive: true);
      final tmp = File('${store.path}.tmp');
      final data = {
        // 3：多了 batch_id、batch_root（version 2 的檔案照樣讀得懂，沒有就是 null）。
        'version': 3,
        'jobs': [for (final job in _jobs) job.toJson()],
        'discards': [for (final pending in _discards) pending.toJson()],
      };
      await tmp.writeAsString(jsonEncode(data), flush: true);
      await tmp.rename(store.path);
    } on Object {
      // 存不了下次再存；佇列在記憶體裡照常運作。
    }
  }
}
