# PC 版 Polar Verity Sense 原始 PPG 錄製（M1：單次錄製）

用電腦直接透過 BLE 向 Verity Sense 要求 **176 Hz / 4 通道 / 22-bit** 的 PPG 串流，
寫成跟 Android / iOS App **完全相同格式**的 CSV。

Polar 官方 SDK 只有 Android / iOS，但 Verity Sense 的原始資料走公開的
**Polar Measurement Data（PMD）** BLE 協定；本工具用 `bleak` 直接實作這套協定，
不需要官方 SDK、不需要配對、不需要 Mac。

> ⚠️ **2026-12-16 之前用 PC 版錄的 CSV，時間軸正確但數值無效。**
> 舊版把壓縮 delta 的位元順序讀成 MSB-first（正確是 LSB-first），
> 波形會出現「每到封包邊界就跳一下」的鋸齒。請用本版重新錄製；
> `tools\analyze_ppg_csv.py` 已加入封包邊界跳變檢查，會直接標示 `FAIL`。
> 手機版走官方 SDK，不受影響。

---

## 1. 安裝（Windows 11）

```powershell
# 需要 Python 3.10+（winget 或 python.org 都可以）
winget install -e --id Python.Python.3.12 --source winget

# 重新開一個 PowerShell 後：
python -m pip install -r pc\requirements.txt
```

> 若 Windows 的藍牙是關的，程式會嘗試自動打開；失敗時到
> **設定 → 藍牙與裝置 → 藍牙** 手動開。

### Windows 需要先配對

Polar 的 PMD / SDK mode GATT 特性要求 **bonded link**；Windows 的「新增裝置」
精靈通常不會列出這類 BLE 感測器，所以第一次使用請用：

```powershell
python pc\pair_windows.py --address 24:AC:AC:25:BE:EF
```

（把 address 換成你自己的；可用 `python pc\capture.py --list` 查。）

成功會印 `Pairing result: PAIRED`。若卡在 `OPERATION_ALREADY_IN_PROGRESS`，
系統管理員 PowerShell 執行：

```powershell
Restart-Service DeviceAssociationService -Force
Restart-Service bthserv -Force
```

仍不行就重開機再配對一次。

> **感測器的 BLE 位址會變**（名稱也跟著變，例如 `Polar Sense 25BEEF3C` →
> `25BF1F36`）。重開機或進入配對模式後若掃到新的名字/地址，直接對新的地址
> 配對即可；舊的配對不影響新地址。

### Windows GATT 的一個坑

配對之後，bleak 的 WinRT backend 會把 GATT session 弄壞（所有讀寫回
`0x80000013 該物件已關閉`），這是 Windows 11 + bleak 的相容問題。
本工具因此在 Windows 上**不走 bleak 的 GATT**，改用 `pc/winrt_gatt.py`
直接以配對裝置的 `DeviceInformation` id 連線（`from_id_async`），實測正常。
macOS / Linux 仍走 bleak。

### 實測結果（Verity Sense, 2026-12-16）

```
Rows (samples)  : 10,559
Channels        : ppg0, ppg1, ppg2, ambient
Device-clock rate : 175.251 Hz
Sample interval   : median 5.682 ms  (expected 5.682 ms)  max 7.021 ms
Gaps > 2.5x median: 0
Packet boundary   : |diff| median 29 in-frame vs 28 at boundaries (x0.97) -> PASS
Result: PASS

ACC rows        : 3,460  span 64.8 s  rate 53.415 Hz
ACC interval    : median 19.231 ms  max 19.231 ms  gaps 0
ACC |a| (mG)    : median 962.9  (靜止放桌上，接近 1 g；移動時可到 3,800)
```

> 175.25 Hz 而非 176.00：Polar 的 AFE 時脈本來就有漂移，手機版也是同樣
> 數量級；median interval 正好 5.682 ms（= 176 Hz），資料本身是好的。
> ACC 的 53.4 Hz 同理（標稱 52 Hz，同一顆時鐘的容差）。
>
> ACC 檔案比 PPG 長幾秒是正常的：ACC 先啟動、後停止，兩份檔案以同一個
> 感測器時鐘標記，可直接對齊。
>
> 2026-12-16 另做了一次 20 秒「同時錄」驗證（感測器重啟後）：
>
> ```
> PPG  3,580 rows  20.419 s  175.278 Hz  gaps 0  boundary x1.13 PASS
> ACC  1,320 rows  24.730 s   53.336 Hz  gaps 0  |a| 中位數 975.4 mG
> GUI selftest: rows=1,835 @175.29 Hz · acc_rows=467 @53.17 Hz
> ```

