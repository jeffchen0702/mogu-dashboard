# MOGU 儀表板 — GitHub Pages + Supabase 試用版

跟目前 Google 版（Apps Script + 試算表）**並行試用**的版本：介面、功能、規則都一樣，
差別在網頁放在 GitHub Pages、資料放在 Supabase。試用期間正式記帳請繼續用 Google 版，
這邊的資料是複製過來的，兩邊不會自動同步，不要兩邊同時記同一筆。

檔案說明：

| 檔案 | 用途 |
|---|---|
| `index.html` | 儀表板網頁（介面跟 Google 版相同） |
| `config.js` | Supabase 連線設定，部署時填兩個值 |
| `schema.sql` | Supabase 資料表、權限（RLS）、結帳/退貨/結算等邏輯（RPC） |
| `seed.sql` | 從現有試算表複製過來的資料（商品、訂單、排單、人員、照片…） |
| `scripts/export_seed.py` | 之後想重新複製最新資料時，用它重新產生 `seed.sql` |

---

## 部署步驟（約 20 分鐘）

### 第 1 步：建立 Supabase 專案

1. 到 https://supabase.com 用 GitHub 或 Email 註冊/登入（免費）。
2. **New project**：名稱填 `mogu-dashboard`，資料庫密碼自己設一組並記下來，
   Region 選 **Northeast Asia (Tokyo)** 或 Singapore（離台灣近、速度快）。
3. 等專案建立完成（約 1–2 分鐘）。

### 第 2 步：建立資料表 + 灌入資料

1. 左邊選單 **SQL Editor** → **New query**。
2. 把 `schema.sql` 整份內容貼上，按 **Run**。看到 Success 就好。
3. 再開一個 New query，把 `seed.sql` 整份貼上，按 **Run**。
   （`seed.sql` 可以重複執行，不會重複塞資料。）
4. 左邊 **Table Editor** 點 `products`，應該看到 141 列商品；點 `staff` 有 Jessie、Emily、阿虎三列。

### 第 3 步：設定登入（Email 魔法連結）

登入方式是「寄連結到信箱，點連結登入」，不用密碼，也不會跳 Google 那種授權畫面。

1. 左邊 **Authentication → URL Configuration**：
   - **Site URL** 先填之後的 GitHub Pages 網址（第 4 步會拿到，格式
     `https://jeffchen0702.github.io/mogu-dashboard/`），還沒建 repo 的話先隨便填，之後回來改。
   - **Redirect URLs** 新增同一個網址（結尾加 `/**`，例如
     `https://jeffchen0702.github.io/mogu-dashboard/**`）。
2. **Authentication → Providers → Email** 確認是開啟的（預設開啟）。
3. 白名單在 `staff` 資料表：只有表裡 `active = true` 的 Email 登入後看得到資料，
   其他人就算收到登入連結也進不去（資料庫權限擋住）。要加攤位人員：
   在儀表板「更多 → 人員白名單」新增，或在 Table Editor 的 `staff` 直接加一列
   （role 填 `staff`；老闆填 `owner`，開發者填 `developer`，後兩者權限相同）。

### 第 4 步：把網頁放上 GitHub Pages

1. 到 https://github.com/new 建立 repo，名稱建議 `mogu-dashboard`。
   - **Public 或 Private 都可以**：免費版 GitHub Pages 用 Private repo 需要付費方案，
     所以免費的話選 **Public**。網頁程式碼公開沒關係，資料不在 repo 裡，
     `config.js` 的 anon key 本來就是設計給前端公開用的，保護靠資料庫權限。
2. 把這個資料夾的檔案上傳到 repo（網頁上 **Add file → Upload files**，
   把 `index.html`、`config.js`、`schema.sql`、`seed.sql`、`README.md`、`scripts/` 都丟上去；
   或用 git push）。
3. repo 的 **Settings → Pages**：Source 選 **Deploy from a branch**，
   Branch 選 `main`、資料夾選 `/ (root)`，按 Save。
4. 等 1–2 分鐘，網址就是 `https://jeffchen0702.github.io/mogu-dashboard/`。
   回到第 3 步把 Supabase 的 Site URL / Redirect URLs 改成這個網址（如果剛剛是先隨便填的）。

