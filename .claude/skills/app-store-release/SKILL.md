---
name: app-store-release
description: 出一版 TestFlight / App Store build 的完整流程＋已踩過的坑——Release archive → 驗 archive 產物 → Validate App → Distribute/Upload → ASC Processing → TestFlight 內部測試 → Release 實機 smoke。Trigger：「archive」「出一版 TestFlight」「上傳 App Store」「Validate App」「Distribute App」「ITMS-90023/90478」「容器紅字」「PLA Update available」「Upload Symbols Failed」「沒收到處理完成信」「上架」。涉及 ios/TrainingLog.xcodeproj/project.pbxproj、app.json、ios/TrainingLog/Images.xcassets/AppIcon.appiconset、ios/TrainingLog/TrainingLog.entitlements、docs/testflight/*.md。
---

# 出一版 TestFlight / App Store build

實證：2026-08-22 專案**第一次** Release archive → validate（第 1 輪被 90023 擋、第 2 輪過）→ upload → TestFlight 裝機 → Release 實機 smoke 抓到 3 個 bug。以下每一條坑都是當天真的踩到的。

> 姊妹 skill：`testflight-changelog`（What to Test 文案）、`xcodebuild-watchos-realdevice-install`（dev build 裝機 + CFBundleVersion auto-bump）、`device-restore-smoke`（還原實機驗）。逐指令 runbook：`docs/testflight/first-archive-runbook-2026-07-07.md`。

## 分工：這些只有使用者能做，agent 絕不代做

登入 App Store Connect / developer.apple.com、輸入 Apple ID / 2FA、**接受任何協議（含 PLA）**、Xcode 內點選單與勾選項（Xcode 是受保護 App，自動化只能 `open` 帶到前景）、**Upload / Submit for Review**。Agent 負責：gate、讀 log 判根因、改 code/pbxproj、從磁碟驗 archive 產物、備素材。

## 0. Pre-flight gate（archive 前，在要出的那個 commit 上）

```bash
cd /Users/hao800922/code/TrainingLog
git status --short            # 必須乾淨；archive 用的是工作樹，不是 commit
npx tsc --noEmit && npm test
cd ios
# Watch Debug（WatchPreview gate）
xcodebuild -scheme WatchPreview -project TrainingLog.xcodeproj -configuration Debug \
  -sdk watchsimulator -destination 'generic/platform=watchOS Simulator' CODE_SIGNING_ALLOWED=NO build
# ⭐ Watch Release（-O）——Debug 綠不代表 Release 綠，見坑 A
xcodebuild -project TrainingLog.xcodeproj -target "TrainingLog Watch Watch App" \
  -configuration Release -sdk watchos CODE_SIGNING_ALLOWED=NO build
```
Watch Release 單 target build 約 1 分鐘，**用它當 Release 問題的迭代迴圈**，別用 10–30 分鐘的 archive 或半小時起跳的 TestFlight 迴圈。（`-derivedDataPath` 只能搭 `-scheme`；macOS 沒有 `timeout` 指令。）

## 1. Archive（使用者在 Xcode 操作）

1. `open ios/TrainingLog.xcworkspace`（改過 pbxproj 要**先 quit Xcode 再開**，否則吃舊設定：`osascript -e 'tell application "Xcode" to quit'`）。
2. TARGETS ▸ TrainingLog ▸ Signing & Capabilities：Team 正確、Automatically manage signing、**無紅字**；往下捲到 iCloud，容器 `iCloud.com.lisonchang.TrainingLog` 必須是**白字**（見坑 B）。
3. 頂端 destination = **Any iOS Device (arm64)**（選模擬器時 Archive 是灰的）。
4. **螢幕最頂端**系統選單列（不在 Xcode 視窗內）▸ Product ▸ Archive。
5. 跳「Xcode Cloud can automate…」→ **Remind Me Later**（那是付費雲端 CI，不是我們要的）。

## 2. 從磁碟驗 archive 產物（agent 做，不用使用者操作）

```bash
A=$(ls -dt ~/Library/Developer/Xcode/Archives/*/*.xcarchive | head -1)
APP="$A/Products/Applications/TrainingLog.app"; W="$APP/Watch/TrainingLog Watch Watch App.app"
/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Info.plist"   # 時間戳、非 1（ITMS-90478）
/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$W/Info.plist"
/usr/libexec/PlistBuddy -c 'Print :UIDeviceFamily' "$APP/Info.plist"    # 目前應為 [1]（iPhone-only）
/usr/libexec/PlistBuddy -c 'Print :NSHealthShareUsageDescription' "$W/Info.plist"
ls "$APP/PrivacyInfo.xcprivacy" "$W/PrivacyInfo.xcprivacy"
codesign -d --entitlements :- "$APP" | grep -aE "icloud-services|healthkit"
```
`get-task-allow=true` 在 archive 階段**正常**（Development 簽）；Distribute 時 Xcode 用 Distribution 重簽並移除。

## 3. Validate App（Organizer 右側）

- **第一次** validate 會跳「Xcode 將建立 App 紀錄」：**Name 會鎖定名稱**、**SKU 建立後不可改**、**Primary Language 事後極難改** → 按 Next 前先問使用者。現況：Name=`TrainingLog`、SKU=`com.lisonchang.TrainingLog`、Primary Language=Chinese (Traditional)（已建立，之後不會再問）。
- Signing 選 Automatically manage signing。
- 結果：`Validation completed with warnings` + archive 列綠勾＝**過了**；只剩坑 D 的黃字可無視。

## 4. Distribute App ▸ App Store Connect ▸ Upload（使用者按）

上傳 ≠ 送審。上傳後 ASC「Processing」10 分鐘～1 小時。

## 5. 上傳後

- **處理完成信常常不會來**（通知偏好/垃圾匣）——**直接看** ASC ▸ App ▸ TestFlight ▸ iOS 建置版本，狀態「**準備提交**」＝處理完成。
- 內部測試：TestFlight ▸ 內部測試 ⊕ 建群組 → 加自己 → 加 build；iPhone 裝 TestFlight App 安裝。Watch app 會自動一起裝。
- ⚠️ **裝 TestFlight 前先叫使用者關「自動備份」＋匯出 JSON**（坑 E）。

## 6. Release 實機 smoke（TestFlight build 是這個 build 第一次被執行）

Release 與 dev build 差很多：Hermes bytecode 打包、Swift `-O`、`__DEV__=false`、不依賴 Metro。必驗：冷啟、舊資料完整（migration 跑在真資料上）、Watch 握手拿模板 + 動作歷史（`WCReplyOnce` 路徑）、HK 寫入/讀取、iCloud 備份→還原。**抓到 bug 後的迭代改用 dev build**（`xcodebuild … -configuration Debug -destination 'generic/platform=iOS' -derivedDataPath build/devbuild build` + `devicectl device install app`），修好再出下一版 TestFlight 做 Release 覆驗。

---

## 坑（全部 2026-08-22/23 實際踩到）

### A. Swift 編譯器只在 Release crash
Archive `Build Failed`，log 裡是 `swift-frontend` SIGSEGV、`While running pass … "EarlyPerfInliner" on SILFunction …WCReplyOnce…fD`（泛型 `@MainActor private final class` 的合成 deinit）。Debug `-Onone` 不跑該 pass → WatchPreview gate 一直綠。修＝該 class 加**明確空 `deinit {}`**（零語意變更、保留 `-O`）＋ DO-NOT-DELETE 註解。已排除：`-Osize` ❌、`SWIFT_COMPILATION_MODE=singlefile` ❌、`-Onone` ✅但整個 Watch app 失去優化（不採）。
讀錯誤：`gunzip -c <DerivedData>/Logs/Build/*.xcactivitylog | strings | grep -aE "While running pass|on SILFunction|\.swift:[0-9]+:[0-9]+: error"`（純 `grep error:` 會空手，crash 不是 compile error）。

### B. iCloud 容器紅字 ＝ 多半是 PLA 協議沒同意
點 iCloud 區塊的 ↻ refresh → `Unable to process request - PLA Update available`。Apple 更新 Program License Agreement 後，**帳號持有人**到 developer.apple.com/account 接受前，所有 Portal 操作（註冊容器、簽章、上傳）都會被擋。接受後回 Xcode ↻ → 容器轉白。**不要**把 iCloud 能力開關切關→開（會改寫已提交的 entitlements 檔）。

### C. ITMS-90023「缺 iPad 152×152 圖示」
不是缺宣告——asset catalog 有 `ipad 76x76 @2x`，但 **Expo prebuild 把 `App-Icon-76x76@2x~ipad.png` 產成 76×76**（其餘尺寸都對）。用 `sips -g pixelWidth -g pixelHeight` 逐張驗。當時拍板 **1.0 iPhone-only**：host target `TARGETED_DEVICE_FAMILY = "1,2"→1`（Debug+Release 兩處；**Watch 的 `= 4` 不動**）+ `app.json supportsTablet: false`（保持 prebuild 一致）。理由：從沒設計/測過 iPad 版面，宣告 iPad 就要 iPad 截圖（含 13"）且 Apple 會在 iPad 上審。**未來要開 iPad：先把那張圖重產成 152×152。**

### D. `Upload Symbols Failed` ×3 ＝ 無害
React.framework / ReactNativeDependencies.framework / hermes.framework 沒 dSYM——RN/Expo 預編 binary framework 本來就不附。只影響該 framework 的 crash 符號化，不擋上傳/審核。每次都會出現，別再查。

### E. TestFlight 裝機會接手 dev build 的資料容器 ＋ 自動備份輪替
同 bundle id → TestFlight 版接手（或空的）容器；RestoreGate 跳「全新開始」後，**自動備份預設開著**，空 DB 連寫兩份就被 `BACKUP_KEEP_COUNT = 2` 把舊備份輪替刪光（2026-08-23 真的發生，Mac 端 Spotlight/Trash 都救不回）。**裝前先關自動備份＋匯出。**

### F. 裝置操作
`devicectl list devices` iPhone `unavailable` → 解鎖＋開個人熱點（最好接線）。`devicectl device install` 報 `kAMDMobileImageMounterDeviceLocked` → iPhone 解鎖才能掛 DDI；無線掛 DDI 第一次常卡、重跑常會過。`No provider was found` 那行是無害 warning。

## ASC 送審前剩的欄位
素材都在 `docs/testflight/`：`app-store-metadata-2026-07-07.md`（en keywords 用 98 字版）、`screenshot-shotlist-2026-07-07.md`、`app-privacy-answers-2026-07-07.md`（全「不收集」）、`app-review-notes-2026-07-07.md`。隱私政策 URL＝`https://lisonchang80.github.io/TrainingLog/`（orphan `gh-pages` 分支、只含一頁 index.html；改內容改那個分支再推，網址不變）。另：貿易商狀態（DSA，不填＝歐盟不上架）、年齡分級社群媒體題（無社群功能→全否、4+）。
