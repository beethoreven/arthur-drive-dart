/// 服務回應的資料（/web/v1）。
library;

import 'rules.dart';

DateTime? _time(Object? value) => value is String && value.isNotEmpty ? DateTime.tryParse(value)?.toUtc() : null;
int? _int(Object? value) => value is int ? value : (value is num ? value.toInt() : null);
String _str(Object? value, [String fallback = '']) => value is String ? value : fallback;

/// 權限：viewer（檢視）、editor（編輯）、owner（擁有者）。
enum Role {
  viewer,
  editor,
  owner;

  static Role parse(Object? value) => switch (value) {
        'owner' => Role.owner,
        'editor' => Role.editor,
        _ => Role.viewer,
      };

  /// 上傳、刪除（進垃圾桶）。
  bool get canWrite => this != Role.viewer;

  /// 新增資料夾、改名、搬移：可以編輯的人都可以（在被分享的範圍裡；分享的起點本身不行，由服務擋）。
  bool get canManage => this != Role.viewer;

  /// 管理分享與連結、救回垃圾桶、空間上限：只有擁有者（在阿舍雲管理做）。
  bool get isOwner => this == Role.owner;

  String get label => switch (this) {
        Role.viewer => '檢視',
        Role.editor => '編輯',
        Role.owner => '擁有者',
      };
}

/// 服務的清醒時段（UTC）。
class Schedule {
  const Schedule(this.windows, this.awakeUntil);

  factory Schedule.fromJson(Object? json) {
    if (json is! Map) return const Schedule([], null);
    final windows = <Span>[];
    for (final item in (json['windows'] as List?) ?? const []) {
      if (item is Map) {
        final start = _time(item['start']);
        final end = _time(item['end']);
        if (start != null && end != null) windows.add(Span(start, end));
      }
    }
    return Schedule(windows, _time(json['awake_until']));
  }

  final List<Span> windows;

  /// 現在這一段清醒到幾點（不在時段裡是 null）。
  final DateTime? awakeUntil;
}

/// 一個起點：擁有者的整個雲端硬碟（drive）、一筆分享（s12），或經由連結（link）。
class Space {
  const Space({required this.id, required this.name, required this.kind, required this.role});

  factory Space.fromJson(Map json) => Space(
        id: _str(json['id']),
        name: _str(json['name']),
        kind: _str(json['kind'], 'dir'),
        role: Role.parse(json['role']),
      );

  final String id;
  final String name;

  /// dir 或 file（只分享了一個檔案）。
  final String kind;
  final Role role;

  bool get isFile => kind == 'file';
}

/// 登入的人看得到什麼（GET /web/v1/me）。
class Me {
  const Me({required this.email, required this.role, required this.spaces, required this.schedule});

  factory Me.fromJson(Map json) => Me(
        email: _str(json['email']),
        role: _str(json['role']),
        spaces: [for (final s in (json['spaces'] as List? ?? const [])) Space.fromJson(s as Map)],
        schedule: Schedule.fromJson(json['schedule']),
      );

  final String email;

  /// owner 或 user。
  final String role;
  final List<Space> spaces;
  final Schedule schedule;

  bool get isOwner => role == 'owner';
}

/// 經由連結看到的（GET /web/v1/link）。
class LinkInfo {
  const LinkInfo({
    required this.name,
    required this.kind,
    required this.access,
    required this.role,
    required this.email,
    required this.expiresAt,
    required this.quota,
    required this.schedule,
  });

  factory LinkInfo.fromJson(Map json) => LinkInfo(
        name: _str(json['name']),
        kind: _str(json['kind'], 'dir'),
        access: _str(json['access'], 'public'),
        role: Role.parse(json['role']),
        email: json['email'] as String?,
        expiresAt: _time(json['expires_at']),
        quota: json['quota'] is Map ? Quota.fromJson(json['quota'] as Map) : null,
        schedule: Schedule.fromJson(json['schedule']),
      );

  final String name;
  final String kind;

  /// public（不用登入）或 signed_in（要登入）。
  final String access;
  final Role role;
  final String? email;
  final DateTime? expiresAt;
  final Quota? quota;
  final Schedule schedule;

  Space get space => Space(id: 'link', name: name, kind: kind, role: role);
}

/// 可以編輯的連結的資料夾上限。
class Quota {
  const Quota(this.limit, this.used);
  factory Quota.fromJson(Map json) => Quota(_int(json['limit']) ?? 0, _int(json['used']) ?? 0);
  final int limit;
  final int used;
}

/// 資料夾裡的一項，或單一檔案。
class Entry {
  const Entry({
    required this.name,
    required this.path,
    required this.isDir,
    required this.typeName,
    this.size,
    this.mtime,
    this.preview,
  });

  factory Entry.fromJson(Map json, {required String folder}) {
    final name = _str(json['name']);
    return Entry(
      name: name,
      path: joinPath(folder, name),
      isDir: json['type'] == 'dir',
      typeName: _str(json['type_name']),
      size: _int(json['size']),
      mtime: _time(json['mtime']),
      preview: PreviewKind.parse(json['preview']),
    );
  }

  final String name;

  /// 空間裡的位置（不含空間本身）。
  final String path;
  final bool isDir;

  /// Windows 對這種檔案的稱呼，例如「PDF 文件」（服務算好的）。
  final String typeName;
  final int? size;
  final DateTime? mtime;

  /// 能在 App 裡預覽的種類；不能預覽是 null。
  final PreviewKind? preview;
}

enum PreviewKind {
  image,
  text,
  pdf,
  audio,
  video;

  static PreviewKind? parse(Object? value) {
    for (final kind in PreviewKind.values) {
      if (kind.name == value) return kind;
    }
    return null;
  }
}