### 第 5 步：填連線設定

1. Supabase 後台 **Project Settings → API**，複製：
   - **Project URL**（像 `https://abcdefgh.supabase.co`）
   - **anon public** key（一長串字）
2. 編輯 repo 裡的 `config.js`，把兩個 `TODO_...` 換成上面兩個值，Commit。
   ⚠️ 只填 anon public，**絕對不要**填 service_role key。
3. 等 GitHub Pages 更新（約 1 分鐘），打開網址，應該看到登入畫面
   （如果看到「尚未完成設定」，代表 config.js 還沒填好或 Pages 還沒更新）。

### 第 6 步：第一次登入測試

1. 用白名單 Email（例如 jeff26899091@gmail.com）輸入，按「寄登入連結到信箱」。
2. 到信箱點連結（垃圾信件匣也看一下），回到儀表板，右上角應顯示「阿虎（開發者）」。
3. 手機上把網址「加入主畫面」，之後當 App 開。

---

## 試用檢查清單

- [ ] 三個白名單 Email 都能登入，右上角名字/類別正確（Jessie、Emily 是老闆，阿虎是開發者）
- [ ] 用白名單外的 Email 登入 → 被擋下，看不到資料
- [ ] 首頁營收、總庫存數字跟 Google 版一致（複製當下的數字）
- [ ] 銷售頁：庫存 0 的尺寸「無現貨」不可點；現貨+預購同單結帳，運費滿 1500 免運、未滿 45
- [ ] 結帳後現貨有扣庫存、預購進排單且序號接續舊的
- [ ] 兩支手機同時開：一邊結帳，另一邊畫面自動刷新（Realtime）
- [ ] 退貨一列 / 整筆作廢：庫存還原、排單取消、金額重算
- [ ] 庫存頁篩選（品項/尺寸/有庫存/無庫存）、入庫/盤點、編輯商品、上傳照片
- [ ] 支出新增/編輯/刪除；結算試算數字正確（帽子每頂 180 先給 Jessie，其餘平分，支出平分）
- [ ] 攤位人員（staff）看不到分帳頁、不能改商品售價

## 免費版注意事項

- **Supabase 免費專案閒置約 1 週會自動暫停**：暫停後儀表板會連不上，
  到 Supabase 後台按 **Restore** 喚醒即可（資料不會消失，喚醒約幾分鐘）。
  擺攤前一天記得開一次確認還活著；正式改用這版後若常被暫停，再考慮升級 Pro（約 US$25/月）。
- 免費額度：資料庫 500MB、每月流量 5GB，以 MOGU 的量綽綽有餘（照片是壓縮小圖）。
- 登入信件由 Supabase 免費寄送，有每小時寄信上限；三四個人用沒問題，
  若收不到信先等幾分鐘再寄，或檢查垃圾信件匣。
- GitHub Pages 免費、無流量問題；repo 若改 Private，Pages 需要付費方案。

## 之後要更新資料 / 程式

- **重新複製 Google 版最新資料**：在有試算表連接器的環境跑
  `python3 scripts/export_seed.py` 重新產生 `seed.sql`，再到 SQL Editor 執行。
  注意：`on conflict do nothing` 只補新列，**不會覆蓋** Supabase 裡已存在的列；
  若試用版已經改過庫存想整批重置，先在 SQL Editor 清空資料表再跑 seed（找開發者處理）。
- **改介面/功能**：改 `index.html` 後 push 到 GitHub，Pages 自動更新，網址不變。
- **改資料庫邏輯**：改 `schema.sql` 對應段落，在 SQL Editor 執行該段（函式可重複覆蓋）。

## 跟 Google 版的差異

- 登入：Email 連結登入，沒有 Google 授權畫面；白名單一樣在 `staff` 表。
- 速度：操作幾乎即時（Google 版每次約 1–3 秒）；多人同時操作會自動同步畫面。
- 防賣超：結帳在資料庫交易內鎖列檢查庫存，兩人同時買最後一件只有一人成功。
- 資料檢視：後台是 Supabase Table Editor，不像試算表那麼直觀；
  匯出 CSV 功能在「更多」頁照常可用。