macOS / Linux 也支援（分別走 CoreBluetooth / BlueZ），指令一樣。

---

## 2. 感測器準備

1. 長按 Verity Sense 開機，LED 亮起（或在 Polar Flow 內開著）
2. **關掉手機 App / Polar Flow**，避免裝置被手機連走
3. 放在電腦 **1 公尺內**、無遮蔽
4. 資料要好看請戴在手腕或貼著皮膚（有皮膚接觸才有心跳波形）

---

## 3. 使用

### 3.1 即時監視（推薦先跑這個）

```powershell
python pc\monitor.py
```

打開一個視窗：

1. 所有設定集中在一列：`裝置`、`掃描`、`配對`、`取樣`、`視窗`、`寫 CSV`、`ACC`、`去 DC`、`開始` / `停止` / `存檔資料夾`；
   游標移到核取方塊可看完整說明。下方三塊波形（PPG、ACC、心跳品質）佔滿剩餘空間。
   **Windows 必須先配對**：按「掃描」後程式會檢查 bonding 狀態，未配對的裝置會標示 `⚠未配對`，
   且「開始」無法按下；先選該裝置再按「配對」，成功變成 `✓已配對` 後才能開始。
2. 取樣率 176 Hz；`寫 CSV` 與 `ACC` 預設都勾選
3. 按「**開始**」→ 上方出現 ppg0 / ppg1 / ppg2 / ambient 四條即時波形，
   中間是 ACC 三軸（x / y / z）與 |a| 波形，波形下方有一列即時數值：
   `ACC：x= +12  y= -34  z=+980 mG · |a|= 981.2 mG · 53.2 Hz`
4. 標題列顯示 `rows=… · 176.0 Hz · packets=… · acc=… (52.0 Hz)`（實測取樣率落在 176 ± 2）
5. `去 DC` 預設勾選：四通道的 DC 位準不同（ambient 約 -656k、PPG 約 -580k），
   不去除的話共用 Y 軸會被拉到約 95,000 寬，PPG 的微小波動就看起來像平線。
   波形上方的 `PPG DC（原始均值）` 會列出各通道原始 DC；取消勾選可看原始值。
6. `視窗` 可調 3~60 秒；`存檔資料夾` 可改輸出位置
7. 開始時會讀一次電量，按「停止」後狀態列會顯示
   `電量：開始 93% → 停止 91%（-2%）`（若感測器正在充電，數值可能上升）

按「停止」會正確關閉兩個串流並結束寫檔。若感測器不提供 ACC，狀態列會提示，
只錄 PPG（不影響其他功能）。

**超出收訊範圍的自動處理**：錄製中若帶著感測器離開電腦範圍（BLE 斷線且 2 秒
無資料，或 8 秒收不到任何資料——雙重確認，避免 Windows 藍牙瞬斷／短暫塞住
造成誤判），程式會自動結束這個階段——送出 STOP、關閉並存好已收到的 CSV，
畫面上方出現紅色橫幅：

> ⚠️ 與感測器失去連線（超出收訊範圍？）— 上一階段已結束，檔案已存檔。
> 請重新掃描、配對後，再按「開始」。

回到收訊範圍後照橫幅操作即可；每離開／回來一次就是一個獨立檔案段落。

**怎麼確認訊號是「對的」**（視窗下半部就是做這件事）：

| 檢查 | 看哪裡 | 合格標準 |
| --- | --- | --- |
| 傳輸正確 | 標題列實測 Hz | 176 ± 2；`rows` 持續增加 |
| 訊號品質 | 心跳 bpm + 「品質」 | 品質「良好」＝濾波後每 0.3~1.6 秒一個脈衝且節律穩定 |
| **生理正確** | 心跳 bpm | **跟你摸自己的脈搏比對**，±5 bpm 內即是真訊號 |
| 生理正確（動態） | 運動 30 秒後 bpm 應明顯上升；屏住呼吸 20 秒後應下降 | 有變化＝真的在量心跳 |
| 訊號弱時 | ppg0 濾波波形 | 幾乎平線＝沒貼皮膚／沒戴好；戴緊即可 |

