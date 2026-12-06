"""整合測試用：起一個拋棄式的阿舍雲服務（只開公開入口要的部分），Google 登入換成假的。

用阿舍雲服務的原始碼跑（服務 repo 的虛擬環境）：

    <服務>/.venv/Scripts/python tool/fake_host.py

印出一行 JSON（公開入口的埠號、連結的隨機碼）之後一直跑，直到標準輸入被關掉。
假的 Google 登入：credential 寫成 "good:<信箱>" 就當作那個帳號。
- owner@example.com 是擁有者；
- friend@example.com 被分享了「共用」資料夾（編輯）；
- 「公開」資料夾有一條公開連結（只能檢視），「收件」資料夾有一條不公開、可以編輯的連結。

之後從標準輸入收指令（見 main 的最後），需要阿舍雲服務 1.1.0 以上。
"""

from __future__ import annotations

import json
import sys
import tempfile
from pathlib import Path

from arthur_drive_host.auth_google import GoogleIdentity, LoginRejected
from arthur_drive_host.awake import ThreadPower
from arthur_drive_host.core import rules
from arthur_drive_host.home import Home
from arthur_drive_host.service import Service, configure_data_root

OWNER = "owner@example.com"
FRIEND = "friend@example.com"


def fake_verifier(credential: str, client_id: object) -> GoogleIdentity:
    if not credential.startswith("good:"):
        raise LoginRejected("Google 的登入憑證無效")
    email = credential[len("good:") :].lower()
    return GoogleIdentity(email=email, name=email.split("@")[0], subject="sub-" + email)


def main() -> None:
    with tempfile.TemporaryDirectory(prefix="arthur-drive-fake-") as scratch:
        root = Path(scratch)
        data = root / "data"
        for folder in ("共用", "公開", "收件", "相片"):
            (data / folder).mkdir(parents=True)
        (data / "公開" / "說明.txt").write_text("hello from arthur drive\n", encoding="utf-8")
        (data / "相片" / "a.txt").write_bytes(b"0123456789" * 100_000)
        from PIL import Image  # 服務 1.1.0 起的相依套件

        Image.new("RGB", (640, 480), (200, 160, 40)).save(data / "相片" / "圖.png")
        home = Home(root / "home")
        home.ensure()
        service = Service(home, power=ThreadPower(), google_verifier=fake_verifier, manage_power=False)
        configure_data_root(service.settings, str(data), create=False)
        settings = service.settings
        settings.owner_email = OWNER
        settings.google_client_id = "123-fake.apps.googleusercontent.com"
        settings.web_url = "https://example.github.io/arthur-drive-web/"
        settings.public_enabled = True
        ports = service.start(public_port=0, private_port=0)
        service.shares.create(("共用",), FRIEND, rules.EDITOR, actor="test")
        public = service.links.create(("公開",), expires_at=None, actor="test")
        signed_in = service.links.create(
            ("收件",), expires_at=None, actor="test", access=rules.LINK_SIGNED_IN, role=rules.EDITOR,
            quota_bytes=100 * rules.MB,
        )
        print(
            json.dumps(
                {
                    "public_port": ports["public"],
                    "public_link": public.code,
                    "signed_in_link": signed_in.code,
                    "data": str(data),
                }
            ),
            flush=True,
        )
        try:
            # 標準輸入一行一個指令，各回一行 JSON（給整合測試用）；被關掉就結束。
            #   min <版本>｜min -   設定（或清掉）App 的最低版本
            #   events             最近的活動紀錄
            for line in sys.stdin:
                command, _, arg = line.strip().partition(" ")
                if command == "min":
                    settings.min_app_version = None if arg in ("", "-") else arg
                    print(json.dumps({"ok": True}), flush=True)
                elif command == "events":
                    print(json.dumps(service.events.query(limit=50), ensure_ascii=False, default=str), flush=True)
                else:
                    print(json.dumps({"error": command}), flush=True)
        finally:
            service.stop()


if __name__ == "__main__":
    main()
