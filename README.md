# WinRemote — Điều khiển Windows từ iPhone

Bộ dự án gồm 2 phần:
- **`WindowsAgent/`**: Server chạy trên máy tính Windows (.NET 10, WebSocket + Win32 `SendInput` + stream màn hình JPEG).
- **`iOSApp/`**: Ứng dụng iPhone viết bằng SwiftUI + SwiftPM, cấu hình sẵn để build & cài đặt từ Windows bằng **`xtool`**.

---

## 1. Chạy `WindowsAgent` trên Windows

```powershell
cd WindowsAgent
dotnet run
```

Có thể tùy chỉnh cổng hoặc mã PIN:
```powershell
dotnet run -- --port 8765 --pin 123456
```

Khi chạy, console sẽ hiển thị:
- Địa chỉ WebSocket LAN (`ws://192.168.x.x:8765/ws`)
- Mã **PIN 6 số** để ghép đôi từ iPhone

> **Windows Firewall:** Lần đầu chạy, nếu Windows hỏi quyền mạng, chọn **Allow access** (Private networks). Nếu cần mở thủ công port `8765`:
> ```powershell
> netsh advfirewall firewall add rule name="WinRemote" dir=in action=allow protocol=TCP localport=8765
> ```

---

## 2. Build file `.ipa` bằng GitHub Actions & cài lên iPhone bằng Sideloadly (Không cần Mac / WSL)

1. Tạo một repository mới trên [GitHub](https://github.com/new) (Public để miễn phí không giới hạn phút).
2. Đẩy toàn bộ thư mục dự án này lên nhánh `main` của repository.
3. Vào tab **Actions** trên GitHub → chọn workflow **Build iOS IPA** (sẽ tự chạy khi push `iOSApp/**`, hoặc bấm **Run workflow**).
4. Khi chạy xong (khoảng 2–3 phút), tải artifact **`WinRemote-ipa`** và giải nén ra file `WinRemote.ipa`.
5. Cài **Sideloadly** (miễn phí trên Windows, tại https://sideloadly.io):
   - Cắm iPhone vào PC qua USB, bấm **Trust**.
   - Kéo file `WinRemote.ipa` vào Sideloadly, nhập Apple ID miễn phí rồi bấm **Start**.
   - Trên iPhone: vào **Settings > Privacy & Security > Developer Mode** (bật lên) và **Settings > General > VPN & Device Management** → **Trust** profile.
   - *(App ký bằng Apple ID miễn phí sẽ hết hạn sau 7 ngày — chỉ cần mở Sideloadly ký lại.)*

---

## 3. (Tùy chọn) Cài `xtool` trên Windows (qua WSL 2) & build `iOSApp`

`xtool` chạy bên trong **WSL 2 (Ubuntu)** để build và cài app SwiftUI lên iPhone thật mà không cần Mac.

### Bước A — Trên Windows (PowerShell quyền Administrator)
1. Cài WSL 2 + Ubuntu rồi **khởi động lại máy**:
   ```powershell
   wsl --install -d Ubuntu
   ```
2. Cài `usbipd-win` để chuyển cổng USB iPhone vào WSL:
   ```powershell
   winget install --exact dorssel.usbipd-win
   ```

### Bước B — Trong Ubuntu (WSL)
1. Cài dependencies và `xtool`:
   ```bash
   sudo apt-get update && sudo apt-get install -y usbmuxd libimobiledevice-utils
   curl -fL "https://github.com/xtool-org/xtool/releases/latest/download/xtool-$(uname -m).AppImage" -o xtool
   chmod +x xtool
   sudo mv xtool /usr/local/bin/
   ```
2. Cài Swift toolchain trong WSL (theo hướng dẫn tại https://xtool.sh).
3. Tải file `Xcode.xip` từ https://developer.apple.com/download/all/ rồi cấu hình:
   ```bash
   xtool setup
   ```
   *(Đăng nhập Apple ID và trỏ tới file `Xcode.xip`. App ký bằng Apple ID miễn phí cần ký lại sau mỗi 7 ngày.)*

### Bước C — Cài `iOSApp` lên iPhone
1. Cắm iPhone vào PC qua USB, bấm **Trust**, bật **Settings > Privacy & Security > Developer Mode**.
2. Trong PowerShell (Admin) trên Windows:
   ```powershell
   usbipd list
   usbipd bind --busid <BUSID>
   usbipd attach --wsl --busid <BUSID>
   ```
3. Trong Ubuntu (WSL):
   ```bash
   cd "/mnt/c/Users/icefr/OneDrive/Desktop/remote control/iOSApp"
   xtool dev
   ```
4. Lần đầu mở app trên iPhone, vào **Settings > General > VPN & Device Management** để bấm **Trust** profile.

---

## 3. Giao thức WebSocket (`/ws`)

Client gửi JSON text message:

| `type` | Tham số | Mô tả |
| :--- | :--- | :--- |
| `auth` | `pin` | Xác thực bằng mã PIN 6 số |
| `mouse_move` | `dx`, `dy` | Di chuyển chuột tương đối (Trackpad) |
| `mouse_abs` | `x`, `y` (`0..1`) | Di chuyển chuột theo tọa độ màn hình |
| `mouse_click` | `button` (`left`/`right`/`middle`), `action` (`click`/`down`/`up`/`double`) | Click / kéo thả chuột |
| `mouse_scroll` | `dx`, `dy` | Cuộn chuột |
| `text` | `text` | Gõ chuỗi Unicode (hỗ trợ tiếng Việt) |
| `key` | `key`, `mods` (`["ctrl","alt","shift","win"]`) | Gửi phím đặc biệt hoặc tổ hợp phím |
| `screen_start` | `fps`, `maxWidth`, `quality` | Bắt đầu nhận frame JPEG binary |
| `screen_stop` | — | Dừng nhận màn hình |
| `system` | `action` (`lock`/`sleep`/`restart`/`shutdown`) | Điều khiển nguồn hệ thống |

Server trả về JSON (`auth_ok`, `auth_error`, `pong`, `error`) và các binary message chứa trực tiếp dữ liệu ảnh JPEG của màn hình PC.