> 進入 SDK mode 後感測器**不會輸出官方心跳**，所以畫面上的 bpm 是從
> raw PPG 自己算的（0.7–3.5 Hz 帶通 + 峰值偵測）；這正好是獨立於
> Polar 內建演算法的驗證方法。

### 3.2 指令式單次錄製

```powershell
# 掃描（列出有名字的藍牙裝置，並自動認 PMD service）
python pc\capture.py --list

# 錄 60 秒（預設 176 Hz，輸出到 pc\data\）
python pc\capture.py --duration 60

# 指定裝置 + 錄 10 分鐘
python pc\capture.py --device "Verity" --duration 600

# 不停錄，直到 Ctrl+C
python pc\capture.py --duration 0
```

參數：

| 參數 | 預設 | 說明 |
| --- | --- | --- |
| `--device` | 自動 | 名稱或 MAC 的 substring |
| `--rate` | 176 | PPG 取樣率；176 只在 SDK mode 提供 |
| `--duration` | 60 | 秒；`0` = 直到 Ctrl+C |
| `--out` | `pc/data` | 輸出資料夾 |
| `--scan-timeout` | 8 | 掃描秒數 |
| `--resolution` / `--channels` | 22 / 4 | 一般不用改 |
| `--no-acc` | 關 | 不要錄加速度 |
| `--acc-rate` | 52 | 偏好的 ACC 取樣率；52 Hz 可用時優先，否則自動退而求其次 |

ACC 的解析度 / 範圍 / 通道會自動選 **16-bit / 8 G / 3 軸**（感測器有提供時）。

執行時每秒會印：

```
   12.0s  rows=  2,112  packets=     33  device rate=176.03 Hz  acc=     624 rows (52.01 Hz)
```

**`device rate` 就是真正取樣率**，應落在 176 ± 2。

程式流程：

1. 掃描 → 連線 → 讀韌體
2. 對 PMD control point 下 `START SDK`（等同官方 SDK 開 SDK mode，LED 閃 R/G/B）
3. 讀 PPG 與 ACC 可用設定，確認 176 Hz 存在並挑選 ACC 參數
4. `START PPG`（176 Hz / 22 bit / 4 ch）→ 解碼 notify 訊框 → 寫 CSV
5. `START ACC`（52 Hz / 16 bit / 8 G / 3 ch）→ 寫另一份 ACC CSV
6. 時間到 → `STOP PPG` + `STOP ACC` + `STOP SDK` → 中斷連線 → 寫完 meta.json

---

## 4. 輸出

```
pc\data\
  PPG_20261210_120000_Polar_Verity_Sense_176Hz.csv
  PPG_20261210_120000_Polar_Verity_Sense_176Hz.meta.json
  ACC_20261210_120000_Polar_Verity_Sense_52Hz.csv
  ACC_20261210_120000_Polar_Verity_Sense_52Hz.meta.json
```

PPG CSV 欄位與手機版一致：

```csv
seq,device_time_utc,phone_time_utc,ppg0,ppg1,ppg2,ambient,status
1,2026-12-10T04:00:00.000000Z,2026-12-10T04:00:00.021000Z,-517445,-484490,-476780,-646945,
```

* `device_time_utc`：感測器時鐘；PMD 訊框只有一個時間戳（屬於最後一個樣本），
  工具會把同訊框的樣本平均攤在一個取樣間隔內。
* `phone_time_utc`：PC 收到 BLE notify 的時間；同一包的所有樣本共用。
* `status`：PMD 壓縮 PPG 訊框沒有 per-sample status，故留空（手機版在這類訊框也是空的）。

ACC CSV（與 PPG 同時錄，單位 milli-G）：

```csv
seq,device_time_utc,phone_time_utc,acc_x,acc_y,acc_z
1,2026-12-10T04:00:00.000000Z,2026-12-10T04:00:00.021000Z,12,-987,254
```

* 時間戳與 PPG 使用**同一個感測器時鐘**，兩份檔案可直接對齊。
* `meta.json` 的 `acc` 區塊記錄實際使用的取樣率 / 解析度 / 範圍 / 通道與行數。

驗證：

```powershell
python tools\analyze_ppg_csv.py "pc\data\PPG_....csv"
```