/// 一個資料夾的內容（或單一檔案的分享）。
class Listing {
  const Listing({
    required this.name,
    required this.path,
    required this.role,
    required this.isDir,
    required this.entries,
    this.file,
    this.quota,
  });

  factory Listing.fromJson(Map json) {
    final path = _str(json['path']);
    final isDir = json['type'] == 'dir';
    return Listing(
      name: _str(json['name']),
      path: path,
      role: Role.parse(json['role']),
      isDir: isDir,
      entries: isDir
          ? [for (final e in (json['entries'] as List? ?? const [])) Entry.fromJson(e as Map, folder: path)]
          : const [],
      file: isDir
          ? null
          : Entry(
              name: _str(json['name']),
              path: path,
              isDir: false,
              typeName: _str(json['type_name']),
              size: _int(json['size']),
              mtime: _time(json['mtime']),
              preview: PreviewKind.parse(json['preview']),
            ),
      quota: json['quota'] is Map ? Quota.fromJson(json['quota'] as Map) : null,
    );
  }

  final String name;
  final String path;
  final Role role;
  final bool isDir;
  final List<Entry> entries;

  /// 只分享了一個檔案時，那個檔案。
  final Entry? file;
  final Quota? quota;
}

/// 存好的上傳。
class UploadResult {
  const UploadResult({required this.path, required this.size, required this.state, this.mtime});

  factory UploadResult.fromJson(Map json) => UploadResult(
        path: _str(json['path']),
        size: _int(json['size']) ?? 0,
        state: _str(json['state']),
        mtime: _time(json['mtime']),
      );

  final String path;
  final int size;

  /// created、replaced 或 unchanged（內容一樣，沒有動）。
  final String state;
  final DateTime? mtime;
}

/// 服務那邊一個還沒傳完的續傳上傳。
class RemoteUpload {
  const RemoteUpload({required this.id, required this.path, required this.size, required this.offset, required this.sha256});

  factory RemoteUpload.fromJson(Map json) => RemoteUpload(
        id: _str(json['id']),
        path: _str(json['path']),
        size: _int(json['size']) ?? 0,
        offset: _int(json['offset']) ?? 0,
        sha256: _str(json['sha256']),
      );

  final String id;
  final String path;
  final int size;
  final int offset;
  final String sha256;
}

/// 打開舊的分享網址時，要從哪裡打開（擁有者是雲端硬碟裡的位置，其他人是自己看得到它的空間）。
class ShareLocation {
  const ShareLocation(this.space, this.path, this.active);
  factory ShareLocation.fromJson(Map json) =>
      ShareLocation(_str(json['space'], 'drive'), _str(json['path']), json['active'] == true);
  final String space;
  final String path;
  final bool active;
}

/// 網址 #item=<代號> 對這個人要從哪裡打開：空間（drive 或自己的某一筆分享 s12）、空間裡的路徑、
/// 種類（dir／file）、這個人在那裡的權限。
class ItemPlace {
  const ItemPlace(this.space, this.path, this.kind, this.role);
  factory ItemPlace.fromJson(Map json) =>
      ItemPlace(_str(json['space'], 'drive'), _str(json['path']), _str(json['kind'], 'dir'), _str(json['role'], 'viewer'));
  final String space;
  final String path;
  final String kind;
  final String role;

  bool get isFile => kind == 'file';
}

/// 往下層搜尋的結果：淺的先列、同層照名稱；超過上限（200 筆或 10 秒）時 truncated。
class SearchResults {
  const SearchResults(this.entries, this.truncated);
  factory SearchResults.fromJson(Map json) => SearchResults([
        for (final item in (json['results'] as List? ?? const []).whereType<Map>())
          Entry.fromJson(item, folder: parentPath(_str(item['path']))),
      ], json['truncated'] == true);

  /// 每一項的 path 跟清單一樣是相對於空間的完整位置。
  final List<Entry> entries;
  final bool truncated;
}

/// 資料夾（或檔案）的總大小與裡面有幾個東西（所有層，不含自己；規則跟清單一樣）。
class FolderStats {
  const FolderStats(this.path, this.size, this.folders, this.files, {this.truncated = false});
  factory FolderStats.fromJson(Map json) => FolderStats(
        _str(json['path']),
        _int(json['size']) ?? 0,
        _int(json['folders']) ?? 0,
        _int(json['files']) ?? 0,
        truncated: json['truncated'] == true, // 舊版的服務沒有這一欄：當成算完了
      );
  final String path;
  final int size;
  final int folders;
  final int files;

  /// 服務算到時間上限就停：數字是「至少」。
  final bool truncated;
}

/// 自然排序：資料夾在前，名稱裡的數字照數值排（跟網頁、阿舍雲管理同一套）。
int compareEntries(Entry a, Entry b) {
  if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
  return naturalCompare(a.name, b.name);
}

final _chunks = RegExp(r'(\d+)|(\D+)');

int naturalCompare(String a, String b) {
  final x = _chunks.allMatches(a.toLowerCase()).toList();
  final y = _chunks.allMatches(b.toLowerCase()).toList();
  for (var i = 0; i < x.length && i < y.length; i++) {
    final p = x[i].group(0)!;
    final q = y[i].group(0)!;
    final pn = x[i].group(1) != null;
    final qn = y[i].group(1) != null;
    if (pn && qn) {
      final c = BigInt.parse(p).compareTo(BigInt.parse(q));
      if (c != 0) return c;
      if (p.length != q.length) return p.length - q.length;
    } else {
      final c = p.compareTo(q);
      if (c != 0) return c;
    }
  }
  final c = x.length - y.length;
  return c != 0 ? c : a.compareTo(b);
}
