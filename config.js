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
// 포트원(PortOne V2) 결제 설정 — 둘 다 브라우저에 노출돼도 되는 공개 값입니다.
// 지금은 KG이니시스 "테스트" 채널입니다. (실결제 전환 시 실연동 채널 키로 교체)
// ============================================================
window.PORTONE_STORE_ID = "store-059826b6-5ec1-4476-912d-51e4f3006da2";
window.PORTONE_CHANNEL_KEY = "channel-key-a0db44f0-d87a-4ef5-8470-76ac2453bcf1";