要看到 `Device-clock rate ≈ 176 Hz`、`Packet boundary ... -> PASS` 與
`Result: PASS`。若出現 `Packet boundary ... -> FAIL`，代表數值解碼有問題
（本次修正前的舊版就是如此），請重新錄製。

---

## 5. 疑難排解

| 現象 | 原因 / 處理 |
| --- | --- |
| `Bluetooth radio is not powered on` | 到 Windows 設定開藍牙，或確認未開飛航模式 |
| 掃描不到 Polar | 感測器沒電 / 沒開機 / 已被手機連走；靠近電腦再掃 |
| 列出很多 unnamed 裝置 | 正常，周圍 BLE 攻擊/ beacon；工具會用 PMD service UUID 認 Polar |
| `176 Hz is not available` | 韌體太舊（需 ≥ 1.1.5，建議 ≥ 2.1.0）或 SDK mode 沒開成功；用 Polar Flow 更新後重試 |
| 有連線但 `rows=0` | 感測器沒戴 / 沒皮膚接觸；或 PMD 訊框格式不同，把 log 回報 |
| PPG 看起來是平線 | 四通道共用 Y 軸時會被 ambient 的 DC 拉寬（已預設 `去 DC` 顯示，並列出原始 DC）；另外沒戴在手腕上時本來就幾乎沒有脈搏波動 |
| `acc` 一直是 0 rows | 先看啟動時的 `ACC settings` / `ACC stream` 訊息。若顯示 `SUCCESS` 但永遠 0 rows，通常是上一次連線中斷時感測器沒收到 `STOP ACC`，ACC 串流卡在裝置端——**把周邊關機再開機（或放上充電器一下）即可恢復**（2026-12-16 實測：重啟後立刻回到 53.3 Hz、0 gaps）；PPG 不受影響。程式已改為關窗/停止時一定先送 `STOP` 再斷線，避免再次發生 |
| 實測 Hz 明顯低於 176 | 藍牙干擾（Wi-Fi 2.4G）；關 Wi-Fi 或靠近電腦；查 analyzer 的 `Gaps` |
| analyzer 顯示 `Packet boundary ... FAIL` | 數值解碼錯誤（舊版 MSB-first bug）；更新程式後重新錄製 |
| Excel 看到兩列 `device_time_utc` 相同 | 舊版對重疊訊框只加 1 ns，但 CSV 只寫到微秒，會印成同一時間；新版已改成 1 µs。數值本身沒錯 |
| ACC 偶爾有大於 0.1 s 的空檔 | Windows BLE 短暫塞住造成 ACC 丟包；PPG 同一時段通常仍連續。可用 PPG 的 `device_time_utc` 對齊後再內插 |
| 配對後 GATT 全部讀不到（`0x80000013` / 操作被取消） | Windows 的 GATT session 卡住；重開機，再執行 `pair_windows.py --unpair-first`，或 GUI 按「配對」重新建立 bonding |
| 按「開始」沒反應 / 顯示未配對 | 先選該裝置按「配對」，狀態變成 `✓已配對` 才會啟用「開始」 |
| 錄到一半斷掉 | 筆電睡眠；`powercfg /change standby-timeout-ac 0` 並插電。若是帶著感測器走遠（超出收訊範圍），程式會自動結束本階段並存檔，畫面出現紅色橫幅提示重新掃描配對後開始 |

---

## 6. 目前範圍

✅ M1：單次錄製 / SDK mode / 176 Hz / CSV + meta
✅ M3：即時監視 GUI（`pc/monitor.py`，四通道 PPG 波形 + ACC 三軸/|a| 波形 + ACC 即時數值 + 標題列統計）
✅ ACC：與 PPG 同時串流，另存 `*_acc.csv`（52 Hz / 16-bit / 8 G / 3 軸，單位 mG）
✅ 解碼正確性：以 Polar 官方 SDK 的 PPG / ACC 測試向量做單元測試（`python -m unittest test_pmd`，於 `pc\` 目錄執行）

尚未實作（之後再說）：

* ⬜ 20 分收 / 20 分休的 PC 排程（PC 沒有 24 h 背景限制）
* ⬜ GUI 內建的錄製排程與段落索引
* ⬜ 打包成 `.exe`
* ⬜ PPG 與 ACC 的動作偽影（motion artifact）自動標記

限制：PC 是固定位置，感測器必須維持在幾公尺內；外出或睡在別的房間請用手機版。
