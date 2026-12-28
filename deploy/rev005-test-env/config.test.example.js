// 격리 테스트 사이트용 config.js 예시 (테스트 프로젝트 값으로 바꿔 테스트 배포에만 사용. 운영 config.js 는 그대로)
// anon(publishable) 키는 공개용 키다. service_role 키·DB 비밀번호·PortOne Secret 은 절대 넣지 않는다.
const SUPABASE_URL = "https://<테스트-프로젝트-ref>.supabase.co";
const SUPABASE_ANON_KEY = "<테스트 프로젝트 publishable(anon) 키>";
window.supabaseClient = window.supabase.createClient(SUPABASE_URL, SUPABASE_ANON_KEY);
const supabaseClient = window.supabaseClient;
// PortOne 상점 ID·채널 키는 여기 두지 않는다. 테스트 프로젝트 app_settings.payment_channel 에서만 내려준다.
