// ============================================================
// MOGU 儀表板（GitHub Pages + Supabase 試用版）設定
//
// TODO（部署時填這兩個值，步驟見 README.md）：
//   1. 到 Supabase 後台建立專案
//   2. Project Settings → API，複製 Project URL 與 anon public key
//   3. 把下面兩個佔位字串換掉，存檔後 push 到 GitHub
//
// anon key 是公開金鑰，可以放在前端：資料保護靠 Supabase 的
// Row Level Security（只有 staff 白名單登入者能讀寫），不是靠藏 key。
// 絕對不要把 service_role key 放進來。
// ============================================================
window.MOGU_CONFIG = {
    SUPABASE_URL: "https://xbfikfxgifwmcshhwpks.supabase.co", // 例：https://abcdefgh.supabase.co
    SUPABASE_ANON_KEY: "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6InhiZmlrZnhnaWZ3bWNzaGh3cGtzIiwicm9sZSI6ImFub24iLCJpYXQiOjE3OTczMzI5MDksImV4cCI6MjExMjkwODkwOX0.El2mucFebXns0oLLaZ03L3ZscmPBHLy49AdlU0s2v9c"
};
