# 中文

## arthur-drive-dart — 阿舍雲的 Dart 用戶端

純 Dart（不依賴 Flutter）的阿舍雲用戶端，給阿舍雲端硬碟 App 與之後其他 Dart／Flutter 程式用。目前有 `UserClient`：用 Google 登入換來的登入憑證，走服務的公開入口（`/web/v1`），做的事跟網頁一樣。這份文件分成兩個獨立的部分，請依需求閱讀：

- **[專案報告](#專案報告)**：有哪些東西、上傳與下載怎麼接續、離線時怎麼辦、傳輸佇列。
- **[架設 SOP](#架設-sop)**：怎麼加進專案、怎麼跑測試。

這兩部分刻意分開，不要交叉閱讀；報告是背景知識，SOP 是操作手冊。

---

## 專案報告

### 有哪些東西

| 檔案 | 內容 |
| --- | --- |
| `lib/src/user_client.dart` | `UserClient`：登入、登出、`me`、連結資訊、列清單、新增資料夾、改名、移動、刪除、下載（接續）、預覽、上傳（接續）。 |
| `lib/src/queue.dart` | `TransferQueue`：上傳與下載的佇列，存成 JSON 檔，App 關掉再打開會接著做。 |
| `lib/src/rules.dart` | 跟 Python client 同一套的規則：逾時、重試的間隔、照服務的清醒時段決定下一次什麼時候試、名稱與路徑的檢查（NFC）。 |
| `lib/src/links.dart` | `DriveRoute`：解析網頁網址 `#` 後面的位置（`space=…`、`link=…`、`path=…`），跟網頁的 `route.js` 同一套。 |
| `lib/src/errors.dart` | 服務的錯誤代碼、`OfflineException`（為什麼連不上）、給人看的說明。 |
| `lib/src/models.dart` | 清單、項目、權限、連結、空間上限等資料。 |

### 上傳：照 tus 1.0 的方式接續

上傳先算檔案的 SHA-256，再向服務開一個上傳（大小、位置、檢查碼），之後一段一段（每次最多 8 MB）用 `PATCH` 送，每段帶 `Upload-Offset`。斷掉之後先 `HEAD` 問服務收到哪裡，從那裡接著送。全部收到後服務才核對檢查碼、換上新檔。內容跟雲端上已經有的一樣時，服務直接回「沒有變動」，不用再送。

不直接用 tus 的現成套件：服務只做了 tus 1.0 core 加 creation 的子集，而且開上傳時要帶阿舍雲自己的欄位（位置、檢查碼、要不要覆蓋）。

### 下載：一次性的票加 Range

下載先拿一張 60 秒的票，再用票下載；內容先寫進 `<目的地>.part`，斷掉後再拿一張新票，用 `Range` 加 `If-Range` 從 `.part` 的大小接著下載。檔案在中間被換掉時服務會回整份，就從頭來。Windows 上，換成正式的檔名之前會加上「從網路來的」標記（跟瀏覽器下載的一樣，見 `lib/src/web_mark.dart`）。

### 離線

連不上時丟出 `OfflineException`，帶原因（電腦睡著、沒網路、逾時）。`TransferQueue` 遇到它就把工作標成「不在線上」，照 Python client 的節奏再試：30 秒起、每次加倍、最多 1 小時、±20% 的隨機；知道服務的清醒時段時，下一個時段開始後 45 秒一定試一次。App 可以呼叫 `retryNow()` 叫它馬上試（例如 App 回到前景）。

### 登入憑證失效

服務回 401 時，`Transport` 呼叫 `reauthenticate`（由 App 提供，重新走 Google 登入），成功就重送一次；佇列裡的工作則標成「要重新登入」，登入後 `resumeAfterLogin()` 接著做。只停同一個身分（同一條連結＋同一個帳號）的工作，別的帳號、公開連結的工作照常傳；`waitingForLoginAs(link:, account:)` 回答某個身分有沒有工作在等登入。

### App 版本太舊

服務設了 App 的最低版本時，`ping()` 的 `minAppVersion` 會帶它；比它舊的 App 送其他請求會被回 426，`Transport` 把它變成 `AppTooOld`（`min` 是最低版本），並呼叫 `onAppTooOld`（App 用來換成「需要更新」的畫面）。佇列遇到它不把工作算失敗，而是停下來（`waitingForUpdate`），更新後的 App 讀同一份佇列檔接著傳；擁有者把最低版本降下來時，App 呼叫 `resumeAfterUpdate()` 讓佇列接著傳。

### 縮圖與批次

`thumbnail()` 拿圖片的縮圖（服務產生的 WebP）；不是圖片或做不出縮圖時回 null，帶上次的 ETag 沒變時回 `notModified`。上傳一個資料夾、批次下載時，同一批的工作帶同一個 `Batch`（識別＋資料夾路徑），開續傳與換下載票的請求會加上 `X-Arthur-Batch`、`X-Arthur-Batch-Root`，服務把活動紀錄合成一筆。佇列檔（version 3）記著每件的批次，version 2 的照樣讀得懂。

### 不公開連結

跟網頁一樣：先不帶登入憑證打開連結，服務回 `login_required` 時才帶。`link` 設定後每個請求都帶 `X-Arthur-Link`。

### 已知限制

- 只有 `UserClient`（網頁的那一套 API）；給程式用的 `/api/v1`（程式金鑰）還沒做。
- 佇列一次只做一件工作。
- 上傳前要讀一次整個檔案算檢查碼，大檔要等一下才開始送。

---

## 架設 SOP

### Part A. 環境需求

- Dart 3.6 以上（或附帶它的 Flutter）。
- 跑整合測試要阿舍雲服務的原始碼與它的虛擬環境（Python 3.12，在同一層的 `arthur-drive-host`）。

### Part B. 加進專案

這個套件沒有放上 pub.dev，用路徑或 git 加：

```yaml
dependencies:
  arthur_drive:
    path: ../arthur-drive-dart
```

```dart
import 'package:arthur_drive/arthur_drive.dart';

final client = UserClient(baseUrl: Uri.parse('https://<公開入口>'), userAgent: 'MyApp/1.0 (Windows 10)');
final session = await client.login(googleIdToken);
client.token = session.token;
final listing = await client.list('drive', '');
```

### Part C. 跑測試

```powershell
dart pub get
dart test test/unit_test.dart
```

整合測試會用 `tool/fake_host.py` 起一個拋棄式的服務（暫存資料夾、隨機的埠，兩個測試帳號、一條公開連結、一條不公開連結），測完就關；縮圖、批次紀錄、App 版本太舊這幾個測試要服務 1.1.0 以上。`ARTHUR_DRIVE_HOST_PYTHON` 指到服務虛擬環境的 python，沒設就略過：

```powershell
$env:ARTHUR_DRIVE_HOST_PYTHON = "..\arthur-drive-host\.venv\Scripts\python.exe"
dart test test/integration_test.dart
```

---

# English

## arthur-drive-dart — Dart client for arthur-drive

A pure Dart client (no Flutter dependency) for arthur-drive, used by the Arthur Drive app and later by other Dart or Flutter programs. It currently provides `UserClient`: it signs in with Google, then uses arthur-drive's own session token on the service's public entrance (`/web/v1`) to do what the web page does. This document has two independent parts:

- **[Project Report](#project-report)**: what is in it, how uploads and downloads resume, what happens offline, the transfer queue.
- **[Setup Guide](#setup-guide)**: adding it to a project and running the tests.

The two parts are deliberately separate; the report is background, the guide is a manual.

---

## Project Report

### What is in it

| File | Contents |
| --- | --- |
| `lib/src/user_client.dart` | `UserClient`: sign in and out, `me`, link info, list, new folder, rename, move, delete, download (resumable), preview, upload (resumable). |
| `lib/src/queue.dart` | `TransferQueue`: a queue of uploads and downloads saved as a JSON file, so work continues after the app restarts. |
| `lib/src/rules.dart` | The same rules as the Python client: timeouts, retry intervals, when to try next based on the service's awake windows, name and path checks (NFC). |
| `lib/src/links.dart` | `DriveRoute`: parses the location after `#` in a web URL (`space=…`, `link=…`, `path=…`), the same way the web page's `route.js` does. |
| `lib/src/errors.dart` | The service's error codes, `OfflineException` (why it is unreachable), and human-readable messages. |
| `lib/src/models.dart` | Listings, entries, roles, links, quotas. |

### Uploads resume the tus 1.0 way

An upload first hashes the file with SHA-256, then opens an upload on the service (size, path, checksum) and sends the content in pieces of at most 8 MB with `PATCH`, each carrying `Upload-Offset`. After an interruption it asks with `HEAD` how much arrived and continues from there. Only when everything has arrived does the service verify the checksum and swap in the new file. If the content is already on the drive, the service answers "unchanged" and nothing is sent.

It does not use an off-the-shelf tus package: the service implements only a subset (tus 1.0 core plus creation), and opening an upload needs arthur-drive's own fields (path, checksum, overwrite).

### Downloads: a one-time ticket plus Range

A download first gets a 60-second ticket, then downloads with it into `<destination>.part`. After an interruption it gets a new ticket and continues from the size of the `.part` file with `Range` and `If-Range`. If the file changed in the meantime, the service sends the whole file and the download starts over. On Windows the file gets the "from the internet" mark (the same as a browser download, see `lib/src/web_mark.dart`) before it takes its final name.

### Offline

When the service cannot be reached, it throws `OfflineException` with a reason (computer asleep, no network, timeout). `TransferQueue` marks the job "offline" and retries on the Python client's schedule: from 30 seconds, doubling, up to 1 hour, ±20% jitter; when the service's awake windows are known, it always tries 45 seconds after the next window starts. The app can call `retryNow()` to try at once (for example when it returns to the foreground).

### Expired session tokens

On 401, `Transport` calls `reauthenticate` (supplied by the app, which signs in with Google again) and, if it succeeds, sends the request once more. Jobs in the queue are marked "needs sign-in" and continue after `resumeAfterLogin()`. Only jobs of the same identity (same link plus same account) stop; other accounts' and public-link jobs keep going. `waitingForLoginAs(link:, account:)` tells whether an identity has jobs waiting for sign-in.

### App too old

When the service sets a minimum app version, `ping()` carries it in `minAppVersion`; an older app gets 426 for other requests, which `Transport` turns into `AppTooOld` (`min` is the minimum version) while calling `onAppTooOld` (the app uses it to switch to an "update required" screen). The queue does not fail the job: it stops (`waitingForUpdate`), and the updated app picks up the same queue file; if the owner lowers the minimum version instead, the app calls `resumeAfterUpdate()` and the queue continues.

### Thumbnails and batches

`thumbnail()` fetches an image's thumbnail (a WebP made by the service); it returns null when there is none, and `notModified` when the ETag from last time still matches. When uploading a folder or downloading several items, the jobs of one batch carry the same `Batch` (an id plus the folder's path); the requests that open an upload or ask for a download ticket then add `X-Arthur-Batch` and `X-Arthur-Batch-Root`, and the service records the batch as one log entry. The queue file (version 3) keeps each job's batch, and version 2 files still load.

### Sign-in links

As on the web page: a link is first opened without the session token, and the token is added only when the service answers `login_required`. Once `link` is set, every request carries `X-Arthur-Link`.

### Known limitations

- Only `UserClient` (the web page's API); the program API `/api/v1` (program keys) is not done yet.
- The queue runs one job at a time.
- An upload reads the whole file once to compute the checksum before sending, so large files take a moment to start.

---

## Setup Guide

### Part A. Requirements

- Dart 3.6 or later (or a Flutter that includes it).
- The integration tests need the arthur-drive service source and its virtual environment (Python 3.12, `arthur-drive-host` next to this folder).

### Part B. Adding it to a project

The package is not on pub.dev; add it by path or git:

```yaml
dependencies:
  arthur_drive:
    path: ../arthur-drive-dart
```

```dart
import 'package:arthur_drive/arthur_drive.dart';

final client = UserClient(baseUrl: Uri.parse('https://<public entrance>'), userAgent: 'MyApp/1.0 (Windows 10)');
final session = await client.login(googleIdToken);
client.token = session.token;
final listing = await client.list('drive', '');
```

### Part C. Running the tests

```powershell
dart pub get
dart test test/unit_test.dart
```

The integration tests start a throwaway service with `tool/fake_host.py` (temporary folder, random ports, two test accounts, one public link and one sign-in link) and stop it afterwards; the thumbnail, batch record and outdated-app tests need service 1.1.0 or later. Point `ARTHUR_DRIVE_HOST_PYTHON` at the python of the service's virtual environment; without it they are skipped:

```powershell
$env:ARTHUR_DRIVE_HOST_PYTHON = "..\arthur-drive-host\.venv\Scripts\python.exe"
dart test test/integration_test.dart
```
