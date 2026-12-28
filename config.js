// ============================================================
// Supabase 프로젝트 연결 설정
// Supabase 대시보드 > Settings > API 에서 아래 두 값을 복사해서 넣으세요.
// - Project URL  →  SUPABASE_URL
// - anon public key → SUPABASE_ANON_KEY
// (anon key는 브라우저에 노출돼도 되는 공개용 키입니다. RLS 정책이 실제 보안을 담당합니다.)
// ============================================================
const SUPABASE_URL = "https://ixsmdrbojniollgjxwxd.supabase.co";
const SUPABASE_ANON_KEY = "sb_publishable_r1LCeMml3W8rfUH1J97pDg_viMWpkNU";

window.supabaseClient = window.supabase.createClient(SUPABASE_URL, SUPABASE_ANON_KEY);
const supabaseClient = window.supabaseClient;

// ============================================================
// 포트원(PortOne V2) 결제 설정은 여기 두지 않습니다 (REV-005).
// 상점 ID·채널 키·결제 환경(disabled | test | live)은 서버 설정(app_settings, payment_public_config)에서만 받고,
// 서버 설정을 받지 못하면 결제를 시작하지 않습니다(fail-closed).
// ============================================================
