# Polar Verity Sense · 176 Hz PPG 錄製器

用一支手機（Android 或 iOS）向 **Polar Verity Sense** 要求 **176 Hz、4 通道、22-bit** 的
PPG 原始訊號，並即時寫成 **CSV** 存在手機裡；可同時串流錄製 **52 Hz 三軸 ACC**
（另存 `ACC_*_52Hz.csv`，欄位與 PC 版完全相同）。

一套 Flutter 程式碼同時支援 Android 與 iOS，BLE 部分使用 Polar 官方的
[Polar BLE SDK](https://github.com/polarofficial/polar-ble-sdk)（透過 Flutter 外掛
[`polar`](https://pub.dev/packages/polar)）。

```
Verity Sense ──BLE(PMD/PPG 176 Hz)──▶ 手機 App ──串流寫檔──▶ CSV + meta.json
```

---

## 1. 先搞清楚這件事（很重要）

| 項目 | 說明 |
| --- | --- |
| 176 Hz 只在 **線上串流 + SDK mode** 提供 | Verity Sense 的 PPG 線上串流支援 `28 / 44 / 55 / 135 / 176 Hz`；**離線錄影（存在裝置內）最高只有 55 Hz**。 |
| SDK mode 從韌體 **1.1.5** 起支援 | 176 Hz 是 SDK mode 下的線上串流選項。**建議更新到 ≥ 2.1.0**：官方在 2.1.0 修正了「非 SDK mode 下 `requestStreamSettings()` 把 55 Hz 回報成 135 Hz」的問題；SDK mode 下讀值正確。 |
| 4 通道 | 資料型別是 `ppg3_ambient1`：`ppg0 / ppg1 / ppg2` 是 PPG，`ambient` 是環境光。 |
| SDK mode 會關掉內建演算法 | SDK mode 開啟後，裝置內建的心率、RR/PPI、活動與睡眠資料都會停止計算，這是 Polar 的設計。 |
| 手機需求 | BLE 5（Android 8+ / iPhone 8 以後），Verity Sense 韌體更新請用 Polar Flow App。 |

App 內已把這些前提寫在「使用前必讀」卡片，並且會**即時顯示實測取樣率**，可以立刻看出
是不是真的 176 Hz。

---

## 2. 專案結構

```
lib/
  main.dart                     App 入口（初始化前景服務通訊）
  src/
    models.dart                 檔案資訊、格式化工具
    recorder.dart               串流 CSV 寫入器（含 meta.json）
    ppg_controller.dart         BLE 連線 / SDK mode / 取樣設定 / 錄製狀態
    foreground.dart             Android 前景服務封裝（connectedDevice）
    scheduler.dart              排程狀態機（176 Hz 20 分 → 休息 20 分 → 重複）
    session_index.dart          排程索引 session_*.index.json
    screen_brightness.dart      iOS 排程時調暗螢幕（MethodChannel，其它平台 no-op）
    share.dart                  分享 / 匯出檔案
    ui/
      home_page.dart            三個分頁：錄製、排程、檔案
      record_tab.dart           掃描、連線、取樣設定、錄製、即時波形
      schedule_tab.dart         排程參數、進度、事件記錄
      files_tab.dart            CSV 列表、分享、刪除
      widgets.dart              共用 UI 元件
tools/
  analyze_ppg_csv.py            CSV 驗證工具（實測 Hz、gap、訊號統計）
```

---

## 3. 建置與執行

### 3.1 環境需求

* Flutter **3.44 或更新版本**（本專案以 3.50 / Dart 3.14 開發）
* Android：Android SDK（`compileSdk 37`、minSdk 26；Java 17）。裝 Android Studio 或只用
  command-line tools 都可以
* iOS：macOS + Xcode（iOS 15.0+，需要 Apple 開發者帳號才能裝到自己手機）
* 手機開啟藍牙，Verity Sense 先以 Polar Flow 更新到最新韌體

檢查環境：

```bash
flutter doctor -v
```

### 3.2 安裝依賴

```bash
cd D:\polar176hz_sdk
flutter pub get
```

> 本專案是用 Flutter **3.50.0**（Dart 3.14）產生平台專案，Android 端為
> AGP 9.3.1 / Gradle 9.5 / Java 17。若你用較舊的 Flutter，請以
> `flutter create . --platforms=android,ios --org com.polar176hz` 重新產生
> `android/`、`ios/` 後再套用 3.3 的權限設定。

> 若你的資料夾裡還沒有 `android/` 與 `ios/`（例如你把程式碼搬到別台電腦），先執行
> `flutter create . --platforms=android,ios --org com.polar176hz` 產生平台專案，
> 再依「3.3 平台設定」補上權限。

### 3.3 平台設定

#### Android（`android/app/src/main/AndroidManifest.xml`）

```xml
<uses-permission android:name="android.permission.BLUETOOTH_SCAN"
    android:usesPermissionFlags="neverForLocation" />
<uses-permission android:name="android.permission.BLUETOOTH_CONNECT" />
<uses-permission android:name="android.permission.ACCESS_FINE_LOCATION"
    android:maxSdkVersion="30" />
<uses-permission android:name="android.permission.ACCESS_COARSE_LOCATION"
    android:maxSdkVersion="30" />
<uses-permission android:name="android.permission.WAKE_LOCK" />
<!-- 排程錄製用的前景服務（Android 14+ 需要指定 connectedDevice） -->
<uses-permission android:name="android.permission.FOREGROUND_SERVICE" />
<uses-permission
    android:name="android.permission.FOREGROUND_SERVICE_CONNECTED_DEVICE" />
<uses-permission android:name="android.permission.POST_NOTIFICATIONS" />
```

並在 `<application>` 內宣告：

```xml
<service
    android:name="com.pravera.flutter_foreground_task.service.ForegroundService"
    android:foregroundServiceType="connectedDevice"
    android:exported="false" />
```

> 用 `connectedDevice` 而不是 `dataSync`：後者在 Android 15+ 每 24 小時只能跑 6 小時，
> 無法滿足 24 小時排程。
> `MainActivity.kt` 另有 `FlutterEngineCache`，讓使用者離開 App 時 Dart isolate 仍存活。

`android/app/build.gradle.kts` 內確認 `compileSdk = 37`、`minSdk = 26`
（Polar BLE SDK 6.16.x 的 AAR 宣告 minSdk 26，低於此值會 manifest merge 失敗）。

#### iOS（`ios/Runner/Info.plist`）

```xml
<key>NSBluetoothAlwaysUsageDescription</key>
<string>需要藍牙來連線 Polar Verity Sense 並接收 PPG 資料</string>
<key>NSBluetoothPeripheralUsageDescription</key>
<string>需要藍牙來連線 Polar Verity Sense 並接收 PPG 資料</string>
<key>UIBackgroundModes</key>
<array>
  <string>bluetooth-central</string>
</array>
<key>UIFileSharingEnabled</key>
<true/>
<key>LSSupportsOpeningDocumentsInPlace</key>
<true/>
```

Flutter 3.50 的 iOS 模板預設使用 **Swift Package Manager**，本專案因此沒有 `Podfile`。
Xcode 專案的 Deployment Target 已經是 15.0；若你改用 `flutter create` 重新產生平台專案
且走 CocoaPods，才需要把 `ios/Podfile` 第一行設為 `platform :ios, '15.0'`。

### 3.4 跑起來

```bash
flutter devices
flutter run -d <device-id>          # 開發
flutter run --release -d <device-id>  # 長時間錄製建議用 release
```

Android 第一次連線會跳出「附近的裝置」權限，選允許。

### 3.5 打包 APK（本機已驗證）

```bash
flutter build apk --release
```

產出：

```
build\app\outputs\flutter-apk\app-release.apk     # 通用 APK（arm64-v8a / armeabi-v7a / x86_64）
build\app\outputs\flutter-apk\app-debug.apk
```

本機已建置完成，另外複製了一份到專案的 `dist\`：

```
dist\176Hz-PPG-release.apk   約 50 MB   ← 平日安裝用這個（含排程功能）
dist\176Hz-PPG-debug.apk     約 212 MB  ← 需要看 log / 除錯時用
```

* 目前 release APK 用 **debug keystore** 簽章（模板預設），可以直接 sideload 安裝，
  但無法上架 Google Play。要上架請在 `android/app/build.gradle.kts` 換成自己的
  `signingConfigs`。
* 安裝：`adb install -r build\app\outputs\flutter-apk\app-release.apk`，或把 APK 傳到手機點開安裝。
* 若 `flutter build apk` 出現 `Could not close incremental caches`（Windows 上部分外掛的
  Kotlin 增量編譯問題），本專案已在 `android/gradle.properties` 設 `kotlin.incremental=false`。
* iOS 需在 macOS 上執行 `flutter build ios --release --no-codesign`，Windows 無法編譯 iOS。

### 3.6 用 GitHub Actions 驗證 iOS 編譯

本專案附了 `.github/workflows/ios-build.yml`：push 到 GitHub 時會在 macOS runner 上執行
`flutter analyze`、`flutter test` 與 `flutter build ios --release --no-codesign`，
並上傳 `Runner.app`（未簽章，僅證明可編譯）。

首次使用：

```bash
git init
git add .
git commit -m "Initial import"
git remote add origin <你的 GitHub repo URL>
git push -u origin main
```

到 repo 的 **Actions** 分頁即可看到結果；也可以用 `workflow_dispatch` 手動觸發。
根目錄的 `.gitignore` 已排除 `build/`、`dist/`、`ios/Flutter/ephemeral/`，不會把 260 MB 的
APK 傳上去。要在真機安裝仍需簽章（Xcode 用個人 Apple ID，或另外接 signing certificate）。

---

## 4. 操作步驟

### 4.1 手動錄製

1. 戴上 Verity Sense 並開機（LED 亮起）。
2. 打開 App →「掃描 Polar 裝置」→ 點裝置右邊的「連線」。
3. 連線後 App 會自動：
   * 讀取韌體 / 電量，
   * **檢查並啟用 SDK mode**（首次可能要多等 1~2 秒），
   * 讀取 PPG 可用取樣率。
4. 在「取樣設定」確認 **176 Hz** 反白被選取。
   * 若沒有 176 Hz，卡片會顯示目前可用值（通常是 55/135）與原因提示。
   * 「同時錄製 ACC」預設開啟：52 Hz 三軸，另存 `ACC_*.csv`；不需要可關閉。
5. 按「開始錄製 176 Hz」。
   * 上方會出現 REC、即時波形、樣本數（PPG 與 ACC 分開計）、實測 Hz。
   * 實測 Hz 應該在 **176 ± 2** 左右。
6. 按「停止並儲存 CSV」。
7. 停止後的「已儲存」卡片上有「下載 / 分享」按鈕，**一次匯出整組檔案**
   （PPG CSV + meta.json，有開 ACC 時再加 ACC CSV + meta.json）；
   用系統分享面板可存到雲端、Email、AirDrop 或手機的「檔案」App。
8. 「檔案」分頁 → 點檔案也可隨時分檔分享 / 匯出。

> **背景執行**：Android 手動錄製與排程都跑在前景服務上
> （`connectedDevice` + partial wake lock）——按「開始」後**可以離開 App、
> 可以關閉螢幕**，錄製照常進行並寫入 CSV；通知列會顯示「176Hz PPG 錄製中」。
> 建議在「排程」頁關閉電池最佳化，避免長時間背景錄製被系統凍結。
> iOS 沒有前景服務：手動錄製靠 wakelock 保持螢幕亮著 + `bluetooth-central`
> 背景模式，切去別的 App 通常可繼續，但 iOS 仍可能隨時掛起 App，
> 長時間收錄請用排程模式（心跳保活）。

### 4.2 排程錄製（176 Hz 收 20 分 → 休息 20 分 → 重複）

1. 先在「錄製」分頁連線（App 會自動開 SDK mode、選 176 Hz）。
2. 切到「排程」分頁，設定取樣率 / 收取分鐘 / 休息分鐘 / 總時長。
   * 預設 `176 Hz / 收 20 分 / 休 20 分 / 24 時`
     = **36 段高頻（合計 12 小時取樣）≈ 470 MB**。
3. 按「開始排程錄製」。

**Android**

* 首次會要求通知權限，請允許；若顯示電池最佳化警告，按卡片內按鈕加入白名單。
* 常駐通知顯示「第 n/36 段 · 錄製中 · 本段剩 mm:ss · 總剩 hh:mm:ss」。
  **螢幕可關、App 可切背景或按返回鍵**。
* 休息時段**不開串流**，最省感測器電。前景服務
  （`foregroundServiceType="connectedDevice"`）+ CPU wake lock，
  不受 Android 15 的 `dataSync` 6 小時限制。

**iOS**

* 按開始會先跳出確認對話框。休息時段會開 **28 Hz 心跳（不寫檔）**，
  讓 CoreBluetooth 持續有資料，因此 iPhone 可以鎖屏、可以切到別的 App，
  仍會自動開始下一段。
* 心跳可在排程設定頁關閉；關掉後 iOS 在休息段可能被掛起，請保持 App 前景。
* 「保持螢幕亮著並調暗」是雙保險：持有 wakelock 並把亮度降到 0.02；
  離開 App 或排程結束會自動還原亮度。
* **請勿從多工列滑掉 App**（iOS 無法避免）。沒有常駐通知，進度只能開 App 看。
  建議插電，並可搭配「設定 → 輔助使用 → 引導使用模式」避免誤觸。
* 第一次先跑短程（`收 5 分 / 休 5 分 / 總 2 時`）確認心跳真的讓排程不中斷。

**兩平台共用**

* 到達總時長會自動停止、寫完索引並中斷藍牙連線。
* 想提前結束，按「停止並結束排程」；目前段落的檔案會先被正確關閉。

### 4.3 連線狀態燈號與斷線推播

* AppBar 右上常駐**狀態燈號**：綠＝連線中、橙＝連線/掃描中、紅＝已斷線、灰＝未連線。
* 感測器**意外斷線**（非手動中斷）時，App 會發出系統推播「⚠️ Polar 已斷線」；
  重新連上後再推播「Polar 已重新連線」。App 在背景時同樣收得到（需允許通知權限；
  開始排程時 App 會先要求權限）。
* 手動按「中斷連線」不會發推播。

### 4.4 超出收訊範圍的自動處理

* 錄製中若帶著感測器離開手機範圍（藍牙斷線，或 4 秒收不到任何資料），
  App 會**自動結束這個階段**：關閉並存好已收到的 PPG / ACC CSV，
  推播斷線警示，並在「錄製」頁最上方顯示紅色橫幅：
  「⚠️ 上一階段已結束（…）。檔案已存檔。請重新掃描、配對後，再按「開始」。」
* 回到收訊範圍後照橫幅操作即可；每離開／回來一次就是一個獨立檔案段落。
  按掃描、重新連線或開始新錄製時，橫幅會自動消失。

輸出：每段一支 `PPG_<sessionId>_<rate>Hz_segNN.csv` + 同名 `*.meta.json`，
收取段另存配對的 `ACC_<sessionId>_52Hz_segNN.csv`（開啟 ACC 時），
以及 `session_<sessionId>.index.json`（記錄每段的起訖時間、樣本數、實測 Hz、
電量、心跳狀態與成功/失敗）。失敗的段落會記在索引裡，**不會補錄**。

> iOS 心跳只有 28 Hz 且**不進 CSV**，所以檔案內容與資料量不受影響。
> 代價是感測器在休息段也耗電：24 小時 = 12 h @176 Hz + 12 h @28 Hz，
> 若電量撐不住，把「收 20 分」改短即可，不必改程式。

---

## 5. 檔案格式

### 5.1 CSV

位置：App 文件資料夾下的 `polar_ppg/`

```
序號,裝置時間(UTC),手機收到時間(UTC),ppg0,ppg1,ppg2,ambient,status
1,2026-11-17T06:12:03.482914Z,2026-11-17T06:12:03.486120Z,123456,120001,118002,4302,
2,2026-11-17T06:12:03.488598Z,2026-11-17T06:12:03.486120Z,123560,120080,118090,4300,
...
```

* `device_time_utc`：感測器時鐘（微秒精度，已換算成 UTC）。**計算取樣率請用這個欄位。**
* `phone_time_utc`：手機收到該 BLE 封包的時刻（同一個封包內的樣本相同）。
* `status`：Polar 提供的有效位元，`1` 代表有效；多個值以 `|` 分隔，沒有提供時留空。
* 176 Hz × 4 通道 ≈ 每秒 704 個數值，CSV 約 **10–12 KB/s**，10 分鐘約 6–7 MB。

#### ACC CSV（開啟「同時錄製 ACC」時）

檔名與 PPG 檔成對，只把 `PPG_` 前綴換成 `ACC_`、取樣率後綴換成實際 ACC 速率：

```
ACC_20261217_143502_123_PolarSense_52Hz.csv
seq,device_time_utc,phone_time_utc,acc_x,acc_y,acc_z
1,2026-11-17T06:12:03.482914Z,2026-11-17T06:12:03.486120Z,941,-163,-112
```

* 三軸單位 **mG**（含重力），設定 52 Hz / 16-bit / ±8 G；與 PC 版 `ACC_*_52Hz.csv` 同格式。
* `device_time_utc` 同樣來自感測器時鐘，可與 PPG CSV 直接對齊（同一顆感測器時鐘）。
* ACC 有自己的 `.meta.json`（`data_type: acc`）；PPG 的 meta 內也有 `acc` 區塊記錄
  配對檔名、列數與實測速率。
* 排程錄製時 ACC 只在 176 Hz 收取段錄製；休息段不開任何串流（Android）。
* 若裝置未回報 ACC 設定，會自動只錄 PPG，並在事件記錄說明。

### 5.2 `*.meta.json`

同名的 sidecar，記錄裝置 ID、名稱、韌體、要求的取樣率、實際通道數、開始/結束時間、
總列數、實際平均取樣率；排程錄製另外有 `session_id`、`segment`、`mode` 欄位。
分析時建議一起保留。

排程的另一個檔案 `session_<sessionId>.index.json` 則是整場排程的索引，格式例如：

```json
{
  "session_id": "20261209_141203_123_8C1D2A",
  "schedule": { "high_hz": 176, "high_s": 1200, "off_s": 1200,
                "total_s": 86400, "off_mode": "none",
                "rest_keep_alive_hz": 28 },
  "status": "completed",
  "segments": [
    { "n": 1, "mode": "high", "rate_hz": 176, "rows": 211200,
      "effective_rate_hz": 176.01, "battery_pct": 87, "status": "ok",
      "keep_alive_hz": null, "keep_alive_samples": null },
    { "n": 2, "mode": "off", "rate_hz": null, "status": "idle",
      "keep_alive_hz": 28, "keep_alive_samples": 33600 }
  ]
}
```

---

## 6. 驗證真的收到 176 Hz

App 內的「實測」欄位是**用裝置時間戳算的**，不是用封包數量估算，所以可以直接看出
裝置是不是真的以 176 Hz 取樣。

另外附一個純標準函式庫的驗證腳本：

```bash
python tools/analyze_ppg_csv.py "C:\path\to\PPG_20261117_141203_VeritySense_176Hz.csv"
```

輸出範例：

```
Rows (samples)  : 105,612
Duration        : 600.012 s
Device-clock rate : 176.002 Hz
Phone packet rate : 19.98 packets/s  (8.8 samples/packet)
Sample interval   : median 5.682 ms  (expected 5.682 ms)  max 11.421 ms
Gaps > 2.5x median: 1
Duplicates / out-of-order: 0 / 0
Result: device rate 176.002 Hz (172.5..179.5 Hz expected) -> PASS
```

> `phone_time_utc` 是「封包」到達時間，同一個 BLE 封包內的樣本共用同一個值，
> 所以腳本改印「封包率 / 每包樣本數」，不要拿它算取樣率。**取樣率請看 device-clock rate。**

如果顯示 **55 Hz**，代表 SDK mode 沒開或韌體太舊，而不是程式寫錯。

---

## 7. 疑難排解

| 症狀 | 原因 / 處理 |
| --- | --- |
| 只看到 55 Hz 或 135 Hz | ① SDK mode 沒開 → 在 App 內按「啟用 SDK mode」；② 韌體建議 ≥2.1.0（舊韌體在非 SDK mode 會把 55 Hz 回報成 135 Hz）→ 用 Polar Flow 更新。 |
| 掃不到裝置 | Verity Sense 被 Polar Flow 佔用連線時會掃不到，先關閉 Polar Flow；確認裝置有電、LED 有亮、距離 < 1 m。 |
| 連線後馬上斷線 | 其他 App 或系統藍牙設定仍連著裝置，先「忘記此裝置」再重試；也確認手機沒有連其他 Polar 感測器。 |
| 開始錄製就報錯 `ERROR_INVALID_STATE` | 裝置正在內部錄影 / 游泳模式，或已有其他串流。長按電源鍵重開機再試。 |
| 錄到的 `device_time` 不連續 | 藍牙封包遺失。`analyze_ppg_csv.py` 會列出 gap 數量；縮短距離、避免 2.4 GHz 壅塞、關閉手機省電模式。 |
| 檔案在 Android 找不到 | 檔案在 App 私有文件夾，請用「檔案」分頁的分享功能匯出；或開啟 USB 偵錯用 `adb shell run-as` 取出。 |
| 建置錯誤 `minSdkVersion 24 cannot be smaller than version 26` | Polar BLE SDK 6.16.1 的 AAR 要求 minSdk 26；`android/app/build.gradle.kts` 已設 `minSdk = 26`。 |
| 建置錯誤 `permission_handler_android compiles against Android SDK 37` | 需要 `compileSdk = 37`（本專案已設），並安裝 `platforms;android-37.0` 以上。 |
| 建置錯誤 `Could not close incremental caches` | Windows 上外掛模組的 Kotlin 增量編譯問題；`android/gradle.properties` 已設 `kotlin.incremental=false`。 |
| iOS 休息段後沒有自動開始下一段 | 28 Hz 心跳未啟動或 BLE 連線已斷（感測器沒電 / 超出範圍）。事件記錄會說明原因；回到 App 會依實際時間接上，失敗段不補錄。 |
| iOS 排程到一半停住 | App 被從多工列滑掉（等同 force quit，iOS 無法避免），或通知權限被關掉。重新啟動排程即可。 |
| iOS 手機亮度被改到很暗 | 排程用了「保持螢幕亮著並調暗」。離開 App / 排程結束會自動還原；若 App 異常終止，重新開啟 App 或到控制中心調回即可。 |

---

## 8. 已知限制

* **排程失敗不補錄**：斷線導致某段失敗時，只會寫入索引，下一循環照常進行。
* **手機重開機後排程不會自動恢復**：需重新啟動排程（外掛支援 boot 重啟，但重開機後
  BLE 連線也已消失，因此未開啟此功能）。
* **iOS 排程靠 28 Hz 心跳維持背景執行**：不是前景服務。若心跳失敗、測不到 BLE 事件，
  或 App 被 force quit，排程會停住；iOS 也沒有常駐通知可看進度。
* **iOS 心跳多耗感測器電**：24 h 排程中休息段也有 28 Hz 串流（只是不寫檔）。
  若感測器先沒電，後續段落只會記錄失敗，不會補錄。
* 未包含裝置端離線錄影（最高 55 Hz），因為需求是 176 Hz。
* **ACC 會增加感測器耗電**：52 Hz 三軸的功耗低於 176 Hz PPG，但 24 小時排程中
  12 小時收取段會多開一路 ACC 串流。不需要時在「取樣設定」關閉「同時錄製 ACC」。
* SDK mode 下 HR / PPI 不可用；若要同時收心率，需要另外在非 SDK mode 錄製（僅 55 Hz）。
* 本工具是研究/測試用途，Polar Verity Sense 不是醫療器材，資料不可作為診斷依據。
