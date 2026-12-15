/// 阿舍雲網頁的網址 ↔ 位置（跟網頁的 route.js 同一套）。
///
///   …/#item=代號                     某一個資料夾或檔案（誰複製都一樣，打開時照每個人自己的權限算）
///   …/#link=隨機碼&path=子資料夾    經由連結
///   …/#space=drive&path=相片/2026   登入後的雲端硬碟（擁有者）或某一筆分享（s12）
library;

class DriveRoute {
  const DriveRoute({this.link, this.item, this.space, this.path = ''});

  /// 連結的隨機碼（經由連結時）。
  final String? link;

  /// 空間（drive、s12；經由連結時是 link）。null＝首頁（列出分享）。
  final String? space;
  final String path;

  /// 項目的網址代號（#item=）：要先問服務這個項目對這個人從哪裡打開（UserClient.itemPlace）。
  final String? item;

  bool get isLink => link != null;

  /// 分享的空間（s12）→ 分享那一組的編號；不是分享的空間回 null。
  int? get shareId {
    final match = RegExp(r'^s([1-9][0-9]*)$').firstMatch(space ?? '');
    return match == null ? null : int.parse(match.group(1)!);
  }

  /// 從網址的 # 後面解析；不是阿舍雲的網址（沒有 link、item、space）回首頁。
  static DriveRoute parse(String fragment) {
    final text = fragment.startsWith('#') ? fragment.substring(1) : fragment;
    Map<String, String> params;
    try {
      params = Uri.splitQueryString(text);
    } on Object {
      params = const {};
    }
    final path = (params['path'] ?? '').split('/').where((s) => s.isNotEmpty).join('/');
    final link = (params['link'] ?? '').trim();
    if (link.isNotEmpty) return DriveRoute(link: link, space: 'link', path: path);
    final item = (params['item'] ?? '').trim();
    if (item.isNotEmpty) return DriveRoute(item: item);
    final space = (params['space'] ?? '').trim();
    return space.isEmpty ? const DriveRoute() : DriveRoute(space: space, path: path);
  }

  /// 從整個網址解析（例如 App Links 收到的網址）。
  static DriveRoute fromUri(Uri uri) => parse(uri.fragment);

  /// 網址的 # 後面（不含 #）。
  String toFragment() {
    if (link == null && space == null && item != null) return 'item=${Uri.encodeQueryComponent(item!)}';
    final params = <String, String>{
      if (link != null) 'link': link!,
      if (link == null && space != null) 'space': space!,
      if (path.isNotEmpty && (link != null || space != null)) 'path': path,
    };
    return Uri(queryParameters: params.isEmpty ? null : params).query;
  }

  @override
  bool operator ==(Object other) =>
      other is DriveRoute && other.link == link && other.item == item && other.space == space && other.path == path;

  @override
  int get hashCode => Object.hash(link, item, space, path);

  @override
  String toString() => 'DriveRoute(${toFragment()})';
}
