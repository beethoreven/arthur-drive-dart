/// Windows 的「從網路來的」標記。
library;

import 'dart:io';

/// 替下載的檔案加上「從網路來的」標記（NTFS 的 Zone.Identifier 資料流，跟瀏覽器下載的一樣）：打開時 SmartScreen
/// 會檢查執行檔，Office 先用「受保護的檢視」、不執行巨集。標記跟著檔案，改名之後還在。
///
/// 只有 Windows 有這個標記，其他系統什麼都不做。加不上去（例如存到 exFAT 的隨身碟）不影響下載。
Future<void> markFromInternet(File file) async {
  if (!Platform.isWindows) return;
  try {
    await File('${file.path}:Zone.Identifier').writeAsString('[ZoneTransfer]\r\nZoneId=3\r\n', flush: true);
  } on FileSystemException {
    // 這個磁碟沒有資料流：檔案照樣能用，只是沒有提醒。
  }
}
