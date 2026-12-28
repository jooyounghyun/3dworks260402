// 새 문의 관리자 알림은 서버 트리거(trg_notify_inquiry)가 만든다(REV-004). 브라우저는 알림 함수를 직접 부르지 않는다.
function notifyAdminNewInquiry(_kind) { /* 서버 경로로 대체 */ }

// 소셜 로그인(카카오/네이버)으로 받은 이름을 여러 위치에서 찾아 돌려줌
function getSocialName(user) {
  if (!user) return '';
  const pick = (m) => m && (m.full_name || m.name || m.nickname || m.preferred_username || m.user_name || '');
  let n = pick(user.user_metadata);
  if (!n && Array.isArray(user.identities)) {
    for (const idn of user.identities) { n = pick(idn && idn.identity_data); if (n) break; }
  }
  return n || '';
}

document.addEventListener('DOMContentLoaded', () => {
  console.log("3D Resolver JS Loaded!");

  // --- 1. 요소 선택 ---
  const loginBtn = document.getElementById('loginBtn');
  const myPageModal = document.getElementById('myPageModal');
  const chatModal = document.getElementById('chatModal');
  const loginModal = document.getElementById('loginModal');
  const forgotPasswordModal = document.getElementById('forgotPasswordModal');
  const signupBtn = document.getElementById('signupBtn');
  const signupModal = document.getElementById('signupModal');
  const hireTeamBtn = document.getElementById('hireTeamBtn');
  const serviceModal = document.getElementById('serviceModal');
  const manpowerBtn = document.getElementById('manpowerBtn');
  const manpowerModal = document.getElementById('manpowerModal');
  
  // 상세 모달들
  const demolitionModal = document.getElementById('demolitionModal');
  const otherRequestModal = document.getElementById('otherRequestModal');
  const wasteModal = document.getElementById('wasteModal');
  const electricModal = document.getElementById('electricModal');
  const pipeModal = document.getElementById('pipeModal');
  const manpowerTypeModal = document.getElementById('manpowerTypeModal');

  // 회원가입 단계 요소
  const signupStep1 = document.getElementById('signupStep1');
  const signupStep2 = document.getElementById('signupStep2');
  const signupStepCompany = document.getElementById('signupStepCompany');
  const signupStepWorker = document.getElementById('signupStepWorker');
  const signupStep3 = document.getElementById('signupStep3');
  const workerTypeSelection = document.getElementById('workerTypeSelection');
  const manpowerSelectionList = document.getElementById('manpowerSelectionList');

  // --- 2. 상태 관리 (복구된 데이터 및 상태) ---
  const MANPOWER_HIERARCHY = {
    "보통인력": {
      "일반인부": {
        "현장 청소정리 및 잡일": 150000,
        "현장 자재정리 및 잡일": 160000,
        "현장 설치/해체 보조 및 잡일": 160000,
        "상하체/운반 작업 및 잡일": 170000,
        "철거 현장 폐기물 처리 및 잡일": 170000,
        "아시바,시스템,폼 정리 및 잡일": 180000,
        "땅파기/삽질/톱/낫질 작업 및 잡일": 190000,
        "예초작업": 200000,
        "예초작업 및 개인장비지참": 250000
      }
    },
    "기술인력": {
      "철거공": {
        "가벽/천장 철거": 230000,
        "뿌레카 철거(바닥)": 240000,
        "뿌레카 철거(벽/천장)": 250000,
        "글라인더 면갈이(천장)": 240000,
        "글라인더 면갈이(바닥/벽)": 230000,
        "글라인더 면갈이(천장) 및 개인장비지참": 290000,
        "글라인더 면갈이(바닥/벽) 및 개인장비지참": 280000,
        "지붕/옥상 철거": 230000,
        "석면 해체 작업": 250000,
        "유압크라샤 철거": 260000,
        "프리즈마 절단": 280000,
        "프리즈마 절단 및 개인장비지참": 330000
      },
      "전기공": {
        "내선(인테리어)전공": 230000,
        "외선 및 고압 전공": 300000
      },
      "설비공": {
        "배관 설치/교체(급배수·위생)": 240000,
        "보일러/난방 배관": 250000,
        "위생기구 설치(양변기·세면대 등)": 230000,
        "덕트/공조설비 설치": 250000,
        "용접 배관(고압·플랜트)": 300000
      }
    }
  };

  let signupState = {
    type: '',
    name: '',
    carrier: '',
    phone: '',
    isVerified: false,
    businessVerified: false,
    selectedWorkerTypes: [],
    oauthMode: false,
    returnToMyPage: false,
    convertingType: false
  };

  let activeManpowerItem = null;
  let selectionPath = [];

  // --- Supabase 연동 헬퍼 ---
  function emailFromPhone(phone) {
    const digits = (phone || '').replace(/[^0-9]/g, '');
    return `p${digits}@3dsolver.app`;
  }

  function translateAuthError(message) {
    const map = {
      'Invalid login credentials': '전화번호 또는 비밀번호가 올바르지 않습니다.',
      'User already registered': '이미 가입된 전화번호입니다. 로그인을 이용해주세요.',
      'Email not confirmed': '계정 인증이 완료되지 않았습니다. 관리자에게 문의해주세요.',
      'Password should be at least 6 characters': '비밀번호는 6자 이상이어야 합니다.'
    };
    return map[message] || message;
  }

  async function refreshAuthUI() {
    const authArea = document.querySelector('.auth');
    if (!authArea || !window.supabaseClient) return;
    const { data: { session } } = await supabaseClient.auth.getSession();
    if (session && session.user) {
      let { data: profile } = await supabaseClient
        .from('profiles')
        .select('phone, user_type, company_name')
        .eq('id', session.user.id)
        .maybeSingle();

      // 소셜 로그인(카카오 등)으로 첫 로그인한 경우 profiles 행이 없을 수 있음 → 자동 생성
      let justCreatedType = null;
      if (!profile) {
        let pendingType = 'user';
        try { pendingType = localStorage.getItem('pendingSignupType') || 'user'; } catch (e) {}
        try { localStorage.removeItem('pendingSignupType'); } catch (e) {}
        const { data: created } = await supabaseClient
          .from('profiles')
          .insert({ id: session.user.id, user_type: pendingType })
          .select('phone, user_type, company_name')
          .maybeSingle();
        profile = created;
        justCreatedType = pendingType;
      }

      const socialName = getSocialName(session.user);
      const label = (profile && profile.company_name) || (profile && profile.phone) || socialName || '회원';
      authArea.innerHTML = `
        <span style="font-size:14px; color:#23262b;">${label}님</span>
        <a href="#" id="myPageBtn" title="마이페이지" aria-label="마이페이지" style="display:inline-flex; align-items:center;">
          <svg viewBox="0 0 24 24" width="20" height="20" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
            <circle cx="12" cy="8" r="4"></circle>
            <path d="M4 20c0-4 3.5-6 8-6s8 2 8 6"></path>
          </svg>
          <span id="headerUnreadBadge" style="display:none; margin-left:2px; min-width:16px; height:16px; padding:0 4px; border-radius:999px; background:#ff6a3d; color:#fff; font-size:10px; font-weight:700; line-height:16px; text-align:center;"></span>
        </a>
        <a href="#" id="logoutBtn">로그아웃</a>
      `;
      const myPageBtn = document.getElementById('myPageBtn');
      if (myPageBtn) {
        myPageBtn.onclick = (e) => {
          e.preventDefault();
          openMyPageModal();
        };
      }
      refreshUnreadBadges();
      handleDeepLink();
      const logoutBtn = document.getElementById('logoutBtn');
      if (logoutBtn) {
        logoutBtn.onclick = async (e) => {
          e.preventDefault();
          await supabaseClient.auth.signOut();
          clearUserScopedUI();
          refreshAuthUI();
        };
      }

      // 소셜 로그인으로 방금 가입된 업체/일용직 회원이면, 유형에 맞는 추가정보 입력창을 이어서 띄움
      if (justCreatedType === 'company' || justCreatedType === 'worker') {
        signupState.type = justCreatedType;
        signupState.phone = (profile && profile.phone) || '';
        signupState.oauthMode = true;
        closeAllModals();
        signupModal.classList.remove('hidden');
        signupStep1.classList.add('hidden');
        signupStep2.classList.add('hidden');
        if (justCreatedType === 'company') {
          signupStepCompany.classList.remove('hidden');
          const nextBtn = document.getElementById('nextToFinalStepFromCompanyBtn');
          if (nextBtn) nextBtn.disabled = true;
        } else {
          signupStepWorker.classList.remove('hidden');
          renderWorkerTypeSelection();
        }
      }
    } else {
      authArea.innerHTML = `
        <a href="#" id="loginBtn">로그인</a>
        <a href="#" id="signupBtn" class="signup">회원가입</a>
      `;
      bindAuthOpenButtons();
      handleDeepLink();   // 로그인 전이면 링크를 기억해 두고 로그인 후 열기
    }
  }

  // 로그아웃·계정 변경 때 이전 계정의 채팅·알림·사진 주소가 화면과 메모리에 남지 않게 비움
  function clearUserScopedUI() {
    if (window.__resetChatForAuth) window.__resetChatForAuth(null);
    ['myPageInboxList', 'chatMessages', 'myPageSettleList'].forEach(id => { const el = document.getElementById(id); if (el) el.innerHTML = ''; });
    ['headerUnreadBadge', 'myPageInboxBadge'].forEach(id => { const el = document.getElementById(id); if (el) { el.textContent = ''; el.style.display = 'none'; } });
    document.querySelectorAll('.chat-unread').forEach(el => el.remove());
  }

  function bindAuthOpenButtons() {
    const loginBtnEl = document.getElementById('loginBtn');
    const signupBtnEl = document.getElementById('signupBtn');
    if (loginBtnEl) loginBtnEl.onclick = (e) => { e.preventDefault(); closeAllModals(); loginModal.classList.remove('hidden'); };
    if (signupBtnEl) {
      signupBtnEl.onclick = (e) => {
        e.preventDefault();
        signupState.oauthMode = false;
        closeAllModals();
        signupModal.classList.remove('hidden');
        if (signupStep1) signupStep1.classList.remove('hidden');
        if (signupStep2) signupStep2.classList.add('hidden');
        if (signupStepCompany) signupStepCompany.classList.add('hidden');
        if (signupStepWorker) signupStepWorker.classList.add('hidden');
        if (signupStep3) signupStep3.classList.add('hidden');
        const socialChoice = document.getElementById('socialChoice');
        if (socialChoice) socialChoice.classList.add('hidden');
        document.querySelectorAll('#signupStep1 .type-btn').forEach(b => b.classList.remove('selected'));
      };
    }
  }

  async function requireLogin() {
    const { data: { session } } = await supabaseClient.auth.getSession();
    if (!session || !session.user) {
      alert('로그인이 필요한 기능입니다. 먼저 로그인해주세요.');
      closeAllModals();
      loginModal.classList.remove('hidden');
      return null;
    }
    return session.user;
  }

  // 모달 내부의 모든 입력값 + 선택된 버튼들을 자동으로 수집
  function collectModalData(modal) {
    const fields = {};
    modal.querySelectorAll('input[id], select[id], textarea[id]').forEach(el => {
      if (el.type === 'file') return;
      fields[el.id] = el.value;
    });
    const selections = {};
    modal.querySelectorAll('.type-btn.selected').forEach(btn => {
      const group = btn.dataset.group ||
        Array.from(btn.classList).find(c => c !== 'type-btn' && c !== 'selected') ||
        'selected';
      if (!selections[group]) selections[group] = [];
      selections[group].push(btn.dataset.value || btn.innerText.trim());
    });
    return { fields, selections };
  }

  // 현장 사진(work-photos, 비공개 저장소) — 경로만 저장하고, 볼 때 임시 링크를 따로 발급받음
  async function uploadPhotos(fileInputEl, userId, folder) {
    if (!fileInputEl || !fileInputEl.files || fileInputEl.files.length === 0) return [];
    const paths = [];
    for (const file of Array.from(fileInputEl.files)) {
      const path = `${userId}/${folder}/${Date.now()}-${file.name}`;
      const { error } = await supabaseClient.storage.from('work-photos').upload(path, file);
      if (error) { console.error('사진 업로드 실패:', error.message); continue; }
      paths.push(path);
    }
    return paths;
  }

  // 업체 작업사진(portfolio-photos, 공개 저장소) — 고객에게 보여줘야 하므로 공개 URL 그대로 저장
  async function uploadPortfolioPhotos(fileInputEl, userId, folder) {
    if (!fileInputEl || !fileInputEl.files || fileInputEl.files.length === 0) return [];
    const urls = [];
    for (const file of Array.from(fileInputEl.files)) {
      const path = `${userId}/${folder}/${Date.now()}-${file.name}`;
      const { error } = await supabaseClient.storage.from('portfolio-photos').upload(path, file);
      if (error) { console.error('사진 업로드 실패:', error.message); continue; }
      const { data } = supabaseClient.storage.from('portfolio-photos').getPublicUrl(path);
      if (data && data.publicUrl) urls.push(data.publicUrl);
    }
    return urls;
  }

  async function saveWorkRequest(requestType, modal, photoInputEl, submitBtn) {
    const user = await requireLogin();
    if (!user) return;

    const originalText = submitBtn.innerText;
    submitBtn.disabled = true;
    submitBtn.innerText = '전송 중...';

    try {
      const photoUrls = await uploadPhotos(photoInputEl, user.id, requestType);
      const { fields, selections } = collectModalData(modal);
      const { data: inserted, error } = await supabaseClient.from('work_requests').insert({
        user_id: user.id,
        request_type: requestType,
        payload: { fields, selections },
        photo_urls: photoUrls
      }).select('id').single();
      if (error) throw error;
      // 인력 요청: 단가표 기준 모집 조건을 서버가 확정(1인 1일 인건비는 서버 계산값만 사용)
      let postingNote = '';
      if (requestType === 'manpower' && inserted && window.buildManpowerPostingArgs) {
        const { data: posting, error: postErr } = await supabaseClient.rpc('upsert_manpower_posting',
          Object.assign({ p_request_id: inserted.id }, window.buildManpowerPostingArgs()));
        if (postErr && postErr.code !== 'PGRST202') {
          alert('요청은 접수됐지만 모집 조건 확정에 실패했습니다. 고객센터로 문의해주세요.\n' + (postErr.message || ''));
        } else if (posting) {
          postingNote = '\n확정된 인건비 합계: ' + Number(posting.labor_total).toLocaleString('ko-KR') + '원 (' + posting.total_workers + '명 · ' + posting.work_days + '일, 사업자 수수료 별도)';
        }
      }
      alert('요청이 정상적으로 접수되었습니다. 담당자가 확인 후 연락드릴게요.' + postingNote);
      closeAllModals();
      modal.querySelectorAll('input, textarea').forEach(el => { if (el.type !== 'hidden') el.value = ''; });
      if (photoInputEl && photoInputEl._resetStoredFiles) photoInputEl._resetStoredFiles();
      modal.querySelectorAll('.type-btn.selected').forEach(b => b.classList.remove('selected'));
      if (requestType === 'manpower' && window.resetManpowerForm) window.resetManpowerForm();

      // 새 의뢰 알림은 서버 트리거(trg_notify_new_request)가 대상·문구를 정해 알림함·푸시 대기열에 넣는다(REV-004).
      // 예전 notify-new-request 함수 호출은 제거(인증·실제 의뢰 확인이 없던 경로).
    } catch (err) {
      console.error(err);
      alert('요청 접수 중 문제가 발생했습니다: ' + (err.message || err));
    } finally {
      submitBtn.disabled = false;
      submitBtn.innerText = originalText;
    }
  }

  // --- 로그인 폼 실제 동작 ---
  const loginFormEl = document.querySelector('.login-form');
  if (loginFormEl) {
    loginFormEl.addEventListener('submit', async (e) => {
      e.preventDefault();
      const phoneVal = document.getElementById('phone').value;
      const pwVal = document.getElementById('password').value;
      if (!phoneVal || !pwVal) { alert('전화번호와 비밀번호를 입력해주세요.'); return; }
      const submitBtn = loginFormEl.querySelector('.login-submit');
      const originalText = submitBtn.innerText;
      submitBtn.disabled = true; submitBtn.innerText = '로그인 중...';
      try {
        const { error } = await supabaseClient.auth.signInWithPassword({
          email: emailFromPhone(phoneVal),
          password: pwVal
        });
        if (error) { alert('로그인에 실패했습니다: ' + translateAuthError(error.message)); return; }
        closeAllModals();
        loginFormEl.reset();
        refreshAuthUI();
      } catch (err) {
        console.error(err);
        alert('로그인 처리 중 문제가 발생했습니다. 잠시 후 다시 시도해주세요.');
      } finally {
        submitBtn.disabled = false; submitBtn.innerText = originalText;
      }
    });
  }

  // --- 비밀번호 찾기 ---
  const forgotPasswordLink = document.getElementById('forgotPasswordLink');
  if (forgotPasswordLink) {
    forgotPasswordLink.onclick = (e) => {
      e.preventDefault();
      closeAllModals();
      document.getElementById('resetPhone').value = '';
      document.getElementById('resetCode').value = '';
      document.getElementById('resetNewPassword').value = '';
      document.getElementById('resetNewPasswordConfirm').value = '';
      document.getElementById('resetCodeGroup').classList.add('hidden');
      document.getElementById('resetPasswordGroup').classList.add('hidden');
      forgotPasswordModal.classList.remove('hidden');
    };
  }

  const sendResetCodeBtn = document.getElementById('sendResetCodeBtn');
  if (sendResetCodeBtn) {
    sendResetCodeBtn.onclick = async () => {
      const phoneVal = document.getElementById('resetPhone').value;
      if (!phoneVal) return alert('휴대폰 번호를 입력해주세요.');
      const originalText = sendResetCodeBtn.innerText;
      sendResetCodeBtn.disabled = true;
      sendResetCodeBtn.innerText = '전송 중...';
      try {
        const { data, error } = await supabaseClient.functions.invoke('send-otp', {
          body: { phone: phoneVal, purpose: 'reset' }
        });
        if (error || (data && data.error)) throw new Error((data && data.error) || error.message);
        alert('인증번호가 전송되었습니다.');
        document.getElementById('resetCodeGroup').classList.remove('hidden');
      } catch (err) {
        alert('인증번호 전송에 실패했습니다: ' + err.message);
      } finally {
        sendResetCodeBtn.disabled = false;
        sendResetCodeBtn.innerText = originalText;
      }
    };
  }

  const checkResetCodeBtn = document.getElementById('checkResetCodeBtn');
  if (checkResetCodeBtn) {
    checkResetCodeBtn.onclick = async () => {
      const phoneVal = document.getElementById('resetPhone').value;
      const codeVal = document.getElementById('resetCode').value;
      if (!codeVal) return alert('인증번호를 입력해주세요.');
      const originalText = checkResetCodeBtn.innerText;
      checkResetCodeBtn.disabled = true;
      checkResetCodeBtn.innerText = '확인 중...';
      try {
        const { data, error } = await supabaseClient.functions.invoke('verify-otp', {
          body: { phone: phoneVal, code: codeVal, purpose: 'reset' }
        });
        if (error || (data && data.error)) throw new Error((data && data.error) || error.message);
        alert('인증이 완료되었습니다. 새 비밀번호를 설정해주세요.');
        document.getElementById('resetPasswordGroup').classList.remove('hidden');
      } catch (err) {
        alert('인증에 실패했습니다: ' + err.message);
      } finally {
        checkResetCodeBtn.disabled = false;
        checkResetCodeBtn.innerText = originalText;
      }
    };
  }

  const submitResetPasswordBtn = document.getElementById('submitResetPasswordBtn');
  if (submitResetPasswordBtn) {
    submitResetPasswordBtn.onclick = async () => {
      const phoneVal = document.getElementById('resetPhone').value;
      const pw = document.getElementById('resetNewPassword').value;
      const pwConfirm = document.getElementById('resetNewPasswordConfirm').value;
      if (pw.length < 6) return alert('비밀번호는 6자 이상이어야 합니다.');
      if (pw !== pwConfirm) return alert('비밀번호가 일치하지 않습니다.');
      const originalText = submitResetPasswordBtn.innerText;
      submitResetPasswordBtn.disabled = true;
      submitResetPasswordBtn.innerText = '변경 중...';
      try {
        const { data, error } = await supabaseClient.functions.invoke('reset-password', {
          body: { phone: phoneVal, newPassword: pw }
        });
        if (error || (data && data.error)) throw new Error((data && data.error) || error.message);
        alert('비밀번호가 변경되었습니다. 새 비밀번호로 로그인해주세요.');
        closeAllModals();
        loginModal.classList.remove('hidden');
      } catch (err) {
        alert('비밀번호 변경에 실패했습니다: ' + err.message);
      } finally {
        submitResetPasswordBtn.disabled = false;
        submitResetPasswordBtn.innerText = originalText;
      }
    };
  }

  // --- 최종 회원가입 폼 실제 동작 (계정 생성 + 프로필 저장) ---
  const signupFormEl = document.getElementById('signupForm');
  if (signupFormEl) {
    signupFormEl.addEventListener('submit', async (e) => {
      e.preventDefault();
      const pw = document.getElementById('signupPw').value;
      const pwConfirm = document.getElementById('signupPwConfirm').value;
      if (!signupState.phone) { alert('휴대폰 인증을 먼저 진행해주세요.'); return; }
      if (pw.length < 6) { alert('비밀번호는 6자 이상이어야 합니다.'); return; }
      if (pw !== pwConfirm) { alert('비밀번호가 일치하지 않습니다.'); return; }

      const submitBtn = signupFormEl.querySelector('.login-submit');
      const originalText = submitBtn.innerText;
      submitBtn.disabled = true; submitBtn.innerText = '가입 처리 중...';

      try {
        const { data, error } = await supabaseClient.auth.signUp({
          email: emailFromPhone(signupState.phone),
          password: pw
        });
        if (error) throw error;

        const userId = data.user && data.user.id;
        if (userId) {
          const { error: profileError } = await supabaseClient.from('profiles').insert({
            id: userId,
            phone: signupState.phone,
            user_type: signupState.type || 'user',
            company_name: document.getElementById('companyNameInput') ? document.getElementById('companyNameInput').value : null,
            business_reg_no: document.getElementById('businessNumInput') ? document.getElementById('businessNumInput').value : null,
            worker_types: signupState.selectedWorkerTypes && signupState.selectedWorkerTypes.length ? signupState.selectedWorkerTypes : null
          });
          if (profileError) throw profileError;
        }

        alert('회원가입이 완료되었습니다.');
        closeAllModals();
        signupFormEl.reset();
        refreshAuthUI();
      } catch (err) {
        console.error(err);
        alert('회원가입 중 문제가 발생했습니다: ' + translateAuthError(err.message || err));
      } finally {
        submitBtn.disabled = false; submitBtn.innerText = originalText;
      }
    });
  }

  // --- 3. 공통 모달 제어 ---
  function closeAllModals() {
    const modals = [
      loginModal, signupModal, serviceModal, manpowerModal,
      demolitionModal, wasteModal, otherRequestModal, electricModal, pipeModal, manpowerTypeModal, myPageModal, chatModal, forgotPasswordModal,
      document.getElementById('iosAddHomeModal')
    ];
    modals.forEach(modal => {
      if (modal) modal.classList.add('hidden');
    });
  }

  document.querySelectorAll('.close-btn').forEach(btn => {
    btn.onclick = () => closeAllModals();
  });

  window.onclick = (e) => {
    if (e.target.classList.contains('modal')) closeAllModals();
  };

  if (hireTeamBtn) hireTeamBtn.onclick = () => { closeAllModals(); serviceModal.classList.remove('hidden'); };
  if (manpowerBtn) {
    manpowerBtn.onclick = async () => {
      closeAllModals();
      manpowerModal.classList.remove('hidden');
      if (window.supabaseClient) {
        const { data: { session } } = await supabaseClient.auth.getSession();
        if (session && session.user) {
          const { data: profile } = await supabaseClient
            .from('profiles')
            .select('phone, company_name')
            .eq('id', session.user.id)
            .maybeSingle();
          const nameField = document.getElementById('manpowerCompanyName');
          const contactField = document.getElementById('manpowerCompanyContact');
          const socialName = getSocialName(session.user);
          if (nameField) nameField.value = (profile && profile.company_name) || socialName || '';
          if (contactField) contactField.value = (profile && profile.phone) || '';
        }
      }
    };
  }

  // --- SNS 로그인 연동 ---
  const googleLoginBtn = document.getElementById('googleLoginBtn');
  const kakaoLoginBtn = document.getElementById('kakaoLoginBtn');
  const naverLoginBtn = document.getElementById('naverLoginBtn');

  // 1. Google 로그인
  if (googleLoginBtn) {
    googleLoginBtn.onclick = () => {
      alert('구글 로그인 API를 호출합니다. (Google Console 설정 필요)');
    };
  }

  // 2. 카카오 로그인
  if (kakaoLoginBtn) {
    kakaoLoginBtn.onclick = async () => {
      if (!window.supabaseClient) { alert('로그인 서비스 연결에 문제가 있습니다.'); return; }
      const { error } = await supabaseClient.auth.signInWithOAuth({
        provider: 'kakao',
        options: { redirectTo: window.location.origin }
      });
      if (error) alert('카카오 로그인에 실패했습니다: ' + error.message);
    };
  }

  // 3. 네이버 로그인
  if (naverLoginBtn) {
    naverLoginBtn.onclick = async () => {
      if (!window.supabaseClient) { alert('로그인 서비스 연결에 문제가 있습니다.'); return; }
      const { error } = await supabaseClient.auth.signInWithOAuth({
        provider: 'custom:naver',
        options: { redirectTo: window.location.origin }
      });
      if (error) alert('네이버 로그인에 실패했습니다: ' + error.message);
    };
  }

  // --- 소셜 회원가입 연동 ---
  const googleSignupBtn = document.getElementById('googleSignupBtn');
  const kakaoSignupBtn = document.getElementById('kakaoSignupBtn');
  const naverSignupBtn = document.getElementById('naverSignupBtn');

  function handleSocialSignup(provider) {
    if (!signupState.type) {
      alert('사용자 유형을 먼저 선택해주세요.');
      return;
    }

    const SUPABASE_PROVIDER_MAP = { '카카오': 'kakao', '네이버': 'custom:naver' };

    if (SUPABASE_PROVIDER_MAP[provider]) {
      if (!window.supabaseClient) { alert('로그인 서비스 연결에 문제가 있습니다.'); return; }
      // 인증 후 다시 돌아왔을 때 이어서 처리할 수 있도록 선택한 유형을 잠깐 저장해둠
      try { localStorage.setItem('pendingSignupType', signupState.type); } catch (e) {}
      supabaseClient.auth.signInWithOAuth({
        provider: SUPABASE_PROVIDER_MAP[provider],
        options: { redirectTo: window.location.origin }
      }).then(({ error }) => {
        if (error) alert(`${provider} 로그인에 실패했습니다: ` + error.message);
      });
      return;
    }

    console.log(`${provider} 회원가입 시도: 유형=${signupState.type}`);
    
    // 소셜 로그인 시뮬레이션 (실제로는 API 호출 및 리다이렉트 발생)
    alert(`${provider} 인증에 성공했습니다.`);
    
    // 소셜 로그인 시에는 휴대폰 번호를 가져왔다고 가정 (가상의 데이터)
    signupState.phone = "010-9999-8888"; 
    signupState.isVerified = true;

    // 유형에 따라 다음 단계로 이동
    if (signupState.type === 'company') {
      signupStep1.classList.add('hidden');
      signupStep2.classList.add('hidden');
      signupStepCompany.classList.remove('hidden');
    } else if (signupState.type === 'worker') {
      signupStep1.classList.add('hidden');
      signupStep2.classList.add('hidden');
      signupStepWorker.classList.remove('hidden');
      renderWorkerTypeSelection();
    } else {
      signupStep1.classList.add('hidden');
      signupStep2.classList.add('hidden');
      goToSignupStep3();
    }
  }

  if (googleSignupBtn) googleSignupBtn.onclick = () => handleSocialSignup('Google');
  if (kakaoSignupBtn) kakaoSignupBtn.onclick = () => handleSocialSignup('카카오');
  if (naverSignupBtn) naverSignupBtn.onclick = () => handleSocialSignup('네이버');

  // 회원가입/로그인 모달 열기는 bindAuthOpenButtons()에서 처리 (로그인 상태에 따라 버튼이 동적으로 바뀌므로)

  // 1단계: 개인/업체 선택
  document.querySelectorAll('#signupStep1 .type-btn').forEach(btn => {
    btn.onclick = () => {
      const type = btn.getAttribute('data-type');
      signupState.type = type;
      
      let typeKo = '';
      if (type === 'user') typeKo = '사용자';
      else if (type === 'company') typeKo = '업체';
      else if (type === 'worker') typeKo = '작업자';

      const socialChoice = document.getElementById('socialChoice');
      const selectedTypeDisplay = document.getElementById('selectedTypeDisplay');
      if (socialChoice && selectedTypeDisplay) {
        selectedTypeDisplay.innerText = `[${typeKo}] 유형을 선택하셨습니다.`;
        socialChoice.classList.remove('hidden');
        document.querySelectorAll('#signupStep1 .type-selection .type-btn').forEach(b => b.classList.remove('selected'));
        btn.classList.add('selected');
      }
    };
  });

  // Step 1에서 방식 선택
  const phoneSignupBtn = document.getElementById('phoneSignupBtn');
  if (phoneSignupBtn) {
    phoneSignupBtn.onclick = () => {
      signupStep1.classList.add('hidden');
      signupStep2.classList.remove('hidden');
    };
  }

  const googleStep1Btn = document.getElementById('googleStep1Btn');
  const kakaoStep1Btn = document.getElementById('kakaoStep1Btn');
  const naverStep1Btn = document.getElementById('naverStep1Btn');

  if (googleStep1Btn) googleStep1Btn.onclick = () => handleSocialSignup('Google');
  if (kakaoStep1Btn) kakaoStep1Btn.onclick = () => handleSocialSignup('카카오');
  if (naverStep1Btn) naverStep1Btn.onclick = () => handleSocialSignup('네이버');

  // 2단계: 통신사 선택
  document.querySelectorAll('.carrier-btn').forEach(btn => {
    btn.onclick = () => {
      document.querySelectorAll('.carrier-btn').forEach(b => b.classList.remove('selected'));
      btn.classList.add('selected');
      signupState.carrier = btn.getAttribute('data-value');
    };
  });

  // 인증번호 전송
  const sendVerifyBtn = document.getElementById('sendVerifyBtn');
  if (sendVerifyBtn) {
    sendVerifyBtn.onclick = async () => {
      const nameVal = document.getElementById('verifyName').value;
      const phoneVal = document.getElementById('phoneNum').value;
      if (!nameVal) return alert('이름을 입력해주세요.');
      if (!signupState.carrier) return alert('통신사를 선택해주세요.');
      if (!phoneVal) return alert('휴대폰 번호를 입력해주세요.');

      const originalText = sendVerifyBtn.innerText;
      sendVerifyBtn.disabled = true;
      sendVerifyBtn.innerText = '전송 중...';
      try {
        const { data, error } = await supabaseClient.functions.invoke('send-otp', {
          body: { phone: phoneVal, purpose: 'signup' }
        });
        if (error || (data && data.error)) throw new Error((data && data.error) || error.message);
        alert(`${nameVal}님, 인증번호가 전송되었습니다.`);
        document.getElementById('verifyCodeGroup').classList.remove('hidden');
        signupState.phone = phoneVal;
      } catch (err) {
        alert('인증번호 전송에 실패했습니다: ' + err.message);
      } finally {
        sendVerifyBtn.disabled = false;
        sendVerifyBtn.innerText = originalText;
      }
    };
  }

  // 인증번호 확인 -> 유형에 따라 다음 단계로
  const checkVerifyBtn = document.getElementById('checkVerifyBtn');
  if (checkVerifyBtn) {
    checkVerifyBtn.onclick = async () => {
      const codeVal = document.getElementById('verifyCode').value;
      if (!codeVal) return alert('인증번호를 입력해주세요.');

      const originalText = checkVerifyBtn.innerText;
      checkVerifyBtn.disabled = true;
      checkVerifyBtn.innerText = '확인 중...';
      try {
        const { data, error } = await supabaseClient.functions.invoke('verify-otp', {
          body: { phone: signupState.phone, code: codeVal, purpose: 'signup' }
        });
        if (error || (data && data.error)) throw new Error((data && data.error) || error.message);

        alert('휴대폰 인증이 완료되었습니다.');
        if (signupState.type === 'company') {
          signupStep2.classList.add('hidden');
          signupStepCompany.classList.remove('hidden');
        } else if (signupState.type === 'worker') {
          signupStep2.classList.add('hidden');
          signupStepWorker.classList.remove('hidden');
          renderWorkerTypeSelection();
        } else {
          goToSignupStep3();
        }
      } catch (err) {
        alert('인증에 실패했습니다: ' + err.message);
      } finally {
        checkVerifyBtn.disabled = false;
        checkVerifyBtn.innerText = originalText;
      }
    };
  }

  // 작업자 공종 선택 리스트 렌더링
  function renderWorkerTypeSelection() {
    if (!workerTypeSelection) return;
    workerTypeSelection.innerHTML = '';
    
    // 계층형 데이터를 평면화하여 뿌려줌 (대분류 > 중분류 > 소분류)
    Object.keys(MANPOWER_HIERARCHY).forEach(bigCat => {
      const bigHeader = document.createElement('div');
      bigHeader.style.cssText = "color: #1d3557; font-weight: bold; margin-top: 15px; font-size: 14px; border-bottom: 1px solid #ddd6c5; padding-bottom: 5px;";
      bigHeader.innerText = bigCat;
      workerTypeSelection.appendChild(bigHeader);

      Object.keys(MANPOWER_HIERARCHY[bigCat]).forEach(midCat => {
        const midGroup = document.createElement('div');
        midGroup.style.cssText = "padding-left: 10px; display: flex; flex-direction: column; gap: 5px; margin-top: 10px;";
        
        const midHeader = document.createElement('div');
        midHeader.style.cssText = "color: #6c6f76; font-size: 13px; font-weight: 500;";
        midHeader.innerText = midCat;
        midGroup.appendChild(midHeader);

        const itemContainer = document.createElement('div');
        itemContainer.style.cssText = "display: grid; grid-template-columns: 1fr 1fr; gap: 8px;";

        Object.keys(MANPOWER_HIERARCHY[bigCat][midCat]).forEach(smallCat => {
          const btn = document.createElement('button');
          btn.type = "button";
          btn.className = "type-btn";
          btn.style.cssText = "padding: 10px; font-size: 11px; text-align: left; height: auto; min-height: 44px; display: flex; align-items: center; justify-content: center; text-align: center;";
          btn.innerText = smallCat;
          btn.onclick = () => {
            btn.classList.toggle('selected');
          };
          itemContainer.appendChild(btn);
        });
        midGroup.appendChild(itemContainer);
        workerTypeSelection.appendChild(midGroup);
      });
    });
  }

  // 작업자 단계에서 계정 설정 단계로
  const nextToFinalStepFromWorkerBtn = document.getElementById('nextToFinalStepFromWorkerBtn');
  if (nextToFinalStepFromWorkerBtn) {
    nextToFinalStepFromWorkerBtn.onclick = () => {
      const selected = Array.from(workerTypeSelection.querySelectorAll('.type-btn.selected')).map(btn => btn.innerText);
      if (selected.length === 0) return alert('최소 하나 이상의 작업 유형을 선택해주세요.');
      signupState.selectedWorkerTypes = selected;
      if (signupState.oauthMode) {
        finishOAuthProfile(Object.assign(
          { worker_types: selected },
          signupState.convertingType ? { user_type: 'worker' } : {}
        ));
      } else {
        goToSignupStep3();
      }
    };
  }

  // 사업자등록번호 형식 + 검증번호(체크섬) 확인
  function isValidBizNo(v) {
    const d = String(v || '').replace(/\D/g, '');
    if (d.length !== 10) return false;
    const w = [1, 3, 7, 1, 3, 7, 1, 3, 5];
    let sum = 0;
    for (let i = 0; i < 9; i++) sum += Number(d[i]) * w[i];
    sum += Math.floor((Number(d[8]) * 5) / 10);
    return (10 - (sum % 10)) % 10 === Number(d[9]);
  }
  window.isValidBizNo = isValidBizNo;

  // 번호나 업체명을 고치면 진위 확인을 다시 하도록 '다음 단계'를 잠금
  ['businessNumInput', 'companyNameInput'].forEach(id => {
    const el = document.getElementById(id);
    if (el) el.addEventListener('input', () => {
      const nb = document.getElementById('nextToFinalStepFromCompanyBtn');
      if (nb) nb.disabled = true;
    });
  });

  // 업체 정보 단계: 사업자번호 확인
  const checkBusinessBtn = document.getElementById('checkBusinessBtn');
  if (checkBusinessBtn) {
    checkBusinessBtn.onclick = async () => {
      const bNum = document.getElementById('businessNumInput').value;
      const cName = document.getElementById('companyNameInput').value;
      if (!cName || !bNum) return alert('정보를 모두 입력해주세요.');
      if (!isValidBizNo(bNum)) {
        document.getElementById('nextToFinalStepFromCompanyBtn').disabled = true;
        return alert('사업자등록번호가 올바르지 않아요. 숫자 10자리를 다시 확인해주세요.');
      }

      const originalText = checkBusinessBtn.innerText;
      checkBusinessBtn.disabled = true;
      checkBusinessBtn.innerText = '확인 중...';
      try {
        const { data, error } = await supabaseClient.functions.invoke('verify-business', {
          body: { businessNumber: bNum }
        });
        if (error || (data && data.error)) throw new Error((data && data.error) || error.message);

        if (!data.valid) {
          alert(data.message || '유효하지 않은 사업자등록번호입니다.');
          document.getElementById('nextToFinalStepFromCompanyBtn').disabled = true;
          return;
        }

        alert('사업자 정보가 확인되었습니다. (' + data.message + ')');
        document.getElementById('nextToFinalStepFromCompanyBtn').disabled = false;
      } catch (err) {
        alert('사업자 정보 확인에 실패했습니다: ' + err.message);
      } finally {
        checkBusinessBtn.disabled = false;
        checkBusinessBtn.innerText = originalText;
      }
    };
  }

  if (document.getElementById('nextToFinalStepFromCompanyBtn')) {
    document.getElementById('nextToFinalStepFromCompanyBtn').onclick = () => {
      if (signupState.oauthMode) {
        finishOAuthProfile(Object.assign(
          {
            company_name: document.getElementById('companyNameInput').value,
            business_reg_no: document.getElementById('businessNumInput').value
          },
          signupState.convertingType ? { user_type: 'company' } : {}
        ));
      } else {
        goToSignupStep3();
      }
    };
  }

  // 소셜 로그인(OAuth) 가입 마무리 또는 마이페이지에서의 공종 재선택 저장에 공용으로 사용
  async function finishOAuthProfile(extraFields) {
    const { data: { session } } = await supabaseClient.auth.getSession();
    if (!session || !session.user) return;
    const { error } = await supabaseClient
      .from('profiles')
      .update(extraFields)
      .eq('id', session.user.id);
    if (error) {
      alert('저장 중 문제가 발생했습니다: ' + error.message);
      return;
    }
    const returnToMyPage = signupState.returnToMyPage;
    const convertingType = signupState.convertingType;
    signupState.oauthMode = false;
    signupState.returnToMyPage = false;
    signupState.convertingType = false;
    closeAllModals();
    if (returnToMyPage) {
      alert(convertingType ? '회원 유형이 전환되었습니다.' : '공종 정보가 수정되었습니다.');
      await openMyPageModal();
      showMyPageView('Info');
    } else {
      alert('추가정보까지 등록이 완료되었습니다.');
      refreshAuthUI();
    }
  }

  // --- 마이페이지 ---
  const REQUEST_TYPE_LABELS = {
    demolition: '철거', waste: '폐기물 처리', restoration: '원상복구',
    electric: '전기 공사', pipe: '하수구·누수', manpower: '인력 지원'
  };
  const STATUS_LABELS = { pending: '접수 대기', payment_pending: '결제 대기', matched: '매칭 완료', completed: '완료', disputed: '분쟁 중', cancelled: '취소됨' };

  // '아무때나 3시간' 의뢰: 인력이 정해진 뒤 의뢰자가 시작 시각을 확정 (근로계약서에 시각이 들어가야 해서)
  async function confirmManpowerTime(r, userId) {
    const input = prompt('작업 시작 시각을 24시간 형식으로 입력해주세요. (예: 14:00)\n작업은 3시간 동안 진행됩니다.');
    if (input === null) return;
    const m = /^([01]?\d|2[0-3]):([0-5]\d)$/.exec(input.trim());
    if (!m) return alert('시각 형식이 올바르지 않습니다. 예: 14:00');
    const startMin = Number(m[1]) * 60 + Number(m[2]);
    if (startMin + 180 > 24 * 60) return alert('같은 날 안에 3시간 작업이 끝나도록 시작 시각을 정해주세요.');
    const fmt = (min) => String(Math.floor(min / 60)).padStart(2, '0') + ':' + String(min % 60).padStart(2, '0');
    const fields = { ...((r.payload && r.payload.fields) || {}), manpowerStartTime: fmt(startMin), manpowerEndTime: fmt(startMin + 180) };
    const { error } = await supabaseClient.from('work_requests').update({ payload: { ...(r.payload || {}), fields } }).eq('id', r.id);
    if (error) return alert('저장에 실패했습니다: ' + error.message);
    alert('작업 시각이 확정되었습니다. 이제 근로계약서를 확인할 수 있어요.');
    renderMyPageRequestHistory(userId);
  }

  async function renderMyPageRequestHistory(userId) {
    const historyBox = document.getElementById('myPageRequestHistory');
    if (!historyBox) return;
    const { data: requests } = await supabaseClient
      .from('work_requests')
      .select('id, request_type, status, created_at, payload')
      .eq('user_id', userId)
      .order('created_at', { ascending: false });

    historyBox.innerHTML = '';
    if (!requests || requests.length === 0) {
      historyBox.innerHTML = '<p style="font-size:13px; color:#6c6f76;">아직 신청한 요청이 없습니다.</p>';
      return;
    }
    requests.forEach(r => {
      const item = document.createElement('div');
      item.style.cssText = 'display:flex; justify-content:space-between; align-items:center; padding:10px; border:1px solid #ddd6c5; border-radius:8px; margin-bottom:8px;';
      const dateStr = new Date(r.created_at).toLocaleDateString('ko-KR');
      const rf = (r.payload && r.payload.fields) || {};
      const timeUnset = r.request_type === 'manpower' && rf.manpowerTimeSlot === '아무때나 3시간' && !rf.manpowerStartTime;
      const info = document.createElement('div');
      info.innerHTML = `
        <div style="font-size:13px; font-weight:700;">${REQUEST_TYPE_LABELS[r.request_type] || r.request_type}</div>
        <div style="font-size:12px; color:#6c6f76;">${dateStr} · ${STATUS_LABELS[r.status] || r.status}${timeUnset ? ' · ⏰ 작업 시각 미확정' : ''}</div>
      `;
      const chatBtn = document.createElement('button');
      chatBtn.type = 'button';
      chatBtn.innerText = '채팅하기';
      chatBtn.style.cssText = 'padding:6px 12px; font-size:12px; border-radius:6px; border:1px solid #1d3557; background:#ffffff; color:#1d3557; cursor:pointer; flex-shrink:0;';
      chatBtn.onclick = () => openChatModal(r.id, null, 'customer');
      chatBtn.dataset.chatRoom = r.id + '|';
      const actions = document.createElement('div');
      actions.style.cssText = 'display:flex; flex-direction:column; gap:6px;';
      actions.appendChild(chatBtn);
      if (timeUnset && ['payment_pending', 'matched', 'completed'].includes(r.status)) {
        const timeBtn = document.createElement('button');
        timeBtn.type = 'button';
        timeBtn.innerText = '작업 시각 확정';
        timeBtn.style.cssText = 'padding:6px 12px; font-size:12px; border-radius:6px; border:none; background:#ffb703; color:#23262b; font-weight:700; cursor:pointer; flex-shrink:0;';
        timeBtn.onclick = () => confirmManpowerTime(r, userId);
        actions.appendChild(timeBtn);
      }
      if (r.status === 'pending') {
        const offersBtn = document.createElement('button');
        offersBtn.type = 'button';
        offersBtn.innerText = '받은 제안 보기';
        offersBtn.style.cssText = 'padding:6px 12px; font-size:12px; border-radius:6px; border:1px solid #ff6a3d; background:#ffffff; color:#ff6a3d; cursor:pointer; flex-shrink:0;';
        offersBtn.onclick = () => openOffersView(r.id);
        actions.appendChild(offersBtn);
      } else if (r.status === 'payment_pending') {
        const payBtn = document.createElement('button');
        payBtn.type = 'button';
        payBtn.innerText = '결제하기';
        payBtn.style.cssText = 'padding:6px 12px; font-size:12px; border-radius:6px; border:none; background:#ff6a3d; color:#fff; font-weight:700; cursor:pointer; flex-shrink:0;';
        payBtn.onclick = () => startPayment(r.id);
        actions.appendChild(payBtn);
        const recheckBtn = document.createElement('button');
        recheckBtn.type = 'button';
        recheckBtn.innerText = '결제 확인';
        recheckBtn.style.cssText = 'padding:6px 12px; font-size:12px; border-radius:6px; border:1px solid #ff6a3d; background:#ffffff; color:#ff6a3d; cursor:pointer; flex-shrink:0;';
        recheckBtn.onclick = () => recheckPayments(r.id);
        actions.appendChild(recheckBtn);
      } else if (r.status === 'matched') {
        const refundBtn = document.createElement('button');
        refundBtn.type = 'button';
        refundBtn.innerText = '환불 요청';
        refundBtn.style.cssText = 'padding:6px 12px; font-size:12px; border-radius:6px; border:1px solid #6c6f76; background:#ffffff; color:#23262b; cursor:pointer; flex-shrink:0;';
        refundBtn.onclick = () => requestRefundFlow(r.id);
        actions.appendChild(refundBtn);
      } else if (r.status === 'completed') {
        const reviewBtn = document.createElement('button');
        reviewBtn.type = 'button';
        reviewBtn.innerText = '후기 남기기';
        reviewBtn.style.cssText = 'padding:6px 12px; font-size:12px; border-radius:6px; border:none; background:#ffb703; color:#23262b; font-weight:700; cursor:pointer; flex-shrink:0;';
        reviewBtn.onclick = () => openReviewModal(r.id);
        actions.appendChild(reviewBtn);
      }
      item.appendChild(info);
      item.appendChild(actions);
      historyBox.appendChild(item);
    });
  }

  // 환불 요청: 전액/부분. 관리자 검토 후 처리되며, 이 화면은 요청만 남긴다(PG 취소는 서버가 함).
  async function requestRefundFlow(requestId) {
    const { data: pays, error } = await supabaseClient.from('payments')
      .select('payment_id, status, paid_amount, refunded_amount, pay_method')
      .eq('request_id', requestId).in('status', ['paid', 'partially_refunded']).order('created_at', { ascending: false }).limit(1);
    if (error || !pays || !pays.length) { alert('환불할 수 있는 결제가 없습니다. 고객센터로 문의해주세요.'); return; }
    const pay = pays[0];
    const max = Math.max(0, (pay.paid_amount || 0) - (pay.refunded_amount || 0));
    if (max <= 0) { alert('이미 전액 환불된 결제입니다.'); return; }
    const amountRaw = window.prompt(`환불 요청 금액을 입력하세요 (최대 ${formatWon(max)}, 숫자만)`, String(max));
    if (amountRaw === null) return;
    if (!/^[0-9][0-9,]*$/.test(amountRaw.trim())) { alert('금액은 숫자로만 입력해주세요.'); return; }
    const amount = parseInt(amountRaw.replace(/,/g, ''), 10);
    if (!(amount >= 1 && amount <= max)) { alert(`환불 금액은 1원 이상 ${formatWon(max)} 이하로 입력해주세요.`); return; }
    const reason = window.prompt('환불 사유를 입력해주세요', '');
    if (reason === null) return;
    if (reason.trim().length < 2) { alert('환불 사유를 입력해주세요.'); return; }
    const { error: rErr } = await supabaseClient.rpc('request_refund', { p_payment_id: pay.payment_id, p_amount: amount, p_reason: reason.trim() });
    if (rErr) {
      alert(rErr.code === 'PGRST202' ? '온라인 환불 요청은 아직 준비 중입니다. 고객센터로 문의해주세요.' : '환불 요청에 실패했습니다: ' + rErr.message);
      return;
    }
    alert('환불 요청이 접수되었습니다. 관리자가 확인한 뒤 처리 결과를 알려드립니다.'
      + (pay.pay_method === 'VIRTUAL_ACCOUNT' ? '\n가상계좌 결제는 환불받을 계좌 확인이 필요해 고객센터에서 따로 연락드립니다. 계좌번호를 채팅에 남기지 마세요.' : ''));
  }

  // 사진 확대보기
  window.openLightbox = function(url) {
    const box = document.getElementById('photoLightbox');
    const img = document.getElementById('photoLightboxImg');
    if (!box || !img) return;
    img.src = url;
    box.style.display = 'flex';
  };
  window.closeLightbox = function() {
    const box = document.getElementById('photoLightbox');
    if (box) box.style.display = 'none';
  };

  const LOCATION_FIELD_MAP = {
    demolition: 'demoLocation', waste: 'wasteLocation', restoration: 'restoreLocation',
    electric: 'electricLocation', pipe: 'pipeLocation', manpower: 'manpowerLocation'
  };
  const DETAIL_NOTE_FIELD_MAP = {
    demolition: 'demoDetailNote', waste: 'wasteDetailNote', restoration: 'restoreDetailNote',
    electric: 'electricDetailNote', pipe: 'pipeDetailNote', manpower: 'manpowerDetailNote'
  };

  // 신청서 필드 id → 한글 라벨
  const FIELD_LABEL_MAP = {
    manpowerLocation: '현장 위치', manpowerCompanyName: '업체명/성함', manpowerCompanyContact: '업체 연락처',
    manpowerManagerName: '현장 담당자', manpowerManagerContact: '담당자 연락처', manpowerStartDate: '작업 시작일',
    manpowerWorkDays: '작업 일수(일)', manpowerStartTime: '작업 시작 시간', manpowerEndTime: '작업 종료 시간',
    manpowerDetailNote: '상세 요청사항', manpowerTimeSlot: '작업 시간대',
    demoLocation: '현장 위치', demoArea: '평수(평)', demoHeight: '층고(m)', demoFloor: '현장 층수',
    demoDate: '작업 희망 날짜', demoDetailNote: '상세 요청사항',
    restoreLocation: '현장 위치', restoreArea: '평수(평)', restoreHeight: '층고(m)', restoreFloor: '현장 층수',
    restoreDate: '작업 희망 날짜', restoreDetailNote: '상세 요청사항',
    wasteLocation: '현장 위치', wasteDate: '수거 희망 날짜', wasteVolume: '예상 분량', wasteDetailNote: '상세 요청사항',
    electricLocation: '현장 위치', electricArea: '평수(평)', electricHeight: '층고(m)', electricFloor: '현장 층수',
    electricDate: '작업 희망 날짜', electricDetailNote: '상세 요청사항',
    pipeLocation: '현장 위치', pipeFloor: '현장 층수', pipeDate: '작업 희망 날짜', pipeDetailNote: '상세 요청사항'
  };

  // 선택형 항목(체크박스/토글) 그룹 id → 한글 라벨
  const SELECTION_LABEL_MAP = {
    elevator: '엘리베이터 사용', parking: '주차 가능 여부',
    'meal-btn': '중식 제공 여부', 'break-btn': '휴게공간 여부',
    'demo-type-btn': '철거 범위', 'demo-env-btn': '현장 환경',
    'restore-type-btn': '복구 범위', restoreMode: '진행 방식',
    restoreOption: '원상복구', restoreScope: '복구 항목',
    'waste-type-btn': '폐기물 종류',
    'electric-type-btn': '전기 공사 종류', 'electric-env-btn': '현장 환경',
    'pipe-type-btn': '배관 공사 종류', 'pipe-spot-btn': '누수 위치', 'pipe-env-btn': '현장 환경'
  };

  function timeAgo(dateStr) {
    const diffMs = Date.now() - new Date(dateStr).getTime();
    const mins = Math.floor(diffMs / 60000);
    if (mins < 60) return `${mins}분 전`;
    const hours = Math.floor(mins / 60);
    if (hours < 24) return `${hours}시간 전`;
    return `${Math.floor(hours / 24)}일 전`;
  }

  // 인력 모집 공고(서버가 확정한 조건). 서버에 공고 기능이 없으면 null → 예전 화면 그대로
  async function loadManpowerPostings(ids) {
    if (!ids || !ids.length) return {};
    const { data, error } = await supabaseClient.from('manpower_postings')
      .select('request_id, version, items, work_days, time_slot, start_time, end_time, work_hours').in('request_id', ids);
    if (error) return null;
    const m = {};
    (data || []).forEach(p => { m[p.request_id] = p; });
    return m;
  }
  function postingRowsHtml(p) {
    const row = (k, v) => `<div style="display:flex; justify-content:space-between; padding:5px 0; border-bottom:1px solid #f0ece2; font-size:12px;"><span style="color:#6c6f76;">${k}</span><span style="color:#23262b; text-align:right; max-width:65%;">${v}</span></div>`;
    const time = p.start_time ? `${String(p.start_time).slice(0, 5)}~${String(p.end_time).slice(0, 5)}` : '시작 시각 추후 확정';
    return row('근무 조건', `${esc(p.time_slot)} · ${time} · ${Number(p.work_hours)}시간 · ${p.work_days}일`)
      + p.items.map(i => row('모집 작업', `${esc(i.name)} × ${i.count}명 · 1일 인건비 ${formatWon(i.labor_wage)} (고정)`)).join('');
  }

  // --- 새 의뢰 둘러보기 (업체/작업자) ---
  async function renderMyPageBrowseList(userId, myProfile) {
    const box = document.getElementById('myPageBrowseList');
    if (!box) return;
    box.innerHTML = '<p style="font-size:13px; color:#6c6f76;">불러오는 중...</p>';

    let query = supabaseClient.from('work_requests').select('*').eq('status', 'pending').order('created_at', { ascending: false });
    if (myProfile.user_type === 'company') {
      if (myProfile.specialties && myProfile.specialties.length) {
        const specs = new Set(myProfile.specialties);
        if (specs.has('restoration')) specs.add('demolition'); // 원상복구는 철거 옵션으로 통합됨
        query = query.in('request_type', Array.from(specs));
      } else {
        query = query.neq('request_type', 'manpower');
      }
    } else if (myProfile.user_type === 'worker') {
      query = query.eq('request_type', 'manpower');
    }
    const { data: requests } = await query;
    const postingMap = await loadManpowerPostings((requests || []).filter(r => r.request_type === 'manpower').map(r => r.id));

    const { data: myOffers } = await supabaseClient.from('offers').select('request_id').eq('company_id', userId);
    const appliedIds = new Set((myOffers || []).map(o => o.request_id));

    box.innerHTML = '';
    if (!requests || requests.length === 0) {
      box.innerHTML = '<p style="font-size:13px; color:#6c6f76;">지금은 지원 가능한 의뢰가 없습니다.</p>';
      return;
    }

    requests.forEach(r => {
      const fields = (r.payload && r.payload.fields) || {};
      const selections = (r.payload && r.payload.selections) || {};
      const locationField = LOCATION_FIELD_MAP[r.request_type];
      const noteField = DETAIL_NOTE_FIELD_MAP[r.request_type];
      const location = (locationField && fields[locationField]) || '위치 정보 없음';
      const note = (noteField && fields[noteField]) || '';
      const photoCount = (r.photo_urls && r.photo_urls.length) || 0;
      const alreadyApplied = appliedIds.has(r.id);

      const detailRows = Object.entries(fields)
        .filter(([k, v]) => v !== '' && v !== null && v !== undefined && k !== locationField && k !== noteField && k !== 'manpowerItemsJson')
        .map(([k, v]) => `<div style="display:flex; justify-content:space-between; padding:5px 0; border-bottom:1px solid #f0ece2; font-size:12px;"><span style="color:#6c6f76;">${FIELD_LABEL_MAP[k] || k}</span><span style="color:#23262b; text-align:right; max-width:65%;">${v}</span></div>`)
        .join('');
      let itemsRows = '';
      const posting = (r.request_type === 'manpower' && postingMap) ? postingMap[r.id] : null;
      const mpNoPosting = r.request_type === 'manpower' && postingMap && !posting;
      if (posting) itemsRows = postingRowsHtml(posting);
      else try {
        const its = JSON.parse(fields.manpowerItemsJson || '[]');
        itemsRows = its.map(i => `<div style="display:flex; justify-content:space-between; padding:5px 0; border-bottom:1px solid #f0ece2; font-size:12px;"><span style="color:#6c6f76;">요청 인력</span><span style="color:#23262b; text-align:right; max-width:65%;">${i.name} × ${i.count}명 · ${i.labor_wage != null ? `1일 인건비 ${Number(i.labor_wage).toLocaleString()}원` : `1인 ${Number(i.worker_wage != null ? i.worker_wage : i.unit_wage).toLocaleString()}원`}</span></div>`).join('');
      } catch (e) { /* 이전 형식의 요청은 무시 */ }
      const selectionRows = Object.entries(selections)
        .map(([k, v]) => `<div style="display:flex; justify-content:space-between; padding:5px 0; border-bottom:1px solid #f0ece2; font-size:12px;"><span style="color:#6c6f76;">${SELECTION_LABEL_MAP[k] || k}</span><span style="color:#23262b; text-align:right; max-width:65%;">${(v || []).join(', ')}</span></div>`)
        .join('');

      const card = document.createElement('div');
      card.style.cssText = 'border:1px solid #ddd6c5; border-radius:14px; padding:16px; margin-bottom:14px; background:#fff;';
      card.innerHTML = `
        <div style="display:flex; justify-content:space-between; align-items:flex-start;">
          <div>
            <div style="font-size:14px; font-weight:700; color:#23262b;">${REQUEST_TYPE_LABELS[r.request_type] || r.request_type}</div>
            <div style="font-size:12px; color:#6c6f76; margin-top:4px;">📍 ${location}</div>
          </div>
          <div style="font-size:11px; color:#6c6f76;">${timeAgo(r.created_at)}</div>
        </div>
        ${note ? `<div style="font-size:12.5px; color:#23262b; margin-top:10px; background:#f0ece2; padding:8px 10px; border-radius:8px;">${note}</div>` : ''}
        <div style="display:flex; gap:14px; margin-top:10px; font-size:12px; color:#6c6f76;">
          <span>📷 사진 ${photoCount}장</span>
        </div>
        <button type="button" data-toggle-browse-detail="${r.id}" style="width:100%; margin-top:10px; padding:9px; border-radius:8px; border:1px solid #1d3557; background:#fff; color:#1d3557; font-weight:700; font-size:12.5px; cursor:pointer;">상세보기</button>
        <div class="browse-detail-${r.id}" style="display:none; margin-top:10px; padding-top:10px; border-top:1px dashed #ddd6c5;">
          ${itemsRows}${detailRows}${selectionRows}
          <div class="browse-photos-${r.id}" style="display:grid; grid-template-columns:repeat(4, 1fr); gap:6px; margin-top:10px;"></div>
        </div>
        <div class="offer-form-${r.id}" style="display:none; margin-top:12px; padding-top:12px; border-top:1px dashed #ddd6c5;">
          ${posting ? `
          <div class="mp-fixed-note" style="font-size:12px; color:#1d3557; background:#eef3f8; padding:8px 10px; border-radius:8px; margin-bottom:8px;">공고에 적힌 금액·조건 그대로 지원합니다. 금액은 입력하지 않으며, 결제와 정산도 이 공고 금액으로 계산됩니다. 일정·조건은 채팅으로 확인하세요.</div>
          ${posting.items.length > 1 ? `<div class="input-group"><select id="offerItem-${r.id}">${posting.items.map(i => `<option value="${esc(i.key)}">${esc(i.name)} · 1일 ${formatWon(i.labor_wage)}</option>`).join('')}</select></div>` : ''}
          <div class="input-group">
            <textarea id="offerNote-${r.id}" rows="2" placeholder="일정·조건 관련 메모 (금액 협상 없음)"></textarea>
          </div>` : `
          <div class="input-group">
            <input type="text" inputmode="numeric" id="offerPrice-${r.id}" placeholder="공사 계약 금액 (원, 숫자만 · 예: 850000)">
          </div>
          <div class="input-group">
            <input type="text" id="offerDate-${r.id}" placeholder="작업 가능일 (예: 이번 주 목요일)">
          </div>
          <div class="input-group">
            <textarea id="offerNote-${r.id}" rows="2" placeholder="고객에게 남길 메모"></textarea>
          </div>`}
          <button type="button" data-submit-offer="${r.id}" data-mp="${posting ? '1' : ''}" class="btn btn-primary login-submit" style="margin-top:5px;">지원 제출하기</button>
        </div>
        <button type="button" data-toggle-offer="${r.id}" style="width:100%; margin-top:12px; padding:11px; border-radius:8px; border:none; background:${(alreadyApplied || mpNoPosting) ? '#e2e8f0' : 'var(--hazard)'}; color:${(alreadyApplied || mpNoPosting) ? '#334155' : '#fff'}; font-weight:700; font-size:13px; cursor:pointer;" ${(alreadyApplied || mpNoPosting) ? 'disabled' : ''}>
          ${alreadyApplied ? '지원 완료' : (mpNoPosting ? '모집 조건 확정 전' : '지원하기')}
        </button>
      `;
      box.appendChild(card);
    });

    box.querySelectorAll('[data-toggle-browse-detail]').forEach(btn => {
      btn.addEventListener('click', async () => {
        const id = btn.dataset.toggleBrowseDetail;
        const detail = box.querySelector('.browse-detail-' + id);
        if (!detail) return;
        detail.style.display = detail.style.display === 'none' ? 'block' : 'none';
        if (detail.style.display !== 'block') return;

        const photosBox = box.querySelector('.browse-photos-' + id);
        if (!photosBox || photosBox.dataset.loaded === '1') return;
        const req = requests.find(x => x.id === id);
        const paths = (req && req.photo_urls) || [];
        if (paths.length === 0) return;
        photosBox.dataset.loaded = '1';

        const { data: signed, error } = await supabaseClient.storage.from('work-photos').createSignedUrls(paths, 3600);
        if (error || !signed) return;
        photosBox.innerHTML = signed
          .filter(s => s.signedUrl)
          .map(s => `<img src="${s.signedUrl}" onclick="window.openLightbox('${s.signedUrl}')" style="width:100%; aspect-ratio:1; object-fit:cover; border-radius:8px; border:1px solid #ddd6c5; cursor:zoom-in;">`)
          .join('');
      });
    });

    box.querySelectorAll('[data-toggle-offer]').forEach(btn => {
      btn.addEventListener('click', () => {
        const id = btn.dataset.toggleOffer;
        const form = box.querySelector('.offer-form-' + id);
        if (form) form.style.display = form.style.display === 'none' ? 'block' : 'none';
      });
    });

    box.querySelectorAll('[data-submit-offer]').forEach(btn => {
      btn.addEventListener('click', async () => {
        const id = btn.dataset.submitOffer;
        if (btn.dataset.mp === '1') {
          // 인력: 금액 없이 공고 조건으로 지원 (서버가 금액 입력을 거부·무시)
          const itemSel = document.getElementById('offerItem-' + id);
          const noteEl = document.getElementById('offerNote-' + id);
          btn.disabled = true;
          const { error: mpErr } = await supabaseClient.from('offers').insert({
            request_id: id, company_id: userId, note: noteEl ? noteEl.value : '', posting_item_key: itemSel ? itemSel.value : null
          });
          btn.disabled = false;
          if (mpErr) { alert('지원 제출에 실패했습니다: ' + mpErr.message); return; }
          alert('지원이 제출되었습니다. 의뢰인이 선택하면 알려드릴게요.');
          renderMyPageBrowseList(userId, myProfile);
          renderMyPageMyOffers(userId);
          return;
        }
        const priceRaw = document.getElementById('offerPrice-' + id).value.trim();
        const date = document.getElementById('offerDate-' + id).value;
        const note = document.getElementById('offerNote-' + id).value;
        if (!priceRaw) { alert('제시 견적가를 입력해주세요.'); return; }
        // 결제 금액은 이 정수 값(price_amount)만 사용합니다. "85만원" 같은 글자 해석은 하지 않습니다.
        if (!/^[0-9][0-9,]*$/.test(priceRaw)) { alert('견적가는 원 단위 숫자로만 입력해주세요. (예: 850000)'); return; }
        const priceAmount = parseInt(priceRaw.replace(/,/g, ''), 10);
        if (!Number.isSafeInteger(priceAmount) || priceAmount < 1000 || priceAmount > 100000000) {
          alert('견적가는 1,000원 이상 1억원 이하로 입력해주세요.'); return;
        }
        const price = formatWon(priceAmount);

        const originalText = btn.innerText;
        btn.disabled = true;
        btn.innerText = '제출 중...';
        const { error } = await supabaseClient.from('offers').insert({
          request_id: id, company_id: userId, price, price_amount: priceAmount, available_date: date, note
        });
        btn.disabled = false;
        btn.innerText = originalText;
        if (error) { alert('지원 제출에 실패했습니다: ' + error.message); return; }
        alert('지원이 제출되었습니다.');
        renderMyPageBrowseList(userId, myProfile);
        renderMyPageMyOffers(userId);
      });
    });
  }

  // --- 내 지원 현황 (업체/작업자) ---
  const OFFER_STATUS_LABELS = { pending: '응답 대기', selected: '선택됨', rejected: '선택 안 됨' };

  async function renderMyPageMyOffers(userId) {
    const box = document.getElementById('myPageMyOffersList');
    if (!box) return;
    box.innerHTML = '<p style="font-size:13px; color:#6c6f76;">불러오는 중...</p>';

    let { data: offers, error: offersErr } = await supabaseClient
      .from('offers')
      .select('id, request_id, price, available_date, note, status, created_at, posting_item_key, posting_version')
      .eq('company_id', userId)
      .order('created_at', { ascending: false });
    if (offersErr) {
      ({ data: offers } = await supabaseClient
        .from('offers')
        .select('id, request_id, price, available_date, note, status, created_at')
        .eq('company_id', userId)
        .order('created_at', { ascending: false }));
    }

    if (!offers || offers.length === 0) {
      box.innerHTML = '<p style="font-size:13px; color:#6c6f76;">아직 지원한 의뢰가 없습니다.</p>';
      return;
    }

    const requestIds = [...new Set(offers.map(o => o.request_id))];
    const { data: requests } = await supabaseClient.from('work_requests').select('id, request_type, status, payload, user_id').in('id', requestIds);
    const requestMap = {};
    (requests || []).forEach(r => requestMap[r.id] = r);

    const employerIds = [...new Set((requests || []).map(r => r.user_id))];
    const { data: employers } = await supabaseClient.from('profiles').select('id, phone, company_name').in('id', employerIds);
    const employerMap = {};
    (employers || []).forEach(e => employerMap[e.id] = e);

    const { data: myProfile } = await supabaseClient.from('profiles').select('phone, company_name, user_type').eq('id', userId).maybeSingle();
    const myPostingMap = await loadManpowerPostings((requests || []).filter(r => r.request_type === 'manpower').map(r => r.id)) || {};

    box.innerHTML = '';
    offers.forEach(o => {
      const req = requestMap[o.request_id] || {};
      const posting = myPostingMap[o.request_id];
      const postedItem = posting ? (posting.items || []).find(i => i.key === o.posting_item_key) : null;
      const dateStr = new Date(o.created_at).toLocaleDateString('ko-KR');
      const card = document.createElement('div');
      card.style.cssText = 'border:1px solid #ddd6c5; border-radius:12px; padding:14px; margin-bottom:10px; background:#fff;';
      card.innerHTML = `
        <div style="display:flex; justify-content:space-between; align-items:center;">
          <div style="font-size:14px; font-weight:700; color:#23262b;">${REQUEST_TYPE_LABELS[req.request_type] || req.request_type || '-'}</div>
          <span style="font-size:11px; font-weight:700; color:${o.status === 'selected' ? '#fff' : '#6c6f76'}; background:${o.status === 'selected' ? '#ff6a3d' : '#f0ece2'}; padding:3px 9px; border-radius:999px;">${OFFER_STATUS_LABELS[o.status] || o.status}</span>
        </div>
        <div style="font-size:12px; color:#6c6f76; margin-top:4px;">${dateStr} · ${postedItem ? `공고 금액 1일 ${formatWon(postedItem.labor_wage)} (고정)` : `제시가 ${o.price || '-'} · 가능일 ${o.available_date || '-'}`}</div>
      `;
      if (posting && o.status === 'pending' && o.posting_version != null && o.posting_version < posting.version) {
        const re = document.createElement('div');
        re.style.cssText = 'margin-top:10px; padding:9px 10px; border-radius:8px; background:#fff4e5; font-size:12px; color:#8a4b00;';
        re.innerHTML = '모집 조건이 바뀌었습니다. 바뀐 조건을 확인하고 동의해야 선택될 수 있어요.<br>' + postingRowsHtml(posting);
        const reBtn = document.createElement('button');
        reBtn.type = 'button';
        reBtn.innerText = '바뀐 조건에 동의하기';
        reBtn.style.cssText = 'width:100%; margin-top:8px; padding:9px; border-radius:8px; border:none; background:#ff6a3d; color:#fff; font-weight:700; font-size:12.5px; cursor:pointer;';
        reBtn.onclick = async () => {
          if (!window.confirm('바뀐 모집 조건으로 지원을 유지할까요?')) return;
          const { error: reErr } = await supabaseClient.rpc('reconfirm_manpower_application', { p_offer_id: o.id });
          if (reErr) { alert('동의 처리에 실패했습니다: ' + reErr.message); return; }
          alert('바뀐 조건에 동의했습니다.');
          renderMyPageMyOffers(userId);
        };
        re.appendChild(reBtn);
        card.appendChild(re);
      }
      if (o.status === 'selected' || o.status === 'pending') {
        // 선택 전에도 의뢰인과 일정·조건 확인 대화 가능 (참여자 확인은 서버)
        const chatBtn = document.createElement('button');
        chatBtn.type = 'button';
        chatBtn.innerText = '고객과 채팅하기';
        chatBtn.style.cssText = 'width:100%; margin-top:10px; padding:9px; border-radius:8px; border:1px solid #1d3557; background:#fff; color:#1d3557; font-weight:700; font-size:12.5px; cursor:pointer;';
        chatBtn.onclick = () => openChatModal(o.request_id, o.id, 'company', '고객과 채팅');
        chatBtn.dataset.chatRoom = o.request_id + '|' + o.id;
        card.appendChild(chatBtn);
      }
      if (o.status === 'selected') {

        if (req.request_type === 'manpower') {
          const employer = employerMap[req.user_id] || {};
          const docRow = document.createElement('div');
          docRow.style.cssText = 'display:flex; gap:8px; margin-top:8px;';

          const contractBtn = document.createElement('button');
          contractBtn.type = 'button';
          contractBtn.innerText = '근로계약서';
          contractBtn.style.cssText = 'flex:1; padding:9px; border-radius:8px; border:1px solid #ffb703; background:#fff; color:#8a6d00; font-weight:700; font-size:12px; cursor:pointer;';
          contractBtn.onclick = () => {
            const rf = (req.payload && req.payload.fields) || {};
            if (rf.manpowerTimeSlot === '아무때나 3시간' && !rf.manpowerStartTime) {
              alert('작업 시작 시각이 아직 확정되지 않았습니다. 의뢰하신 분이 시각을 확정하면 근로계약서를 확인할 수 있어요.');
              return;
            }
            openLaborDocument('contract', o, req, employer, myProfile);
          };
          docRow.appendChild(contractBtn);

          if (req.status === 'completed') {
            const payslipBtn = document.createElement('button');
            payslipBtn.type = 'button';
            payslipBtn.innerText = '임금명세서';
            payslipBtn.style.cssText = 'flex:1; padding:9px; border-radius:8px; border:1px solid #ffb703; background:#fff; color:#8a6d00; font-weight:700; font-size:12px; cursor:pointer;';
            payslipBtn.onclick = () => openLaborDocument('payslip', o, req, employer, myProfile);
            docRow.appendChild(payslipBtn);
          }

          card.appendChild(docRow);
        }
      }
      box.appendChild(card);
    });
  }

  // --- 근로계약서 / 임금명세서 (인쇄용 문서 생성) ---
  function openLaborDocument(docType, offer, request, employer, worker) {
    const fields = (request.payload && request.payload.fields) || {};
    const location = fields.manpowerLocation || '-';
    const startDate = fields.manpowerStartDate || '-';
    const workDays = fields.manpowerWorkDays || '-';
    const startTime = fields.manpowerStartTime || '-';
    const endTime = fields.manpowerEndTime || '-';

    const employerName = employer.company_name || employer.phone || '-';
    const employerContact = employer.phone || '-';
    const workerName = worker.company_name || worker.phone || '-';
    const workerContact = worker.phone || '-';
    const today = new Date().toLocaleDateString('ko-KR');

    let title, bodyHtml;

    if (docType === 'contract') {
      title = '일용직 근로계약서';
      bodyHtml = `
        <p>${employerName}(이하 "사업주")과(와) ${workerName}(이하 "근로자")은(는) 다음과 같이 근로계약을 체결한다.</p>
        <table>
          <tr><th>근무 장소</th><td>${location}</td></tr>
          <tr><th>업무 내용</th><td>${REQUEST_TYPE_LABELS[request.request_type] || request.request_type}</td></tr>
          <tr><th>근로 시작일</th><td>${startDate}</td></tr>
          <tr><th>근로 일수</th><td>${workDays}일</td></tr>
          <tr><th>근로 시간</th><td>${startTime} ~ ${endTime}</td></tr>
          <tr><th>임금(1인 기준)</th><td>${offer.price || '-'}</td></tr>
          <tr><th>임금 지급일</th><td>작업 종료 후 당일 (근로자와 협의 시 익일)</td></tr>
          <tr><th>지급 방법</th><td>근로자 명의 계좌로 직접 송금</td></tr>
        </table>
        <p style="margin-top:24px; font-size:12px; color:#555;">
          ※ 본 계약서는 3D해결사 플랫폼을 통해 매칭된 작업 건에 대해 자동 생성되었습니다.<br>
          ※ 4대보험, 산재보험 등 법정 사항은 관련 법령에 따라 사업주가 별도 이행합니다.
        </p>
        <div class="sign-row">
          <div><div>사업주: ${employerName}</div><div>연락처: ${employerContact}</div><div style="margin-top:30px;">(서명 또는 인)</div></div>
          <div><div>근로자: ${workerName}</div><div>연락처: ${workerContact}</div><div style="margin-top:30px;">(서명 또는 인)</div></div>
        </div>
      `;
    } else {
      title = '임금명세서';
      bodyHtml = `
        <table>
          <tr><th>지급 대상</th><td>${workerName} (${workerContact})</td></tr>
          <tr><th>지급자(사업주)</th><td>${employerName}</td></tr>
          <tr><th>근무 장소</th><td>${location}</td></tr>
          <tr><th>업무 내용</th><td>${REQUEST_TYPE_LABELS[request.request_type] || request.request_type}</td></tr>
          <tr><th>근로 일수</th><td>${workDays}일</td></tr>
          <tr><th>임금 지급일</th><td>${today}</td></tr>
        </table>
        <table style="margin-top:16px;">
          <tr><th>지급 항목</th><th>금액</th></tr>
          <tr><td>기본급(1인 기준)</td><td>${offer.price || '-'}</td></tr>
          <tr><td>공제액</td><td>- (세금 공제는 별도 정산)</td></tr>
          <tr style="font-weight:bold;"><td>실지급액</td><td>${offer.price || '-'}</td></tr>
        </table>
        <p style="margin-top:24px; font-size:12px; color:#555;">
          ※ 본 명세서는 3D해결사 플랫폼을 통해 자동 생성되었으며, 세금(갑근세 등) 공제는 포함되어 있지 않습니다. 정확한 세액은 사업주와 별도 확인해주세요.
        </p>
      `;
    }

    const html = `
      <!doctype html><html lang="ko"><head><meta charset="utf-8"><title>${title}</title>
      <style>
        body { font-family: 'Noto Sans KR', sans-serif; padding: 40px; color: #23262b; max-width: 700px; margin: 0 auto; }
        h1 { font-size: 22px; text-align: center; margin-bottom: 30px; }
        table { width: 100%; border-collapse: collapse; margin-top: 10px; }
        th, td { border: 1px solid #ccc; padding: 10px; font-size: 13px; text-align: left; }
        th { background: #f0ece2; width: 140px; }
        .sign-row { display: flex; justify-content: space-between; margin-top: 50px; font-size: 13px; gap: 40px; }
        .print-btn { display: block; margin: 0 auto 20px; padding: 10px 20px; font-size: 14px; cursor: pointer; }
        @media print { .print-btn { display: none; } }
      </style></head>
      <body>
        <button class="print-btn" onclick="window.print()">🖨 인쇄 / PDF로 저장</button>
        <h1>${title}</h1>
        ${bodyHtml}
      </body></html>
    `;

    const win = window.open('', '_blank');
    if (win) { win.document.write(html); win.document.close(); }
    else { alert('팝업이 차단되었습니다. 브라우저 팝업 차단을 해제해주세요.'); }
  }

  // --- 받은 제안 (고객) ---
  let currentOffersRequestId = null;

  async function openOffersView(requestId) {
    currentOffersRequestId = requestId;
    showMyPageView('Offers');
    await renderMyPageOffersList(requestId);
  }

  const closeRecruitBtn = document.getElementById('closeRecruitBtn');
  if (closeRecruitBtn) {
    closeRecruitBtn.onclick = () => {
      if (currentOffersRequestId) closeRecruitment(currentOffersRequestId);
    };
  }


  // ===== 업체 상세 프로필 / 평점·후기 =====
  const esc = s => String(s == null ? '' : s).replace(/[&<>"']/g, ch => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[ch]));
  const starsText = n => { const r = Math.max(0, Math.min(5, Math.round(n))); return '★'.repeat(r) + '☆'.repeat(5 - r); };

  async function fetchRatingMap(ids) {
    const map = {};
    if (!ids || !ids.length) return map;
    const { data } = await supabaseClient.from('reviews').select('reviewee_id, rating').in('reviewee_id', ids);
    (data || []).forEach(r => {
      const m = map[r.reviewee_id] || (map[r.reviewee_id] = { sum: 0, count: 0 });
      m.sum += r.rating; m.count++;
    });
    Object.values(map).forEach(m => { m.avg = m.sum / m.count; });
    return map;
  }
  function ratingHtml(m) {
    return (m && m.count)
      ? `<span style="color:#ffb703;">★</span> <b>${m.avg.toFixed(1)}</b> <span style="color:#6c6f76;">(후기 ${m.count}개)</span>`
      : '<span style="color:#6c6f76;">아직 후기가 없어요</span>';
  }
  function specialtyTags(list) {
    return (Array.isArray(list) ? list : []).map(k => `<span class="rv-tag">${esc(REQUEST_TYPE_LABELS[k] || k)}</span>`).join('');
  }

  function openOverlay(id) { const el = document.getElementById(id); if (el) el.classList.remove('rv-hidden'); }
  function closeOverlay(id) { const el = document.getElementById(id); if (el) el.classList.add('rv-hidden'); }
  ['companyDetailOverlay', 'reviewOverlay'].forEach(id => {
    const el = document.getElementById(id);
    if (el) el.addEventListener('click', e => { if (e.target === el) closeOverlay(id); });
  });
  const cdClose = document.getElementById('companyDetailClose');
  if (cdClose) cdClose.onclick = () => closeOverlay('companyDetailOverlay');
  const rvClose = document.getElementById('reviewClose');
  if (rvClose) rvClose.onclick = () => closeOverlay('reviewOverlay');

  async function openCompanyDetail(companyId) {
    const body = document.getElementById('companyDetailBody');
    if (!body) return;
    body.innerHTML = '<p class="rv-empty">불러오는 중...</p>';
    openOverlay('companyDetailOverlay');
    const { data: p } = await supabaseClient.from('profiles')
      .select('id, user_type, company_name, phone, intro, specialties, worker_types, career_years, certifications, equipment, service_area, portfolio_photos')
      .eq('id', companyId).maybeSingle();
    if (!p) { body.innerHTML = '<p class="rv-empty">정보를 불러오지 못했어요.</p>'; return; }
    const { data: reviews } = await supabaseClient.from('reviews')
      .select('rating, comment, created_at').eq('reviewee_id', companyId).order('created_at', { ascending: false }).limit(30);
    const list = reviews || [];
    const avg = list.length ? list.reduce((a, r) => a + r.rating, 0) / list.length : 0;
    const title = document.getElementById('companyDetailTitle');
    const name = p.company_name || (p.user_type === 'worker' ? '작업자' : '업체');
    if (title) title.innerText = name;
    const wt = Array.isArray(p.worker_types) ? p.worker_types.join(', ') : (p.worker_types || '');
    const rows = [
      ['활동 지역', p.service_area], ['경력', p.career_years ? p.career_years + '년' : ''],
      ['직종', wt], ['보유 자격증', p.certifications], ['보유 장비', p.equipment]
    ].filter(r => r[1]).map(r => `<div class="rv-row"><span>${r[0]}</span><span>${esc(r[1])}</span></div>`).join('');
    const photos = (Array.isArray(p.portfolio_photos) ? p.portfolio_photos : []).filter(Boolean);
    body.innerHTML = `
      <div class="rv-card">
        <div class="rv-name">${esc(name)}</div>
        <div class="rv-sub">${list.length ? `<span style="color:#ffb703;">★</span> <b>${avg.toFixed(1)}</b> · 후기 ${list.length}개` : '아직 후기가 없어요'}</div>
        ${p.intro ? `<div style="font-size:13px; color:#23262b; margin-top:10px;">${esc(p.intro)}</div>` : ''}
        ${(Array.isArray(p.specialties) && p.specialties.length) ? `<div class="rv-tags">${specialtyTags(p.specialties)}</div>` : ''}
      </div>
      ${rows ? `<div class="rv-card">${rows}</div>` : ''}
      ${photos.length ? `<div class="rv-card"><div class="rv-name" style="font-size:14px;">작업 사진</div><div class="rv-photos">${photos.map(u => `<img src="${esc(u)}" alt="작업 사진" data-lightbox="${esc(u)}">`).join('')}</div></div>` : ''}
      <div class="rv-card">
        <div class="rv-name" style="font-size:14px;">후기</div>
        ${list.length ? list.map(r => `
          <div class="rv-review">
            <div class="rv-stars">${starsText(r.rating)}</div>
            ${r.comment ? `<div class="rv-comment">${esc(r.comment)}</div>` : ''}
            <div class="rv-date">${new Date(r.created_at).toLocaleDateString('ko-KR')}</div>
          </div>`).join('') : '<p class="rv-empty">아직 등록된 후기가 없어요.</p>'}
      </div>`;
    body.querySelectorAll('[data-lightbox]').forEach(img => img.addEventListener('click', () => window.openLightbox(img.dataset.lightbox)));
  }

  // 완료된 요청에서, 내가 선택했던 업체/작업자에게 평점·후기 남기기
  async function openReviewModal(requestId) {
    const body = document.getElementById('reviewBody');
    if (!body) return;
    body.innerHTML = '<p class="rv-empty">불러오는 중...</p>';
    openOverlay('reviewOverlay');
    const { data: offers } = await supabaseClient.from('offers').select('company_id').eq('request_id', requestId).eq('status', 'selected');
    const ids = [...new Set((offers || []).map(o => o.company_id))];
    if (!ids.length) { body.innerHTML = '<p class="rv-empty">후기를 남길 대상이 없어요.</p>'; return; }
    const { data: profs } = await supabaseClient.from('profiles').select('id, company_name, phone, user_type').in('id', ids);
    const { data: mine } = await supabaseClient.from('reviews').select('reviewee_id, rating, comment').eq('request_id', requestId).eq('reviewer_id', myPageCurrentUserId);
    const doneMap = {}; (mine || []).forEach(r => { doneMap[r.reviewee_id] = r; });
    const nameOf = {}; (profs || []).forEach(p => { nameOf[p.id] = p.company_name || (p.user_type === 'worker' ? '작업자' : '업체'); });

    body.innerHTML = '';
    ids.forEach(cid => {
      const card = document.createElement('div');
      card.className = 'rv-card';
      const done = doneMap[cid];
      if (done) {
        card.innerHTML = `<div class="rv-name" style="font-size:15px;">${esc(nameOf[cid] || '업체')}</div>
          <div class="rv-stars" style="margin-top:6px;">${starsText(done.rating)}</div>
          ${done.comment ? `<div class="rv-comment">${esc(done.comment)}</div>` : ''}
          <div class="rv-date">후기를 남겨주셨어요. 감사합니다.</div>`;
      } else {
        card.innerHTML = `<div class="rv-name" style="font-size:15px;">${esc(nameOf[cid] || '업체')}</div>
          <div class="rv-star-pick" data-rating="0">${[1, 2, 3, 4, 5].map(n => `<button type="button" data-star="${n}" aria-label="${n}점">★</button>`).join('')}</div>
          <textarea class="rv-textarea" maxlength="500" placeholder="작업은 어떠셨나요? (선택)"></textarea>
          <button type="button" class="rv-btn">후기 등록</button>`;
        const pick = card.querySelector('.rv-star-pick');
        pick.querySelectorAll('button').forEach(b => b.addEventListener('click', () => {
          const n = +b.dataset.star; pick.dataset.rating = n;
          pick.querySelectorAll('button').forEach(x => x.classList.toggle('on', +x.dataset.star <= n));
        }));
        card.querySelector('.rv-btn').addEventListener('click', async (ev) => {
          const rating = +pick.dataset.rating;
          if (!rating) { alert('별점을 선택해주세요.'); return; }
          const btn = ev.currentTarget; btn.disabled = true;
          const comment = card.querySelector('.rv-textarea').value.trim();
          const { error } = await supabaseClient.from('reviews').insert({
            request_id: requestId, reviewer_id: myPageCurrentUserId, reviewee_id: cid, rating, comment: comment || null
          });
          if (error) {
            btn.disabled = false;
            alert((error.code === '23505') ? '이미 후기를 남기셨어요.' : '후기 등록 중 문제가 발생했어요. 완료된 요청에만 남길 수 있어요.');
            return;
          }
          alert('후기가 등록되었어요. 감사합니다!');
          await openReviewModal(requestId);
        });
      }
      body.appendChild(card);
    });
  }

  async function renderMyPageOffersList(requestId) {
    const box = document.getElementById('myPageOffersList');
    const closeBtnWrap = document.getElementById('myPageCloseRecruitWrap');
    if (!box) return;
    box.innerHTML = '<p style="font-size:13px; color:#6c6f76;">불러오는 중...</p>';

    const { data: reqRow } = await supabaseClient.from('work_requests').select('status').eq('id', requestId).maybeSingle();
    const isOpen = reqRow && reqRow.status === 'pending';
    if (closeBtnWrap) closeBtnWrap.style.display = isOpen ? 'block' : 'none';

    let { data: offers, error: offersErr } = await supabaseClient
      .from('offers')
      .select('id, price, available_date, note, status, company_id, posting_item_key, posting_version')
      .eq('request_id', requestId)
      .order('created_at', { ascending: false });
    if (offersErr) {
      ({ data: offers } = await supabaseClient
        .from('offers')
        .select('id, price, available_date, note, status, company_id')
        .eq('request_id', requestId)
        .order('created_at', { ascending: false }));
    }
    const ownPosting = ((await loadManpowerPostings([requestId])) || {})[requestId];

    if (!offers || offers.length === 0) {
      box.innerHTML = '<p style="font-size:13px; color:#6c6f76;">아직 받은 제안이 없습니다.</p>';
      return;
    }

    const companyIds = [...new Set(offers.map(o => o.company_id))];
    const { data: companies } = await supabaseClient
      .from('profiles')
      .select('id, company_name, phone, career_years, certifications, equipment, intro, specialties, service_area')
      .in('id', companyIds);
    const ratingMap = await fetchRatingMap(companyIds);
    const companyMap = {};
    (companies || []).forEach(c => companyMap[c.id] = c);

    const selectedCount = offers.filter(o => o.status === 'selected').length;

    box.innerHTML = `<p style="font-size:12px; color:#6c6f76; margin-bottom:10px;">✅ 지금까지 <b style="color:#ff6a3d;">${selectedCount}명</b> 선택했어요.${isOpen ? ' 필요한 만큼 여러 명 선택하실 수 있어요.' : ' (모집이 마감된 요청이에요)'}</p>`;
    offers.forEach(o => {
      const c = companyMap[o.company_id] || {};
      const isSelected = o.status === 'selected';
      const card = document.createElement('div');
      card.style.cssText = `border:1px solid ${isSelected ? '#ff6a3d' : '#ddd6c5'}; border-radius:14px; padding:16px; margin-bottom:14px; background:#fff;`;
      card.innerHTML = `
        <div style="display:flex; justify-content:space-between; align-items:center;">
          <div style="font-size:15px; font-weight:700; color:#23262b;">${c.company_name || c.phone || '지원자'}</div>
          ${isSelected ? '<span style="font-size:11px; font-weight:700; color:#fff; background:#ff6a3d; padding:3px 10px; border-radius:999px;">선택됨</span>' : ''}
        </div>
        <div style="font-size:12.5px; margin-top:3px;">${ratingHtml(ratingMap[o.company_id])}</div>
        <div style="font-size:12px; color:#6c6f76; margin-top:2px;">경력 ${c.career_years || '-'}년${c.service_area ? ' · ' + esc(c.service_area) : ''}</div>
        ${c.intro ? `<div style="font-size:12.5px; color:#23262b; margin-top:6px;">${esc(c.intro)}</div>` : ''}
        ${(Array.isArray(c.specialties) && c.specialties.length) ? `<div class="rv-tags" style="margin-top:8px;">${specialtyTags(c.specialties)}</div>` : ''}
        ${(c.equipment || c.certifications) ? `<div style="font-size:12px; color:#6c6f76; margin-top:4px;">${c.equipment ? '🛠 ' + c.equipment : ''}${(c.equipment && c.certifications) ? ' · ' : ''}${c.certifications ? '📜 ' + c.certifications : ''}</div>` : ''}
        ${o.note ? `<div style="font-size:12.5px; color:#23262b; margin-top:8px; background:#f0ece2; padding:8px 10px; border-radius:8px;">${o.note}</div>` : ''}
        <div style="display:flex; justify-content:space-between; align-items:flex-end; margin-top:12px; padding-top:10px; border-top:1px solid #ddd6c5;">
          ${(() => {
            const it = ownPosting ? (ownPosting.items || []).find(i => i.key === o.posting_item_key) : null;
            if (it) return `<div>
            <div style="font-size:11px; color:#6c6f76;">공고 금액 (고정) · ${esc(it.name)}</div>
            <div style="font-size:18px; font-weight:700; color:#1d3557;">1일 ${formatWon(it.labor_wage)}</div>
          </div>
          <div style="font-size:12px; color:${o.posting_version < ownPosting.version ? '#c2410c' : '#6c6f76'};">${o.posting_version < ownPosting.version ? '바뀐 조건 동의 대기' : '현재 조건 동의'}</div>`;
            return `<div>
            <div style="font-size:11px; color:#6c6f76;">제시 견적</div>
            <div style="font-size:18px; font-weight:700; color:#1d3557;">${o.price || '-'}</div>
          </div>
          <div style="font-size:12px; color:#6c6f76;">가능일: ${o.available_date || '-'}</div>`;
          })()}
        </div>
        <div style="display:flex; gap:8px; margin-top:12px;">
          <button type="button" data-company-detail="${o.company_id}" style="flex:1; padding:10px; border-radius:8px; border:1px solid #6c6f76; background:#fff; color:#23262b; font-weight:700; font-size:12.5px; cursor:pointer;">상세 정보</button>
          <button type="button" data-offer-chat="${o.id}" data-chat-room="${requestId}|${o.id}" style="flex:1; padding:10px; border-radius:8px; border:1px solid #1d3557; background:#fff; color:#1d3557; font-weight:700; font-size:12.5px; cursor:pointer;">채팅하기</button>
          ${(!isSelected && isOpen) ? `<button type="button" data-choose-offer="${o.id}" style="flex:1; padding:10px; border-radius:8px; border:none; background:#ff6a3d; color:#fff; font-weight:700; font-size:12.5px; cursor:pointer;">선택하기</button>` : ''}
        </div>
      `;
      box.appendChild(card);
    });

    box.querySelectorAll('[data-company-detail]').forEach(btn => {
      btn.addEventListener('click', () => openCompanyDetail(btn.dataset.companyDetail));
    });

    box.querySelectorAll('[data-offer-chat]').forEach(btn => {
      btn.addEventListener('click', () => {
        const offerId = btn.dataset.offerChat;
        const offer = offers.find(o => o.id === offerId);
        if (!offer) return;
        const c = companyMap[offer.company_id] || {};
        openChatModal(requestId, offerId, 'customer', (c.company_name || '업체') + '와 채팅');
      });
    });

    box.querySelectorAll('[data-choose-offer]').forEach(btn => {
      btn.addEventListener('click', async () => {
        const offerId = btn.dataset.chooseOffer;
        const { error } = await supabaseClient.from('offers').update({ status: 'selected' }).eq('id', offerId);
        if (error) { alert('선택 중 문제가 발생했습니다.'); return; }
        alert('선택되었습니다. 채팅으로 연락하실 수 있어요. 더 뽑으실 거면 계속 선택하시고, 다 뽑으셨으면 위에 "모집 마감하기"를 눌러주세요.');
        await renderMyPageOffersList(requestId);
      });
    });
  }

  async function closeRecruitment(requestId) {
    const confirmed = window.confirm('모집을 마감하시겠어요? 마감 후에는 새로운 지원을 받을 수 없고, 결제 단계로 넘어가요.');
    if (!confirmed) return;
    const { error } = await supabaseClient.from('work_requests').update({ status: 'payment_pending' }).eq('id', requestId);
    if (error) { alert('마감 처리 중 문제가 발생했습니다.'); return; }
    alert('모집이 마감되었습니다. 이제 결제를 진행해주세요.');
    showMyPageView('History');
    await renderMyPageRequestHistory(myPageCurrentUserId);
  }

  // ===== 포트원(PortOne V2) 결제 =====
  // 상점 ID·채널 키·결제 환경은 서버 설정(payment_public_config)에서만 받습니다(REV-005).
  // 서버 설정을 못 받거나 결제가 열려 있지 않으면(enabled=false) 결제를 시작하지 않습니다(카드 기본값으로 넘어가지 않음).
  // 보안 구조 (REV-001 / Issue #6):
  //  1) 결제 금액은 서버(DB 함수 create_payment_intent)가 견적의 정수 금액으로 계산해 기록합니다.
  //  2) 결제 후 브라우저는 paymentId 만 서버(Edge Function payment-complete)에 보내고,
  //     서버가 PortOne 에 직접 조회해 금액이 맞을 때만 매칭을 확정합니다.
  //  3) 모바일 복귀 정보가 사라져도 웹훅(portone-webhook)과 "결제 확인" 버튼으로 다시 확정됩니다.
  function formatWon(n) {
    return Number(n).toLocaleString('ko-KR') + '원';
  }

  // 서버가 계산한 결제 내역을 결제 전에 보여줌 (금액 계산은 서버만 함)
  function describePaymentBreakdown(intent) {
    const b = intent.breakdown || {};
    if (b.service_kind === 'manpower') {
      return '인건비 ' + formatWon(b.labor_total) + ' (' + b.workers + '명 × ' + b.days + '일)\n'
        + '사업자 수수료 ' + formatWon(b.business_fee) + ' (1인 1일 ' + formatWon(b.business_fee / Math.max(1, b.workers * b.days)) + ')\n'
        + '결제 금액 ' + formatWon(intent.amount);
    }
    if (b.service_kind === 'team') {
      return '공사대금 ' + formatWon(b.contract_total) + ' (의뢰자 수수료 없음)\n결제 금액 ' + formatWon(intent.amount);
    }
    return '결제 금액은 ' + formatWon(intent.amount) + '입니다.';
  }

  const PENDING_PAYMENT_KEY = 'pendingPayment';
  function rememberPendingPayment(info) {
    try { localStorage.setItem(PENDING_PAYMENT_KEY, JSON.stringify({ ...info, at: Date.now() })); } catch (e) {}
  }
  function forgetPendingPayment(paymentId) {
    try {
      const cur = JSON.parse(localStorage.getItem(PENDING_PAYMENT_KEY) || 'null');
      if (!paymentId || !cur || cur.paymentId === paymentId) localStorage.removeItem(PENDING_PAYMENT_KEY);
    } catch (e) {}
  }

  // 서버에 결제 확인 요청. 결과: matched | already_paid | pending | failed | retry | (확인 필요 상태들)
  async function confirmPaymentOnServer(paymentId) {
    try {
      const { data, error } = await supabaseClient.functions.invoke('payment-complete', { body: { paymentId } });
      if (error) {
        let detail = null;
        try { detail = error.context && typeof error.context.json === 'function' ? await error.context.json() : null; } catch (e) {}
        return detail && detail.result ? detail : { result: 'retry', message: '결제 확인 중 문제가 발생했습니다. 잠시 후 "결제 확인" 버튼을 눌러주세요.' };
      }
      return data || { result: 'retry' };
    } catch (e) {
      return { result: 'retry', message: '결제 확인 중 문제가 발생했습니다. 잠시 후 "결제 확인" 버튼을 눌러주세요.' };
    }
  }

  // 가상계좌 입금 안내: 서버가 결제한 본인에게만 그때그때 조회해 준 값. 저장하지 않는다.
  function depositMessage(d) {
    if (!d || !d.accountNumber) return '';
    let when = '';
    try { when = d.expiredAt ? new Date(d.expiredAt).toLocaleString('ko-KR', { timeZone: 'Asia/Seoul' }) : ''; } catch (e) { when = ''; }
    return '\n\n[입금 안내]\n은행: ' + (d.bank || '-') + '\n계좌: ' + d.accountNumber
      + (d.remitteeName ? '\n예금주: ' + d.remitteeName : '') + (when ? '\n입금 기한: ' + when : '')
      + '\n\n결제 금액과 같은 금액을 기한 안에 입금해주세요. 기한이 지난 입금은 자동 매칭되지 않고 확인 후 환불됩니다.'
      + '\n입금 안내는 마이페이지 > 신청 내역의 "결제 확인"으로 다시 볼 수 있습니다.';
  }

  async function handleConfirmResult(paymentId, res) {
    const result = res && res.result;
    if (result === 'matched' || result === 'already_paid') {
      forgetPendingPayment(paymentId);
      alert('결제가 완료되어 매칭이 확정되었습니다.');
      return true;
    }
    if (result === 'issued' || result === 'already_issued') {
      forgetPendingPayment(paymentId);
      alert(((res && res.message) || '가상계좌가 발급되었습니다. 입금이 확인되면 매칭이 확정됩니다.') + depositMessage(res && res.deposit));
      return false;
    }
    if (result === 'failed' || result === 'not_found') forgetPendingPayment(paymentId);
    alert((res && res.message) || '결제가 아직 확인되지 않았습니다. 잠시 후 "결제 확인" 버튼을 눌러주세요.');
    return false;
  }

  const PAY_METHOD_LABELS = { CARD: '카드', TRANSFER: '실시간 계좌이체', VIRTUAL_ACCOUNT: '가상계좌(무통장 입금)' };
  // 결제수단 고르기: 하나뿐이면 바로 사용
  function choosePayMethod(methods) {
    const list = (methods || []).filter(m => PAY_METHOD_LABELS[m]);
    if (list.length === 0) return Promise.resolve(null);
    if (list.length === 1) return Promise.resolve(list[0]);
    return new Promise(resolve => {
      const wrap = document.createElement('div');
      wrap.id = 'payMethodChooser';
      wrap.style.cssText = 'position:fixed; inset:0; background:rgba(0,0,0,.45); display:flex; align-items:center; justify-content:center; z-index:9999;';
      wrap.innerHTML = `<div style="background:#fff; border-radius:14px; padding:18px; width:min(320px, 90vw);">
        <div style="font-weight:700; margin-bottom:10px;">결제수단 선택</div>
        ${list.map(m => `<button type="button" data-pay-method="${m}" style="display:block; width:100%; margin-bottom:8px; padding:11px; border-radius:8px; border:1px solid #1d3557; background:#fff; color:#1d3557; font-weight:700; cursor:pointer;">${PAY_METHOD_LABELS[m]}</button>`).join('')}
        <button type="button" data-pay-method="" style="display:block; width:100%; padding:9px; border:none; background:none; color:#6c6f76; cursor:pointer;">취소</button>
      </div>`;
      wrap.addEventListener('click', (e) => {
        const b = e.target.closest('[data-pay-method]');
        if (!b && e.target !== wrap) return;
        wrap.remove();
        resolve(b ? (b.dataset.payMethod || null) : null);
      });
      document.body.appendChild(wrap);
    });
  }

  async function startPayment(requestId) {
    if (!window.PortOne) {
      alert('결제 모듈을 불러오지 못했습니다. 잠시 후 다시 시도해주세요.');
      return;
    }
    // 0) 서버 결제 설정(fail-closed): 결제 환경·상점·채널 키·허용 수단을 모두 서버에서 받음. 하나라도 없으면 중단
    let payCfg = null;
    try {
      const { data, error } = await supabaseClient.rpc('payment_public_config');
      if (!error && data && data.enabled === true && typeof data.store_id === 'string' && data.store_id
          && typeof data.channel_key === 'string' && data.channel_key
          && (data.environment === 'test' || data.environment === 'live')
          && Array.isArray(data.methods) && data.methods.length > 0) payCfg = data;
    } catch (e) { payCfg = null; }
    if (!payCfg) {
      alert('지금은 온라인 결제를 진행할 수 없습니다. (결제 설정을 확인하지 못함)\n잠시 후 다시 시도하거나 고객센터로 문의해주세요.');
      return;
    }
    const payMethod = await choosePayMethod(payCfg.methods);
    if (!payMethod) return;
    // 1) 서버가 금액을 계산하고 paymentId 를 발급 (서버가 결제 환경·수단을 다시 검증)
    const { data: intentRows, error: intentErr } = await supabaseClient.rpc('create_payment_intent', { p_request_id: requestId, p_pay_method: payMethod });
    const intent = Array.isArray(intentRows) ? intentRows[0] : intentRows;
    if (intentErr || !intent || !intent.payment_id) {
      alert('결제를 시작할 수 없습니다.\n' + ((intentErr && intentErr.message) || ''));
      return;
    }
    if (!window.confirm((payCfg.environment === 'test' ? '[테스트 결제] 실제 서비스 매칭·정산에 사용되지 않는 테스트 환경입니다.\n\n' : '')
      + describePaymentBreakdown(intent) + '\n결제수단: ' + (PAY_METHOD_LABELS[payMethod] || payMethod)
      + (payMethod === 'VIRTUAL_ACCOUNT' ? '\n가상계좌는 발급 후 입금이 확인되어야 매칭이 확정됩니다.' : '') + '\n\n결제를 진행할까요?')) return;

    // 2) 모바일 리디렉트 대비 기록 (없어져도 서버·웹훅으로 확정되므로 보조 수단)
    rememberPendingPayment({ requestId, paymentId: intent.payment_id });

    const response = await PortOne.requestPayment({
      storeId: payCfg.store_id,
      channelKey: payCfg.channel_key,
      paymentId: intent.payment_id,
      orderName: intent.order_name,
      totalAmount: intent.amount,
      currency: 'CURRENCY_KRW',
      payMethod,
      ...(payMethod === 'VIRTUAL_ACCOUNT' ? { virtualAccount: { accountExpiry: { validHours: Number(payCfg.virtual_account_valid_hours) || 24 } } } : {}),
      redirectUrl: window.location.origin + window.location.pathname
    });

    if (!response) return; // 모바일은 결제 후 redirectUrl 로 돌아옵니다.
    if (response.code !== undefined) {
      alert('결제가 완료되지 않았습니다.\n' + (response.message || ''));
      return;
    }
    // 3) 서버 검증 후 확정
    const res = await confirmPaymentOnServer(intent.payment_id);
    await handleConfirmResult(intent.payment_id, res);
    await renderMyPageRequestHistory(myPageCurrentUserId);
  }

  // "결제 확인" 버튼: 이 의뢰의 확정되지 않은 결제들을 서버에 다시 확인
  async function recheckPayments(requestId) {
    const { data: rows, error } = await supabaseClient
      .from('payments').select('payment_id, status').eq('request_id', requestId)
      .in('status', ['ready', 'failed', 'virtual_account_issued', 'expired']).order('created_at', { ascending: false }).limit(5);
    if (error) { alert('결제 기록을 불러오지 못했습니다.'); return; }
    if (!rows || !rows.length) { alert('확인할 결제가 없습니다. "결제하기"로 결제를 진행해주세요.'); return; }
    for (const row of rows) {
      const res = await confirmPaymentOnServer(row.payment_id);
      if (res && (res.result === 'matched' || res.result === 'already_paid')) {
        await handleConfirmResult(row.payment_id, res);
        await renderMyPageRequestHistory(myPageCurrentUserId);
        return;
      }
    }
    alert('완료된 결제가 아직 확인되지 않았습니다. 결제를 하셨다면 잠시 후 다시 확인하거나 고객센터로 문의해주세요.');
  }

  // 모바일 결제 후 돌아왔을 때 결과 처리
  // URL 의 paymentId 만으로 서버에 확인합니다(sessionStorage 에 의존하지 않음).
  (async function handlePaymentRedirect() {
    const params = new URLSearchParams(window.location.search);
    const paymentId = params.get('paymentId');
    if (!paymentId) return;
    history.replaceState(null, '', window.location.pathname);
    if (params.get('code')) {
      alert('결제가 완료되지 않았습니다.\n' + (params.get('message') || ''));
      return;
    }
    const { data: { session } } = await supabaseClient.auth.getSession();
    if (!session) {
      alert('로그인 후 마이페이지 > 신청 내역에서 "결제 확인"을 눌러주세요. (결제가 완료됐다면 자동으로 확정됩니다)');
      return;
    }
    const res = await confirmPaymentOnServer(paymentId);
    await handleConfirmResult(paymentId, res);
  })();

  const SUPPORT_STATUS_LABELS = { pending: '답변 대기', answered: '답변 완료' };

  async function renderMyPageSupportHistory(userId) {
    const box = document.getElementById('myPageSupportHistory');
    if (!box) return;
    const { data: inquiries } = await supabaseClient
      .from('support_inquiries')
      .select('content, status, admin_reply, created_at')
      .eq('user_id', userId)
      .order('created_at', { ascending: false });

    box.innerHTML = '';
    if (!inquiries || inquiries.length === 0) {
      box.innerHTML = '<p style="font-size:13px; color:#6c6f76;">등록된 문의가 없습니다.</p>';
      return;
    }
    inquiries.forEach(q => {
      const item = document.createElement('div');
      item.style.cssText = 'padding:10px; border:1px solid #ddd6c5; border-radius:8px; margin-bottom:8px;';
      const dateStr = new Date(q.created_at).toLocaleDateString('ko-KR');
      const replyHtml = q.admin_reply
        ? `<div style="margin-top:8px; padding:8px 10px; background:#f0ece2; border-radius:8px; font-size:12.5px; color:#23262b;"><b>답변</b><br>${q.admin_reply}</div>`
        : '';
      item.innerHTML = `
        <div style="font-size:12px; color:#6c6f76; margin-bottom:4px;">${dateStr} · ${SUPPORT_STATUS_LABELS[q.status] || q.status}</div>
        <div style="font-size:13px; color:#23262b; white-space:pre-wrap;">${q.content}</div>
        ${replyHtml}
      `;
      box.appendChild(item);
    });
  }

  // --- 팀으로 맡기기 > 기타: 문의 접수 (고객센터 문의 테이블에 저장, 관리자 '문의 관리'에 표시) ---
  const submitOtherRequestBtn = document.getElementById('submitOtherRequestBtn');
  if (submitOtherRequestBtn) {
    submitOtherRequestBtn.onclick = async () => {
      const content = document.getElementById('otherRequestContent').value.trim();
      if (!content) return alert('필요한 작업 내용을 입력해주세요.');
      const user = await requireLogin();
      if (!user) return;
      const location = document.getElementById('otherRequestLocation').value.trim();
      const date = document.getElementById('otherRequestDate').value;
      const lines = ['[팀으로 맡기기 · 기타 작업 문의]'];
      if (location) lines.push('현장 위치: ' + location);
      if (date) lines.push('희망 날짜: ' + date);
      lines.push('', content);

      const originalText = submitOtherRequestBtn.innerText;
      submitOtherRequestBtn.disabled = true;
      submitOtherRequestBtn.innerText = '접수 중...';
      try {
        const photoInput = document.getElementById('otherPhotoInput');
        const wantedCount = (photoInput && photoInput.files) ? photoInput.files.length : 0;
        const photoPaths = await uploadPhotos(photoInput, user.id, 'inquiry');
        const row = { user_id: user.id, content: lines.join('\n') };
        if (photoPaths.length) row.photo_urls = photoPaths;
        const { error } = await supabaseClient.from('support_inquiries').insert(row);
        if (error) throw error;
        notifyAdminNewInquiry('other');
        if (photoInput && photoInput._resetStoredFiles) photoInput._resetStoredFiles();
        alert(wantedCount > photoPaths.length
          ? `문의가 접수되었습니다. (사진 ${wantedCount - photoPaths.length}장은 올리지 못했어요. 필요하면 채팅이나 문의로 다시 보내주세요.)`
          : '문의가 접수되었습니다. 담당자가 확인 후 연락드릴게요.');
        document.getElementById('otherRequestContent').value = '';
        document.getElementById('otherRequestLocation').value = '';
        document.getElementById('otherRequestDate').value = '';
        closeAllModals();
      } catch (err) {
        console.error(err);
        alert('문의 접수 중 문제가 발생했습니다: ' + (err.message || err));
      } finally {
        submitOtherRequestBtn.disabled = false;
        submitOtherRequestBtn.innerText = originalText;
      }
    };
  }

  const submitSupportBtn = document.getElementById('submitSupportBtn');
  if (submitSupportBtn) {
    submitSupportBtn.onclick = async () => {
      const input = document.getElementById('myPageSupportContent');
      const text = input.value.trim();
      if (!text) { alert('문의 내용을 입력해주세요.'); return; }
      if (!myPageCurrentUserId) return;
      const { error } = await supabaseClient.from('support_inquiries').insert({
        user_id: myPageCurrentUserId,
        content: text
      });
      if (error) { alert('문의 등록에 실패했습니다: ' + error.message); return; }
      notifyAdminNewInquiry('support');
      input.value = '';
      alert('문의가 등록되었습니다. 확인 후 답변드릴게요.');
      renderMyPageSupportHistory(myPageCurrentUserId);
    };
  }

  const myPageDeleteAccountBtn = document.getElementById('myPageDeleteAccountBtn');
  if (myPageDeleteAccountBtn) {
    myPageDeleteAccountBtn.onclick = async () => {
      if (!myPageCurrentUserId) return;
      const confirmed = window.confirm('정말 탈퇴 신청하시겠어요?\n신청 후 관리자 확인을 거쳐 계정과 데이터가 삭제됩니다.');
      if (!confirmed) return;
      const { error } = await supabaseClient
        .from('profiles')
        .update({ deletion_requested_at: new Date().toISOString() })
        .eq('id', myPageCurrentUserId);
      if (error) { alert('탈퇴 신청 중 문제가 발생했습니다: ' + error.message); return; }
      alert('탈퇴 신청이 접수되었습니다. 처리 완료까지 로그아웃됩니다.');
      await supabaseClient.auth.signOut();
      clearUserScopedUI();
      closeAllModals();
      refreshAuthUI();
    };
  }

  // ===== 채팅 (REV-004) =====
  // 방 전환·로그아웃 경합 방지: 채팅방을 열 때마다 새 "문맥(ctx)"을 만들고, 비동기 응답은
  // 자기 문맥이 아직 현재 문맥일 때만 화면·상태에 반영한다(늦게 온 이전 방 응답은 버림).
  let currentChatRequestId = null;
  let currentChatOfferId = null;
  let currentChatSenderRole = 'customer';
  const CHAT_PAGE = 50;
  const CHAT_URL_TTL = 300;          // 사진 임시 주소 유효 시간(초)
  const CHAT_URL_REFRESH = 240;      // 이 시간이 지나면 새로 발급
  let chatCtx = null;                // { gen, req, offer, role, uid }
  let chatGen = 0;
  let chatMsgs = [];
  let chatHasOlder = false;
  let chatMyId = null;
  let chatChannel = null;
  let chatRetryTimer = null;
  let chatReadTimer = null;
  let chatRetryCount = 0;
  let chatFeatures = true;   // 서버에 새 열·함수가 있으면 true (없으면 예전 방식)
  let chatOtherReadAt = null;
  let chatSending = false;
  let chatPendingText = null;        // 실패한 전송을 다시 보낼 때 같은 client_msg_id 사용
  let chatPhotoCache = { uid: null, urls: {} };   // 계정별 사진 임시 주소 캐시 { path: { url, at } }

  function chatIsLive(ctx) { return !!ctx && ctx === chatCtx; }

  // 채팅 상태·화면·구독·사진 주소를 모두 비움 (방 전환, 로그아웃, 계정 변경)
  function resetChatState() {
    chatGen++;
    chatCtx = null;
    unsubscribeChat();
    if (chatReadTimer) { clearInterval(chatReadTimer); chatReadTimer = null; }
    currentChatRequestId = null;
    currentChatOfferId = null;
    chatMsgs = [];
    chatHasOlder = false;
    chatMyId = null;
    chatOtherReadAt = null;
    chatRetryCount = 0;
    chatSending = false;
    chatPendingText = null;
    const box = document.getElementById('chatMessages');
    if (box) box.innerHTML = '';
    const input = document.getElementById('chatInput');
    if (input) input.value = '';
  }
  function clearChatPhotoCache(uid) { chatPhotoCache = { uid: uid || null, urls: {} }; }
  window.__resetChatForAuth = function (uid) {
    if (chatCtx && chatCtx.uid !== uid) {
      resetChatState();
      if (chatModal) chatModal.classList.add('hidden');
    }
    if (chatPhotoCache.uid !== (uid || null)) clearChatPhotoCache(uid);
  };
  if (supabaseClient.auth && typeof supabaseClient.auth.onAuthStateChange === 'function') {
    supabaseClient.auth.onAuthStateChange((event, session) => {
      window.__resetChatForAuth(session && session.user ? session.user.id : null);
    });
  }

  // requestId: 대화 대상 요청, offerId: null이면 고객↔사장님 대화, 있으면 고객↔업체 대화
  // senderRole: 지금 채팅창을 여는 '나'의 역할 ('customer' 또는 'company') — 표시용. 실제 역할은 서버가 정함.
  async function openChatModal(requestId, offerId, senderRole, title) {
    resetChatState();                       // 이전 방 구독을 바로 닫고 이전 응답은 무효
    const ctx = { gen: chatGen, req: requestId, offer: offerId || null, role: senderRole || 'customer', uid: null };
    chatCtx = ctx;
    currentChatRequestId = ctx.req;
    currentChatOfferId = ctx.offer;
    currentChatSenderRole = ctx.role;
    const titleEl = document.getElementById('chatModalTitle');
    if (titleEl) titleEl.innerText = title || (offerId ? '업체와 채팅' : '문의 채팅');
    closeAllModals();
    chatModal.classList.remove('hidden');
    const { data: { session } } = await supabaseClient.auth.getSession();
    if (!chatIsLive(ctx)) return;
    ctx.uid = session ? session.user.id : null;
    chatMyId = ctx.uid;
    if (chatPhotoCache.uid !== ctx.uid) clearChatPhotoCache(ctx.uid);
    // 구독을 먼저 열고(SUBSCRIBED 때 따라잡기) 첫 페이지를 불러와 그 사이 메시지를 놓치지 않음
    subscribeChat(ctx);
    await loadChatMessages(ctx);
    if (chatIsLive(ctx)) chatReadTimer = setInterval(() => { if (chatIsLive(ctx) && document.visibilityState === 'visible') refreshChatReadState(ctx).then(() => chatIsLive(ctx) && renderChatMessages(false)); }, 30000);
  }

  function chatMsgKey(m) { return m.id || m.client_msg_id || (m.sender_id || m.sender_role) + '|' + m.created_at; }
  function chatCmp(a, b) {
    const c = String(a.created_at).localeCompare(String(b.created_at));
    return c !== 0 ? c : String(a.id || '').localeCompare(String(b.id || ''));
  }
  function mergeChatMsgs(list) {
    const seen = new Map();
    chatMsgs.forEach(m => seen.set(chatMsgKey(m), m));
    (list || []).forEach(m => {
      // 내가 보낸 메시지가 실시간·조회로 두 번 와도 client_msg_id 로 하나만
      const dup = m.client_msg_id && chatMsgs.find(x => x.client_msg_id === m.client_msg_id && x.sender_id === m.sender_id);
      if (dup) seen.delete(chatMsgKey(dup));
      seen.set(chatMsgKey(m), m);
    });
    chatMsgs = Array.from(seen.values()).sort(chatCmp);
  }
  function chatQuery(ctx, cols) {
    let q = supabaseClient.from('messages').select(cols).eq('request_id', ctx.req);
    return ctx.offer ? q.eq('offer_id', ctx.offer) : q.is('offer_id', null);
  }
  const CHAT_COLS = 'id, sender_id, sender_role, content, attachment_path, client_msg_id, created_at';
  // 이전 페이지: (created_at, id) 가 cursor 보다 앞선 메시지. 같은 시각 메시지도 빠지거나 겹치지 않음
  async function fetchChatPage(ctx, cursor) {
    let q = chatQuery(ctx, CHAT_COLS);
    if (cursor) q = q.or(`created_at.lt.${cursor.created_at},and(created_at.eq.${cursor.created_at},id.lt.${cursor.id})`);
    let { data, error } = await q.order('created_at', { ascending: false }).order('id', { ascending: false }).limit(CHAT_PAGE);
    if (error) { // 서버에 새 열이 없음 → 예전 방식(전체 조회)
      if (!chatIsLive(ctx)) return null;
      chatFeatures = false;
      ({ data } = await chatQuery(ctx, 'sender_role, content, created_at').order('created_at', { ascending: true }));
      return { rows: data || [], older: false };
    }
    chatFeatures = true;
    return { rows: (data || []).slice().reverse(), older: (data || []).length === CHAT_PAGE };
  }
  // 따라잡기: 마지막으로 받은 메시지 이후를 페이지 단위로 끝까지 (끊긴 동안 50개가 넘게 와도 빠짐없이)
  async function catchUpChat(ctx) {
    if (!chatFeatures) return loadChatMessages(ctx);
    for (let i = 0; i < 20; i++) {
      if (!chatIsLive(ctx)) return;
      const last = chatMsgs.filter(m => m.id).slice(-1)[0];
      if (!last) return loadChatMessages(ctx);
      const { data, error } = await chatQuery(ctx, CHAT_COLS)
        .or(`created_at.gt.${last.created_at},and(created_at.eq.${last.created_at},id.gt.${last.id})`)
        .order('created_at', { ascending: true }).order('id', { ascending: true }).limit(CHAT_PAGE);
      if (!chatIsLive(ctx) || error) return;
      mergeChatMsgs(data || []);
      if (!data || data.length < CHAT_PAGE) break;
    }
    if (!chatIsLive(ctx)) return;
    await markChatReadAndState(ctx);
    if (chatIsLive(ctx)) renderChatMessages(true);
  }

  async function loadChatMessages(ctx) {
    ctx = ctx || chatCtx;
    if (!chatIsLive(ctx)) return;
    const page = await fetchChatPage(ctx, null);
    if (!page || !chatIsLive(ctx)) return;   // 늦게 온 다른 방 응답은 버림
    const first = chatMsgs.length === 0;
    mergeChatMsgs(page.rows);
    if (first) chatHasOlder = page.older;
    await markChatReadAndState(ctx);
    if (chatIsLive(ctx)) renderChatMessages(true);
  }
  async function loadOlderChat() {
    const ctx = chatCtx;
    const oldest = chatMsgs.find(m => m.id);
    if (!chatIsLive(ctx) || !oldest) return;
    const box = document.getElementById('chatMessages');
    const prevHeight = box ? box.scrollHeight : 0;
    const page = await fetchChatPage(ctx, { created_at: oldest.created_at, id: oldest.id });
    if (!page || !chatIsLive(ctx)) return;
    mergeChatMsgs(page.rows);
    chatHasOlder = page.older;
    renderChatMessages(false);
    if (box) box.scrollTop = box.scrollHeight - prevHeight;
  }
  // 상대방이 마지막으로 읽은 시각(내 메시지의 "읽음" 표시용)
  async function refreshChatReadState(ctx) {
    if (!chatFeatures || !chatIsLive(ctx)) return;
    try {
      const { data } = await supabaseClient.rpc('chat_rooms_state');
      if (!chatIsLive(ctx)) return;
      const room = (data || []).find(r => r.request_id === ctx.req && (r.offer_id || null) === ctx.offer);
      chatOtherReadAt = room ? room.other_last_read_at : null;
    } catch (e) { /* 무시 */ }
  }
  async function markChatReadAndState(ctx) {
    ctx = ctx || chatCtx;
    if (!chatFeatures || !chatIsLive(ctx)) return;
    try { await supabaseClient.rpc('mark_chat_read', { p_request: ctx.req, p_offer: ctx.offer }); } catch (e) { /* 무시 */ }
    await refreshChatReadState(ctx);
    refreshUnreadBadges();
  }

  // 사진 임시 주소: 계정별 캐시, 짧은 유효 시간, 만료·오류 때 다시 발급
  async function chatPhotoUrl(path, force) {
    const uid = chatMyId;
    if (chatPhotoCache.uid !== uid) clearChatPhotoCache(uid);
    const hit = chatPhotoCache.urls[path];
    if (!force && hit && Date.now() - hit.at < CHAT_URL_REFRESH * 1000) return hit.url;
    const { data } = await supabaseClient.storage.from('chat-attachments').createSignedUrls([path], CHAT_URL_TTL);
    const url = data && data[0] && data[0].signedUrl;
    if (chatPhotoCache.uid !== uid) return null;   // 그 사이 계정이 바뀜
    if (url) chatPhotoCache.urls[path] = { url, at: Date.now() };
    else delete chatPhotoCache.urls[path];
    return url || null;
  }

  function renderChatMessages(toBottom) {
    const box = document.getElementById('chatMessages');
    if (!box || !chatCtx) return;
    const ctx = chatCtx;
    box.innerHTML = '';
    if (chatHasOlder) {
      const more = document.createElement('button');
      more.type = 'button';
      more.id = 'chatLoadOlderBtn';
      more.innerText = '이전 메시지 더 보기';
      more.style.cssText = 'align-self:center; padding:5px 12px; font-size:12px; border-radius:999px; border:1px solid #ddd6c5; background:#fff; color:#6c6f76; cursor:pointer;';
      more.onclick = loadOlderChat;
      box.appendChild(more);
    }
    let lastMine = null;
    chatMsgs.forEach(m => {
      const isMe = m.sender_id ? m.sender_id === chatMyId : m.sender_role === currentChatSenderRole;
      const wrap = document.createElement('div');
      wrap.className = 'chat-msg';
      wrap.style.cssText = `align-self:${isMe ? 'flex-end' : 'flex-start'}; max-width:78%; display:flex; flex-direction:column; align-items:${isMe ? 'flex-end' : 'flex-start'};`;
      const bubble = document.createElement('div');
      bubble.style.cssText = `background:${isMe ? '#ff6a3d' : '#ffffff'}; color:${isMe ? '#ffffff' : '#23262b'}; padding:8px 12px; border-radius:10px; font-size:13px; border:1px solid #ddd6c5; word-break:break-word;`;
      if (m.content && !(m.attachment_path && m.content === '(사진)')) {
        const t = document.createElement('div'); t.innerText = m.content; bubble.appendChild(t);
      }
      if (m.attachment_path) {
        const img = document.createElement('img');
        img.alt = '첨부 사진';
        img.className = 'chat-photo';
        img.style.cssText = 'display:block; max-width:200px; max-height:200px; border-radius:8px; margin-top:4px; cursor:zoom-in; background:#eee;';
        let retried = false;
        const show = (force) => chatPhotoUrl(m.attachment_path, force).then(u => {
          if (u && chatIsLive(ctx)) { img.src = u; img.onclick = () => window.openLightbox(u); }
        });
        img.onerror = () => { if (!retried) { retried = true; show(true); } };   // 만료된 주소 → 한 번 다시 발급
        show(false);
        bubble.appendChild(img);
      }
      wrap.appendChild(bubble);
      const meta = document.createElement('div');
      meta.style.cssText = 'font-size:10.5px; color:#6c6f76; margin-top:2px; display:flex; gap:6px;';
      meta.innerHTML = `<span>${new Date(m.created_at).toLocaleTimeString('ko-KR', { hour: '2-digit', minute: '2-digit' })}</span>`;
      if (!isMe && chatFeatures && m.sender_id) {
        const rep = document.createElement('button');
        rep.type = 'button';
        rep.className = 'chat-report-btn';
        rep.innerText = '신고';
        rep.style.cssText = 'border:none; background:none; color:#9a9da3; font-size:10.5px; padding:0; cursor:pointer; text-decoration:underline;';
        rep.onclick = () => reportChatMessage(m);
        meta.appendChild(rep);
      }
      wrap.appendChild(meta);
      if (isMe) lastMine = { meta, m };
      box.appendChild(wrap);
    });
    if (lastMine && chatOtherReadAt && String(chatOtherReadAt) >= String(lastMine.m.created_at)) {
      const r = document.createElement('span'); r.className = 'chat-read-mark'; r.innerText = '읽음'; lastMine.meta.appendChild(r);
    }
    const blockBtn = document.getElementById('chatBlockBtn');
    if (blockBtn) blockBtn.style.display = (chatFeatures && chatOtherUserId()) ? '' : 'none';
    const attachBtn = document.getElementById('chatAttachBtn');
    if (attachBtn) attachBtn.style.display = chatFeatures ? '' : 'none';
    if (toBottom) box.scrollTop = box.scrollHeight;
  }

  function chatOtherUserId() {
    const other = chatMsgs.slice().reverse().find(m => m.sender_id && m.sender_id !== chatMyId && m.sender_role !== 'admin');
    return other ? other.sender_id : null;
  }

  async function reportChatMessage(m) {
    const ctx = chatCtx;
    if (!ctx) return;
    const reason = window.prompt('신고 사유를 입력해주세요 (욕설, 사기 의심, 개인정보 요구 등)', '');
    if (reason === null) return;
    if (reason.trim().length < 2) { alert('신고 사유를 입력해주세요.'); return; }
    const { error } = await supabaseClient.rpc('report_chat', {
      p_request: ctx.req, p_offer: ctx.offer, p_reported: m.sender_id, p_message_created_at: m.created_at, p_reason: reason.trim()
    });
    if (error) { alert('신고 접수에 실패했습니다: ' + error.message); return; }
    alert('신고가 접수되었습니다. 관리자가 확인합니다.');
  }

  async function blockChatOther() {
    const other = chatOtherUserId();
    if (!other) return;
    if (!window.confirm('상대방을 차단할까요? 차단하면 상대방이 나에게 메시지를 보낼 수 없습니다.')) return;
    const { error } = await supabaseClient.rpc('block_chat_user', { p_user: other });
    if (error) { alert('차단에 실패했습니다: ' + error.message); return; }
    alert('차단했습니다.');
  }

  // 실시간 수신 (끊기면 점점 긴 간격으로 다시 연결하고, 연결될 때마다 놓친 메시지를 따라잡음)
  function unsubscribeChat() {
    if (chatRetryTimer) { clearTimeout(chatRetryTimer); chatRetryTimer = null; }
    if (chatChannel) { try { supabaseClient.removeChannel(chatChannel); } catch (e) { /* 무시 */ } chatChannel = null; }
  }
  function subscribeChat(ctx) {
    ctx = ctx || chatCtx;
    unsubscribeChat();
    if (!chatIsLive(ctx) || typeof supabaseClient.channel !== 'function') return;
    const ch = supabaseClient.channel('chat-' + ctx.req + '-' + (ctx.offer || 'admin') + '-' + ctx.gen)
      .on('postgres_changes', { event: 'INSERT', schema: 'public', table: 'messages', filter: 'request_id=eq.' + ctx.req }, (payload) => {
        const m = payload && payload.new;
        if (!m || !chatIsLive(ctx) || ch !== chatChannel || (m.offer_id || null) !== ctx.offer) return;
        mergeChatMsgs([m]);
        renderChatMessages(true);
        if (!chatModal.classList.contains('hidden')) markChatReadAndState(ctx).then(() => chatIsLive(ctx) && renderChatMessages(false));
      });
    chatChannel = ch;
    ch.subscribe((status) => {
      if (!chatIsLive(ctx) || ch !== chatChannel) return;
      if (status === 'SUBSCRIBED') {
        chatRetryCount = 0;
        if (chatMsgs.length) catchUpChat(ctx);  // 첫 조회와 구독 사이 / 끊긴 동안 온 메시지
      } else if (status === 'CHANNEL_ERROR' || status === 'TIMED_OUT' || status === 'CLOSED') {
        if (chatModal.classList.contains('hidden')) return;
        const delay = Math.min(30000, 1000 * Math.pow(2, chatRetryCount++));
        chatRetryTimer = setTimeout(() => { if (chatIsLive(ctx)) subscribeChat(ctx); }, delay);
      }
    });
  }
  // 앱으로 돌아왔을 때(모바일) 놓친 메시지 따라잡기
  document.addEventListener('visibilitychange', () => {
    if (document.visibilityState === 'visible' && chatModal && !chatModal.classList.contains('hidden') && chatCtx) catchUpChat(chatCtx);
  });
  if (chatModal) {
    new MutationObserver(() => { if (chatModal.classList.contains('hidden') && chatCtx) resetChatState(); })
      .observe(chatModal, { attributes: true, attributeFilter: ['class'] });
  }

  function newClientMsgId() {
    return (window.crypto && crypto.randomUUID) ? crypto.randomUUID() : String(Date.now()) + Math.random().toString(16).slice(2);
  }
  // 보낸 사람·역할은 서버가 다시 정함. client_msg_id 로 재전송 시 중복 저장 방지.
  // ctx: 보낼 때 고정한 방(전송 중 방을 바꿔도 원래 방으로 감)
  async function insertChatRow(ctx, extra, clientMsgId) {
    const row = Object.assign({
      request_id: ctx.req,
      offer_id: ctx.offer,
      sender_id: ctx.uid,
      sender_role: ctx.role,
      client_msg_id: clientMsgId || newClientMsgId()
    }, extra);
    let { error } = await supabaseClient.from('messages').insert(row);
    if (error && error.code === '23505') error = null; // 같은 메시지가 이미 저장됨(재전송)
    if (error && error.code === 'PGRST204') { // 서버에 새 열이 아직 없음 → 예전 방식
      delete row.client_msg_id;
      ({ error } = await supabaseClient.from('messages').insert(row));
    }
    return { error, row };
  }

  function setChatSending(on) {
    chatSending = on;
    ['sendChatBtn', 'chatAttachBtn'].forEach(id => { const b = document.getElementById(id); if (b) b.disabled = on; });
  }

  async function sendChatMessage() {
    const ctx = chatCtx;
    const input = document.getElementById('chatInput');
    if (!input || !chatIsLive(ctx) || !ctx.uid || chatSending) return;   // 두 번 눌러도 한 번만
    const text = input.value.trim();
    if (!text) return;
    // 같은 내용을 다시 보내는 것(실패 후 재시도)이면 같은 client_msg_id → 서버에 두 번 저장되지 않음
    const id = (chatPendingText && chatPendingText.text === text && chatPendingText.room === ctx.req + '|' + ctx.offer)
      ? chatPendingText.id : newClientMsgId();
    chatPendingText = { text, id, room: ctx.req + '|' + ctx.offer };
    setChatSending(true);
    let res;
    try { res = await insertChatRow(ctx, { content: text }, id); } finally { if (chatIsLive(ctx)) setChatSending(false); }
    if (!chatIsLive(ctx)) return;
    if (res.error) { alert('메시지 전송에 실패했습니다: ' + res.error.message + '\n다시 누르면 같은 메시지로 다시 보냅니다.'); return; }
    chatPendingText = null;
    input.value = '';
    catchUpChat(ctx);
  }

  // 사진 첨부: 비공개 저장소(chat-attachments)에 올리고, 대화 참여자만 임시 주소로 볼 수 있음
  // 올리기 시작한 방(ctx)에 보내고, 메시지 저장이 실패하면 올린 파일을 지움(고아 파일 방지)
  const CHAT_PHOTO_TYPES = { 'image/jpeg': 'jpg', 'image/png': 'png', 'image/webp': 'webp' };
  async function sendChatPhoto(file) {
    const ctx = chatCtx;
    if (!file || !chatIsLive(ctx) || !ctx.uid || chatSending) return;
    const ext = CHAT_PHOTO_TYPES[file.type];
    if (!ext) { alert('사진은 JPG, PNG, WEBP만 보낼 수 있어요.'); return; }
    if (file.size > 5 * 1024 * 1024) { alert('사진은 5MB 이하만 보낼 수 있어요.'); return; }
    const msgId = newClientMsgId();
    const path = ctx.req + '/' + (ctx.offer || 'admin') + '/' + msgId + '.' + ext;
    setChatSending(true);
    try {
      const bucket = supabaseClient.storage.from('chat-attachments');
      const { error: upErr } = await bucket.upload(path, file, { contentType: file.type, upsert: false });
      if (upErr) { alert('사진 올리기에 실패했습니다: ' + upErr.message); return; }
      const { error } = await insertChatRow(ctx, { content: '(사진)', attachment_path: path }, msgId);
      if (error) {
        try { if (typeof bucket.remove === 'function') await bucket.remove([path]); } catch (e) { /* 서버 정리 작업이 처리 */ }
        alert('사진 전송에 실패했습니다: ' + error.message);
        return;
      }
    } finally {
      if (chatIsLive(ctx)) setChatSending(false);
    }
    if (chatIsLive(ctx)) catchUpChat(ctx);
  }

  // 진단·테스트용(상태 읽기·방 열기만. 권한은 서버가 확인)
  window.__chat = {
    open: openChatModal,
    state: () => ({ open: !!chatCtx, msgs: chatMsgs.length, photos: Object.keys(chatPhotoCache.urls).length, sending: chatSending })
  };

  const sendChatBtn = document.getElementById('sendChatBtn');
  if (sendChatBtn) sendChatBtn.onclick = sendChatMessage;
  const chatInput = document.getElementById('chatInput');
  if (chatInput) {
    chatInput.addEventListener('keydown', (e) => {
      if (e.key === 'Enter') { e.preventDefault(); sendChatMessage(); }
    });
  }
  const chatPhotoInput = document.getElementById('chatPhotoInput');
  const chatAttachBtn = document.getElementById('chatAttachBtn');
  if (chatAttachBtn && chatPhotoInput) {
    chatAttachBtn.onclick = () => chatPhotoInput.click();
    chatPhotoInput.onchange = async () => {
      const f = chatPhotoInput.files && chatPhotoInput.files[0];
      chatPhotoInput.value = '';
      await sendChatPhoto(f);
    };
  }
  const chatBlockBtn = document.getElementById('chatBlockBtn');
  if (chatBlockBtn) chatBlockBtn.onclick = blockChatOther;

  function showMyPageView(name) {
    ['Home', 'History', 'Info', 'Bank', 'Support', 'Browse', 'MyOffers', 'Offers', 'Inbox', 'Settle'].forEach(v => {
      const el = document.getElementById('myPage' + v + 'View');
      if (el) el.classList.toggle('hidden', v !== name);
    });
    if (name === 'Inbox') renderInbox();
    if (name === 'Settle') renderMySettlements();
    if (name === 'History' || name === 'MyOffers' || name === 'Offers') setTimeout(refreshUnreadBadges, 300);
  }

  // ===== 알림함 · 안 읽은 표시 =====
  // 알림 목록은 서버(notifications)가 만든 것만 보여줌. 서버에 기능이 없으면 메뉴를 숨김.
  let inboxAvailable = false;
  function setBadge(el, n) {
    if (!el) return;
    el.textContent = n > 99 ? '99+' : String(n);
    el.style.display = n > 0 ? 'inline-block' : 'none';
  }
  async function refreshUnreadBadges() {
    if (!window.supabaseClient) return;
    const { data: { session } } = await supabaseClient.auth.getSession();
    if (!session) return;
    let notifUnread = 0, chatUnread = 0;
    const { data: unread, error } = await supabaseClient.from('notifications').select('id').is('read_at', null).limit(100);
    inboxAvailable = !error;
    const inboxItem = document.getElementById('myPageInboxMenuItem');
    if (inboxItem) inboxItem.style.display = inboxAvailable ? 'flex' : 'none';
    if (!error) notifUnread = (unread || []).length;
    const { data: rooms, error: roomErr } = await supabaseClient.rpc('chat_rooms_state');
    const roomMap = {};
    if (!roomErr && Array.isArray(rooms)) rooms.forEach(r => { roomMap[r.request_id + '|' + (r.offer_id || '')] = r.unread || 0; chatUnread += r.unread || 0; });
    setBadge(document.getElementById('myPageInboxBadge'), notifUnread);
    setBadge(document.getElementById('headerUnreadBadge'), notifUnread + chatUnread);
    document.querySelectorAll('[data-chat-room]').forEach(btn => {
      let b = btn.querySelector('.chat-unread');
      const n = roomMap[btn.dataset.chatRoom] || 0;
      if (!b && n > 0) {
        b = document.createElement('span');
        b.className = 'chat-unread';
        b.style.cssText = 'margin-left:5px; padding:0 6px; border-radius:999px; background:#ff6a3d; color:#fff; font-size:10.5px; font-weight:700;';
        btn.appendChild(b);
      }
      if (b) { b.textContent = String(n); b.style.display = n > 0 ? 'inline-block' : 'none'; }
    });
  }
  setInterval(() => { if (document.visibilityState === 'visible') refreshUnreadBadges(); }, 60000);

  async function renderInbox() {
    const box = document.getElementById('myPageInboxList');
    if (!box) return;
    box.innerHTML = '<p style="font-size:13px; color:#6c6f76;">불러오는 중...</p>';
    const { data, error } = await supabaseClient.from('notifications')
      .select('id, kind, title, body, link, request_id, created_at, read_at').order('created_at', { ascending: false }).limit(50);
    if (error) { box.innerHTML = '<p style="font-size:13px; color:#6c6f76;">알림함은 준비 중입니다.</p>'; return; }
    if (!data || !data.length) { box.innerHTML = '<p style="font-size:13px; color:#6c6f76;">받은 알림이 없습니다.</p>'; return; }
    box.innerHTML = data.map(n => `<button type="button" class="inbox-item" data-inbox-id="${n.id}" style="display:block; width:100%; text-align:left; border:1px solid #ddd6c5; border-radius:10px; padding:11px 12px; margin-bottom:8px; background:${n.read_at ? '#fff' : '#fff6f1'}; cursor:pointer;">
        <div style="display:flex; justify-content:space-between; gap:8px;"><b style="font-size:13px; color:#23262b;">${n.read_at ? '' : '● '}${esc(n.title)}</b><span style="font-size:11px; color:#6c6f76;">${timeAgo(n.created_at)}</span></div>
        ${n.body ? `<div style="font-size:12px; color:#6c6f76; margin-top:3px;">${esc(n.body)}</div>` : ''}
      </button>`).join('');
    box.querySelectorAll('[data-inbox-id]').forEach(btn => btn.addEventListener('click', async () => {
      const n = data.find(x => x.id === btn.dataset.inboxId);
      if (!n) return;
      if (!n.read_at) {
        let failed = false;
        try { const { error: e } = await supabaseClient.rpc('mark_notifications_read', { p_ids: [n.id] }); failed = !!e; } catch (e) { failed = true; }
        if (!failed) {
          // 누른 알림만 바로 읽음으로 표시(목록 전체를 다시 그리지 않음)
          n.read_at = new Date().toISOString();
          btn.style.background = '#fff';
          const b = btn.querySelector('b');
          if (b) b.textContent = b.textContent.replace(/^● /, '');
        } else {
          console.warn('알림 읽음 처리 실패');
        }
      }
      refreshUnreadBadges();
      if (n.link) openDeepLink(n.link);
    }));
  }
  const inboxReadAllBtn = document.getElementById('inboxReadAllBtn');
  if (inboxReadAllBtn) inboxReadAllBtn.onclick = async () => {
    const { error } = await supabaseClient.rpc('mark_notifications_read', { p_ids: null });
    if (error) { alert('읽음 처리에 실패했습니다. 잠시 후 다시 시도해주세요.'); return; }
    refreshUnreadBadges();
    renderInbox();
  };

  // 알림·푸시 링크 열기
  //   /#request=<id>               내 요청이면 받은 제안·내역, 아니면 내 지원 현황 / 둘러보기
  //   /#chat=<요청 id>:<견적 id|admin>  해당 대화방 바로 열기 (서버가 참여자인지 다시 확인: 아니면 빈 방·전송 거부)
  // 로그인 전이면 링크를 기억했다가 로그인 후 열고, 권한은 로그인한 계정으로 다시 확인한다.
  const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
  const PENDING_LINK_KEY = 'pendingDeepLink';
  async function openDeepLink(link) {
    let url;
    try { url = new URL(link, window.location.origin); } catch (e) { return; }
    if (url.origin !== window.location.origin) return; // 외부 주소는 열지 않음
    if (/admin\.html$/.test(url.pathname)) { window.location.href = url.pathname + url.hash; return; }
    const { data: { session } } = await supabaseClient.auth.getSession();
    const chat = /^#chat=([0-9a-f-]{36}):([0-9a-f-]{36}|admin)$/i.exec(url.hash || '');
    const reqm = /^#request=(.+)$/.exec(url.hash || '');
    if (!session) {
      if (chat || (reqm && UUID_RE.test(reqm[1]))) {
        try { sessionStorage.setItem(PENDING_LINK_KEY, url.hash); } catch (e) { /* 무시 */ }
        alert('로그인하면 알림의 내용을 바로 열어드릴게요.');
        const loginBtnEl = document.getElementById('loginBtn');
        if (loginBtnEl) loginBtnEl.click();
      }
      return;
    }
    if (chat && UUID_RE.test(chat[1]) && (chat[2] === 'admin' || UUID_RE.test(chat[2]))) {
      const requestId = chat[1], offerId = chat[2] === 'admin' ? null : chat[2];
      const { data: req } = await supabaseClient.from('work_requests').select('id, user_id').eq('id', requestId).maybeSingle();
      let role = null;
      if (req && req.user_id === session.user.id) role = 'customer';
      else if (offerId) {
        const { data: off } = await supabaseClient.from('offers').select('id').eq('id', offerId).eq('company_id', session.user.id).maybeSingle();
        if (off) role = 'company';
      }
      if (!role) { alert('이 대화를 열 수 있는 계정이 아닙니다. 다른 계정으로 로그인했는지 확인해주세요.'); return; }
      await openChatModal(requestId, offerId, role, role === 'company' ? '고객과 채팅' : (offerId ? '업체와 채팅' : '문의 채팅'));
      return;
    }
    if (!reqm || !UUID_RE.test(reqm[1])) { await openMyPageModal(); return; }
    const requestId = reqm[1];
    await openMyPageModal();
    const { data: req } = await supabaseClient.from('work_requests').select('id, user_id, status').eq('id', requestId).maybeSingle();
    if (req && req.user_id === session.user.id) {
      if (req.status === 'pending') { await openOffersView(requestId); return; }
      showMyPageView('History');
      await renderMyPageRequestHistory(session.user.id);
      return;
    }
    const { data: mine } = await supabaseClient.from('offers').select('id').eq('request_id', requestId).eq('company_id', session.user.id).limit(1);
    showMyPageView((mine && mine.length) ? 'MyOffers' : 'Browse');
  }
  let deepLinkBusy = false;
  async function handleDeepLink() {
    if (deepLinkBusy) return;
    let h = window.location.hash || '';
    if (/^#(request|chat)=/.test(h)) {
      history.replaceState(null, '', window.location.pathname + window.location.search);
    } else {
      // 로그인 전에 기억해 둔 링크
      const { data: { session } } = await supabaseClient.auth.getSession();
      if (!session) return;
      try { h = sessionStorage.getItem(PENDING_LINK_KEY) || ''; } catch (e) { h = ''; }
      if (!h) return;
    }
    const { data: { session } } = await supabaseClient.auth.getSession();
    if (session) { try { sessionStorage.removeItem(PENDING_LINK_KEY); } catch (e) { /* 무시 */ } }
    deepLinkBusy = true;
    try { await openDeepLink('/' + h); } finally { deepLinkBusy = false; }
  }

  // ===== 내 정산 (업체·작업자) =====
  // 서버(my_settlements)가 계산한 값만 표시. 실제 지급(송금)은 별도 승인 전까지 잠금.
  const SETTLE_STATUS_LABELS = { scheduled: '작업 완료 대기', ready: '지급 대기', on_hold: '보류', paid_out: '지급 완료', cancelled: '취소' };
  async function renderMySettlements() {
    const box = document.getElementById('myPageSettleList');
    if (!box) return;
    box.innerHTML = '<p style="font-size:13px; color:#6c6f76;">불러오는 중...</p>';
    const { data, error } = await supabaseClient.rpc('my_settlements');
    if (error) { box.innerHTML = '<p style="font-size:13px; color:#6c6f76;">정산 조회는 준비 중입니다.</p>'; return; }
    if (!data || !data.length) { box.innerHTML = '<p style="font-size:13px; color:#6c6f76;">아직 정산 내역이 없습니다.</p>'; return; }
    const sum = st => data.filter(x => x.status === st).reduce((a, x) => a + (x.payout_amount || 0), 0);
    box.innerHTML = `<div style="display:grid; grid-template-columns:repeat(3,1fr); gap:6px; margin-bottom:10px; font-size:11.5px; text-align:center;">
        <div style="background:#f0ece2; border-radius:8px; padding:8px;">작업 완료 대기<br><b>${formatWon(sum('scheduled'))}</b></div>
        <div style="background:#f0ece2; border-radius:8px; padding:8px;">지급 대기<br><b>${formatWon(sum('ready'))}</b></div>
        <div style="background:#f0ece2; border-radius:8px; padding:8px;">지급 완료<br><b>${formatWon(sum('paid_out'))}</b></div>
      </div>
      <p style="font-size:11px; color:#6c6f76; margin:0 0 8px;">결제 금액 기준으로 서버가 계산한 값입니다. 실제 지급은 운영 승인 후 진행됩니다.</p>`
      + data.map(x => `<div class="settle-item" style="border:1px solid #ddd6c5; border-radius:10px; padding:11px 12px; margin-bottom:8px; background:#fff; font-size:12.5px;">
        <div style="display:flex; justify-content:space-between;"><b>${esc(REQUEST_TYPE_LABELS[x.request_type] || x.request_type || '')}</b><span style="color:${x.status === 'on_hold' ? '#c2410c' : '#1d3557'}; font-weight:700;">${esc(SETTLE_STATUS_LABELS[x.status] || x.status)}</span></div>
        <div style="color:#6c6f76; margin-top:4px;">금액 ${formatWon(x.gross_amount)}${x.payee_fee ? ' − 수수료 ' + formatWon(x.payee_fee) : ''} = <b style="color:#23262b;">${formatWon(x.payout_amount)}</b></div>
        ${x.hold_reason ? `<div style="color:#c2410c; margin-top:3px;">보류 사유: ${esc(x.hold_reason)}</div>` : ''}
        <div style="color:#9a9da3; font-size:11px; margin-top:3px;">${new Date(x.created_at).toLocaleDateString('ko-KR')}${x.paid_out_at ? ' · 지급 ' + new Date(x.paid_out_at).toLocaleDateString('ko-KR') : ''}</div>
      </div>`).join('');
  }

  document.querySelectorAll('[data-mypage-target]').forEach(btn => {
    btn.addEventListener('click', () => showMyPageView(btn.dataset.mypageTarget));
  });
  document.querySelectorAll('[data-mypage-back]').forEach(btn => {
    btn.addEventListener('click', () => showMyPageView('Home'));
  });

  const myPageLogoutMenuItem = document.getElementById('myPageLogoutMenuItem');
  if (myPageLogoutMenuItem) {
    myPageLogoutMenuItem.onclick = async () => {
      await supabaseClient.auth.signOut();
      closeAllModals();
      refreshAuthUI();
    };
  }

  let myPageCurrentUserId = null;
  let myPageExistingPortfolioPhotos = [];

  function renderExistingPortfolioPhotos() {
    const box = document.getElementById('myPageExistingPortfolioPhotos');
    if (!box) return;
    box.innerHTML = '';
    myPageExistingPortfolioPhotos.forEach((url, idx) => {
      const wrap = document.createElement('div');
      wrap.style.cssText = 'position:relative;';
      const img = document.createElement('img');
      img.src = url;
      img.style.cssText = 'width:100%; height:70px; object-fit:cover; border-radius:8px; border:1px solid #ddd6c5;';
      const removeBtn = document.createElement('button');
      removeBtn.type = 'button';
      removeBtn.innerText = '×';
      removeBtn.style.cssText = 'position:absolute; top:-6px; right:-6px; width:20px; height:20px; border-radius:50%; border:none; background:#ef4444; color:#fff; font-size:14px; line-height:1; cursor:pointer;';
      removeBtn.addEventListener('click', (e) => {
        e.stopPropagation();
        myPageExistingPortfolioPhotos.splice(idx, 1);
        renderExistingPortfolioPhotos();
      });
      wrap.appendChild(img);
      wrap.appendChild(removeBtn);
      box.appendChild(wrap);
    });
  }

  async function openMyPageModal() {
    if (!window.supabaseClient) return;
    const { data: { session } } = await supabaseClient.auth.getSession();
    if (!session || !session.user) return;
    const { data: profile } = await supabaseClient
      .from('profiles')
      .select('user_type, company_name, business_reg_no, worker_types, address, bank_name, bank_account_number, account_holder, phone, intro, specialties, career_years, certifications, portfolio_photos, service_area, age_range, equipment, is_foreign, visa_type, founding_member')
      .eq('id', session.user.id)
      .maybeSingle();
    if (!profile) return;

    myPageCurrentUserId = session.user.id;

    const typeLabel = { user: '일반 사용자', company: '업체', worker: '작업자' }[profile.user_type] || '일반 사용자';
    const socialName = getSocialName(session.user);
    const displayName = profile.company_name || socialName || profile.phone || '회원';

    document.getElementById('myPageDisplayName').innerText = displayName + '님';
    document.getElementById('myPageTypeBadge').innerText = typeLabel;
    document.getElementById('myPageAvatarInitial').innerText = displayName.charAt(0);
    document.getElementById('myPageUserType').value = typeLabel;
    document.getElementById('myPageAddress').value = profile.address || '';

    const provider = session.user.app_metadata && session.user.app_metadata.provider;
    document.getElementById('myPageLoginId').value =
      profile.phone || (provider === 'kakao' ? '카카오 계정으로 로그인' : (session.user.email || '-'));
    const passwordSection = document.getElementById('myPagePasswordSection');
    if (passwordSection) passwordSection.classList.toggle('hidden', provider !== 'email');

    const companyFields = document.getElementById('myPageCompanyFields');
    const workerFields = document.getElementById('myPageWorkerFields');
    const bankMenuItem = document.getElementById('myPageBankMenuItem');

    companyFields.classList.add('hidden');
    workerFields.classList.add('hidden');
    bankMenuItem.style.display = (profile.user_type === 'company' || profile.user_type === 'worker') ? 'flex' : 'none';
    const isProvider = (profile.user_type === 'company' || profile.user_type === 'worker');
    const browseMenuItem = document.getElementById('myPageBrowseMenuItem');
    const myOffersMenuItem = document.getElementById('myPageMyOffersMenuItem');
    if (browseMenuItem) browseMenuItem.style.display = isProvider ? 'flex' : 'none';
    if (myOffersMenuItem) myOffersMenuItem.style.display = isProvider ? 'flex' : 'none';
    const settleMenuItem = document.getElementById('myPageSettleMenuItem');
    if (settleMenuItem) settleMenuItem.style.display = isProvider ? 'flex' : 'none';
    refreshUnreadBadges();
    const notifySection = document.getElementById('myPageNotifySection');
    if (notifySection) notifySection.classList.toggle('hidden', !isProvider);
    if (isProvider && window.__checkNotifyStatus) window.__checkNotifyStatus();
    if (isProvider) loadNotifyRegions(profile);

    const convertBtnByType = { user: 'convertToUserBtn', company: 'convertToCompanyBtn', worker: 'convertToWorkerBtn' };
    Object.entries(convertBtnByType).forEach(([type, btnId]) => {
      const btn = document.getElementById(btnId);
      if (btn) btn.style.display = (profile.user_type === type) ? 'none' : 'block';
    });

    if (profile.user_type === 'company') {
      companyFields.classList.remove('hidden');
      document.getElementById('myPageCompanyName').value = profile.company_name || '';
      document.getElementById('myPageBusinessNum').value = profile.business_reg_no || '';
      document.getElementById('myPageIntro').value = profile.intro || '';
      document.getElementById('myPageCareerYears').value = profile.career_years || '';
      document.getElementById('myPageCertifications').value = profile.certifications || '';
      document.getElementById('myPageServiceArea').value = profile.service_area || '';
      document.querySelectorAll('#myPageSpecialtiesGroup .specialty-btn').forEach(btn => {
        btn.classList.toggle('selected', (profile.specialties || []).includes(btn.dataset.value));
      });
      myPageExistingPortfolioPhotos = profile.portfolio_photos || [];
      renderExistingPortfolioPhotos();
    } else if (profile.user_type === 'worker') {
      workerFields.classList.remove('hidden');
      document.getElementById('myPageWorkerTypesDisplay').innerText =
        (profile.worker_types && profile.worker_types.length) ? profile.worker_types.join(', ') : '등록된 공종이 없습니다';
      document.getElementById('myPageWorkerCareerYears').value = profile.career_years || '';
      document.getElementById('myPageWorkerCertifications').value = profile.certifications || '';
      document.getElementById('myPageWorkerEquipment').value = profile.equipment || '';
      document.getElementById('myPageWorkerServiceArea').value = profile.service_area || '';
      document.querySelectorAll('#myPageAgeRangeGroup .age-range-btn').forEach(btn => {
        btn.classList.toggle('selected', profile.age_range === btn.dataset.value);
      });
      document.getElementById('myPageIsForeign').checked = !!profile.is_foreign;
      document.getElementById('myPageVisaTypeGroup').classList.toggle('hidden', !profile.is_foreign);
      document.getElementById('myPageVisaType').value = profile.visa_type || '';
    }

    const foundingSection = document.getElementById('myPageFoundingSection');
    if (foundingSection) {
      if (profile.founding_member) {
        foundingSection.classList.remove('hidden');
        const { count } = await supabaseClient
          .from('work_requests')
          .select('id', { count: 'exact', head: true })
          .eq('user_id', session.user.id)
          .eq('request_type', 'manpower')
          .eq('status', 'completed');
        const completed = count || 0;
        const progress = completed % 10;
        const freeReady = completed > 0 && progress === 0;
        document.getElementById('foundingProgressText').innerText =
          freeReady ? `${completed}건 완료 — 다음 인력지원 1건 무료예요!` : `${progress} / 10건`;
        document.getElementById('foundingProgressBar').style.width = (freeReady ? 100 : progress * 10) + '%';
      } else {
        foundingSection.classList.add('hidden');
      }
    }

    document.getElementById('myPageBankName').value = profile.bank_name || '';
    document.getElementById('myPageAccountNumber').value = profile.bank_account_number || '';
    document.getElementById('myPageAccountHolder').value = profile.account_holder || '';

    renderMyPageRequestHistory(session.user.id);
    renderMyPageSupportHistory(session.user.id);
    if (profile.user_type === 'company' || profile.user_type === 'worker') {
      renderMyPageBrowseList(session.user.id, profile);
      renderMyPageMyOffers(session.user.id);
    }

    // 이미 마이페이지가 열려있는 상태에서 저장 후 새로고침하는 경우엔
    // 모달을 껐다 켜지 않는다 (불필요한 깜빡임/전환 끊김 방지)
    if (myPageModal.classList.contains('hidden')) {
      closeAllModals();
      myPageModal.classList.remove('hidden');
      showMyPageView('Home');
    }
  }

  const saveMyPageInfoBtn = document.getElementById('saveMyPageInfoBtn');
  if (saveMyPageInfoBtn) {
    saveMyPageInfoBtn.onclick = async () => {
      if (!myPageCurrentUserId) return;
      const { data: currentProfile } = await supabaseClient
        .from('profiles').select('user_type, business_reg_no').eq('id', myPageCurrentUserId).maybeSingle();

      const originalText = saveMyPageInfoBtn.innerText;
      saveMyPageInfoBtn.disabled = true;
      saveMyPageInfoBtn.innerText = '저장 중...';

      try {
        const updateFields = { address: document.getElementById('myPageAddress').value };
        if (currentProfile && currentProfile.user_type === 'company') {
          // 사업자번호를 바꾼 경우에만, 저장 전에 가입 때와 같은 진위 확인을 거침
          const newBizNo = document.getElementById('myPageBusinessNum').value.trim();
          const oldDigits = String(currentProfile.business_reg_no || '').replace(/\D/g, '');
          const newDigits = newBizNo.replace(/\D/g, '');
          if (newDigits !== oldDigits) {
            if (!isValidBizNo(newBizNo)) {
              alert('사업자등록번호가 올바르지 않아요. 숫자 10자리를 다시 확인해주세요.');
              return;
            }
            const { data: vData, error: vError } = await supabaseClient.functions.invoke('verify-business', {
              body: { businessNumber: newBizNo }
            });
            if (vError || (vData && vData.error)) {
              alert('사업자 정보 확인에 실패했어요. 잠시 후 다시 시도해주세요.');
              return;
            }
            if (!vData || !vData.valid) {
              alert((vData && vData.message) || '유효하지 않은 사업자등록번호예요. 저장하지 않았어요.');
              return;
            }
          }
          updateFields.company_name = document.getElementById('myPageCompanyName').value;
          updateFields.business_reg_no = document.getElementById('myPageBusinessNum').value;
          updateFields.intro = document.getElementById('myPageIntro').value;
          updateFields.career_years = document.getElementById('myPageCareerYears').value
            ? parseInt(document.getElementById('myPageCareerYears').value, 10) : null;
          updateFields.certifications = document.getElementById('myPageCertifications').value;
          updateFields.service_area = document.getElementById('myPageServiceArea').value;
          updateFields.specialties = Array.from(
            document.querySelectorAll('#myPageSpecialtiesGroup .specialty-btn.selected')
          ).map(btn => btn.dataset.value);

          const portfolioInput = document.getElementById('portfolioPhotoInput');
          const newPhotoUrls = await uploadPortfolioPhotos(portfolioInput, myPageCurrentUserId, 'portfolio');
          updateFields.portfolio_photos = myPageExistingPortfolioPhotos.concat(newPhotoUrls);
          if (portfolioInput && portfolioInput._resetStoredFiles) portfolioInput._resetStoredFiles();
        } else if (currentProfile && currentProfile.user_type === 'worker') {
          updateFields.career_years = document.getElementById('myPageWorkerCareerYears').value
            ? parseInt(document.getElementById('myPageWorkerCareerYears').value, 10) : null;
          updateFields.certifications = document.getElementById('myPageWorkerCertifications').value;
          updateFields.equipment = document.getElementById('myPageWorkerEquipment').value;
          updateFields.service_area = document.getElementById('myPageWorkerServiceArea').value;
          const selectedAgeBtn = document.querySelector('#myPageAgeRangeGroup .age-range-btn.selected');
          updateFields.age_range = selectedAgeBtn ? selectedAgeBtn.dataset.value : null;
          updateFields.is_foreign = document.getElementById('myPageIsForeign').checked;
          updateFields.visa_type = document.getElementById('myPageIsForeign').checked
            ? document.getElementById('myPageVisaType').value : null;
        }

        const { error } = await supabaseClient.from('profiles').update(updateFields).eq('id', myPageCurrentUserId);
        if (error) { alert('저장 중 문제가 발생했습니다: ' + error.message); return; }
        alert('저장되었습니다.');
        await openMyPageModal();
        showMyPageView('Info');
      } finally {
        saveMyPageInfoBtn.disabled = false;
        saveMyPageInfoBtn.innerText = originalText;
      }
    };
  }

  const saveMyPageBankBtn = document.getElementById('saveMyPageBankBtn');
  if (saveMyPageBankBtn) {
    saveMyPageBankBtn.onclick = async () => {
      if (!myPageCurrentUserId) return;
      const updateFields = {
        bank_name: document.getElementById('myPageBankName').value,
        bank_account_number: document.getElementById('myPageAccountNumber').value,
        account_holder: document.getElementById('myPageAccountHolder').value
      };
      const { error } = await supabaseClient.from('profiles').update(updateFields).eq('id', myPageCurrentUserId);
      if (error) { alert('저장 중 문제가 발생했습니다: ' + error.message); return; }
      alert('계좌 정보가 저장되었습니다.');
      await openMyPageModal();
      showMyPageView('Bank');
    };
  }

  const myPageIsForeignCheckbox = document.getElementById('myPageIsForeign');
  if (myPageIsForeignCheckbox) {
    myPageIsForeignCheckbox.addEventListener('change', () => {
      document.getElementById('myPageVisaTypeGroup').classList.toggle('hidden', !myPageIsForeignCheckbox.checked);
    });
  }

  const myPageEditWorkerTypesBtn = document.getElementById('myPageEditWorkerTypesBtn');
  if (myPageEditWorkerTypesBtn) {
    myPageEditWorkerTypesBtn.onclick = () => {
      signupState.oauthMode = true;
      signupState.returnToMyPage = true;
      closeAllModals();
      signupModal.classList.remove('hidden');
      signupStep1.classList.add('hidden');
      signupStep2.classList.add('hidden');
      signupStepCompany.classList.add('hidden');
      signupStep3.classList.add('hidden');
      signupStepWorker.classList.remove('hidden');
      renderWorkerTypeSelection();
    };
  }

  // 일반 사용자 → 업체/작업자 회원 유형 전환
  async function startTypeConversion(newType) {
    // 예전에 이미 입력해둔 정보(사업자정보/공종)가 남아있으면, 다시 안 물어보고 바로 전환
    if (myPageCurrentUserId) {
      const { data: existing } = await supabaseClient
        .from('profiles')
        .select('company_name, business_reg_no, worker_types')
        .eq('id', myPageCurrentUserId)
        .maybeSingle();

      if (newType === 'company' && existing && existing.company_name && existing.business_reg_no) {
        const { error } = await supabaseClient
          .from('profiles')
          .update({ user_type: 'company' })
          .eq('id', myPageCurrentUserId);
        if (error) { alert('전환 중 문제가 발생했습니다: ' + error.message); return; }
        alert('업체 회원으로 전환되었습니다. (이전에 등록하신 업체 정보를 그대로 사용해요)');
        await openMyPageModal();
        showMyPageView('Info');
        return;
      }

      if (newType === 'worker' && existing && existing.worker_types && existing.worker_types.length) {
        const { error } = await supabaseClient
          .from('profiles')
          .update({ user_type: 'worker' })
          .eq('id', myPageCurrentUserId);
        if (error) { alert('전환 중 문제가 발생했습니다: ' + error.message); return; }
        alert('작업자 회원으로 전환되었습니다. (이전에 등록하신 공종을 그대로 사용해요)');
        await openMyPageModal();
        showMyPageView('Info');
        return;
      }
    }

    // 처음 전환하는 경우엔 기존처럼 정보 입력을 받음
    signupState.type = newType;
    signupState.oauthMode = true;
    signupState.returnToMyPage = true;
    signupState.convertingType = true;
    closeAllModals();
    signupModal.classList.remove('hidden');
    signupStep1.classList.add('hidden');
    signupStep2.classList.add('hidden');
    signupStep3.classList.add('hidden');
    if (newType === 'company') {
      signupStepWorker.classList.add('hidden');
      signupStepCompany.classList.remove('hidden');
      const nextBtn = document.getElementById('nextToFinalStepFromCompanyBtn');
      if (nextBtn) nextBtn.disabled = true;
    } else {
      signupStepCompany.classList.add('hidden');
      signupStepWorker.classList.remove('hidden');
      renderWorkerTypeSelection();
    }
  }

  const convertToCompanyBtn = document.getElementById('convertToCompanyBtn');
  if (convertToCompanyBtn) convertToCompanyBtn.onclick = () => startTypeConversion('company');
  const convertToWorkerBtn = document.getElementById('convertToWorkerBtn');
  if (convertToWorkerBtn) convertToWorkerBtn.onclick = () => startTypeConversion('worker');

  const convertToUserBtn = document.getElementById('convertToUserBtn');
  if (convertToUserBtn) {
    convertToUserBtn.onclick = async () => {
      if (!myPageCurrentUserId) return;
      const confirmed = window.confirm('일반 사용자로 전환하시겠어요?');
      if (!confirmed) return;
      const { error } = await supabaseClient
        .from('profiles')
        .update({ user_type: 'user' })
        .eq('id', myPageCurrentUserId);
      if (error) { alert('전환 중 문제가 발생했습니다: ' + error.message); return; }
      alert('일반 사용자로 전환되었습니다.');
      await openMyPageModal();
    };
  }

  // --- 새 의뢰 알림 설정 (업체/작업자) ---
  function updateNotifyStatusLabel(isEnabled) {
    const label = document.getElementById('notifyStatusLabel');
    if (!label) return;
    if (isEnabled) {
      label.innerText = '● 알림 켜짐';
      label.style.color = '#0f7a44';
    } else {
      label.innerText = '● 알림 꺼짐';
      label.style.color = '#ef4444';
    }
    const enableBtn = document.getElementById('enableNotifyBtn');
    const disableBtn = document.getElementById('disableNotifyBtn');
    if (enableBtn) enableBtn.classList.toggle('hidden', isEnabled);
    if (disableBtn) disableBtn.classList.toggle('hidden', !isEnabled);
  }

  // 마이페이지 열 때마다 실제 브라우저 권한 상태를 확인해서 표시
  if (window.OneSignalDeferred) {
    OneSignalDeferred.push(async (OneSignal) => {
      window.__checkNotifyStatus = () => {
        try {
          const permitted = !!OneSignal.Notifications.permission;
          const optedIn = !!(OneSignal.User.PushSubscription && OneSignal.User.PushSubscription.optedIn);
          updateNotifyStatusLabel(permitted && optedIn);
        } catch (e) { /* 무시 */ }
      };
      window.__checkNotifyStatus();
    });
  }

  // 아이폰 + 아직 홈 화면에 추가 안 한 상태인지 확인
  function isIosNotStandalone() {
    const isIos = /iphone|ipad|ipod/i.test(navigator.userAgent);
    const isStandalone = window.navigator.standalone === true ||
      window.matchMedia('(display-mode: standalone)').matches;
    return isIos && !isStandalone;
  }

  const enableNotifyBtn = document.getElementById('enableNotifyBtn');
  if (enableNotifyBtn) {
    enableNotifyBtn.onclick = async () => {
      if (isIosNotStandalone()) {
        closeAllModals();
        const guideModal = document.getElementById('iosAddHomeModal');
        if (guideModal) guideModal.classList.remove('hidden');
        return;
      }
      if (!window.OneSignalDeferred) { alert('알림 서비스 연결에 문제가 있습니다.'); return; }
      OneSignalDeferred.push(async (OneSignal) => {
        try {
          await OneSignal.Notifications.requestPermission();
          const granted = !!OneSignal.Notifications.permission;

          if (!granted) {
            if (window.__checkNotifyStatus) window.__checkNotifyStatus();
            alert('알림이 차단되어 있어요. 브라우저 주소창 왼쪽의 자물쇠(또는 정보) 아이콘 → 사이트 설정에서 "알림"을 허용으로 바꿔주세요.');
            return;
          }

          if (OneSignal.User.PushSubscription && OneSignal.User.PushSubscription.optIn) {
            await OneSignal.User.PushSubscription.optIn();
          }

          const { data: { session } } = await supabaseClient.auth.getSession();
          if (!session) return;
          const { data: profile } = await supabaseClient
            .from('profiles')
            .select('user_type, specialties')
            .eq('id', session.user.id)
            .maybeSingle();
          if (!profile) return;

          if (profile.user_type === 'company' && profile.specialties && profile.specialties.length) {
            const tags = {};
            profile.specialties.forEach(s => { tags[s] = '1'; });
            OneSignal.User.addTags(tags);
          } else if (profile.user_type === 'worker') {
            OneSignal.User.addTag('manpower', '1');
          }

          // 서버가 회원 ID로 대상 기기를 찾도록 연결 (기기 등록)
          try { if (OneSignal.login) await OneSignal.login(session.user.id); } catch (e) { /* 무시 */ }
          // 휴대폰 푸시 동의(서버). 알림함은 동의와 상관없이 항상 받음
          try { await supabaseClient.rpc('set_push_enabled', { p_on: true }); } catch (e) { /* 서버 기능 없음 */ }
          const regionChecks = document.getElementById('notifyRegionChecks');
          if (regionChecks && regionChecks.querySelector('input:checked')) await saveNotifyPreferences(true);

          if (window.__checkNotifyStatus) window.__checkNotifyStatus();
          alert('알림 설정이 완료되었습니다. 등록하신 분야의 새 의뢰가 올라오면 알려드릴게요.');
        } catch (err) {
          console.error('알림 설정 오류:', err);
          alert('알림 설정 중 문제가 발생했습니다: ' + (err.message || err));
        }
      });
    };
  }

  // 알림 받을 지역·분야 (서버가 이 설정으로 받을 사람을 정함). 서버에 기능이 없으면 숨김.
  const NOTIFY_REGIONS = ['전국','서울','부산','대구','인천','광주','대전','울산','세종','경기','강원','충북','충남','전북','전남','경북','경남','제주'];
  const NOTIFY_COMPANY_TRADES = ['demolition','waste','restoration','electric','pipe','other'];
  // 작업자: 가입 때 고른 작업 유형 → 단가표 직종(중분류)으로 변환. 고른 적 없는 직종은 넣지 않음.
  function workerTradesOf(workerTypes) {
    const out = new Set();
    Object.values(MANPOWER_HIERARCHY).forEach(mids => Object.entries(mids).forEach(([mid, items]) => {
      if ((workerTypes || []).some(t => Object.prototype.hasOwnProperty.call(items, t))) out.add(mid);
    }));
    return Array.from(out);
  }
  let notifyProfileCache = null;
  async function loadNotifyRegions(profile) {
    const box = document.getElementById('notifyRegionBox');
    const checks = document.getElementById('notifyRegionChecks');
    if (!box || !checks) return;
    const { data: { session } } = await supabaseClient.auth.getSession();
    if (!session) return;
    const { data: pref, error } = await supabaseClient.from('notification_preferences').select('regions, trades, new_request_push').eq('user_id', session.user.id).maybeSingle();
    if (error) { box.classList.add('hidden'); return; }
    notifyProfileCache = profile;
    const chosen = new Set((pref && pref.regions) || []);
    checks.innerHTML = NOTIFY_REGIONS.map(r => `<label style="display:flex; gap:3px; align-items:center;"><input type="checkbox" value="${r}" ${chosen.has(r) ? 'checked' : ''}>${r}</label>`).join('');
    box.classList.remove('hidden');
  }
  async function saveNotifyPreferences(push) {
    const checks = document.getElementById('notifyRegionChecks');
    const regions = checks ? Array.from(checks.querySelectorAll('input:checked')).map(i => i.value) : [];
    const { data: { session } } = await supabaseClient.auth.getSession();
    if (!session) return { error: { message: '로그인이 필요합니다.' } };
    const { data: prof } = await supabaseClient.from('profiles').select('user_type, specialties, worker_types').eq('id', session.user.id).maybeSingle();
    const p = prof || notifyProfileCache || {};
    const trades = p.user_type === 'worker' ? workerTradesOf(p.worker_types)
      : (p.specialties || []).filter(t => NOTIFY_COMPANY_TRADES.includes(t));
    return supabaseClient.rpc('set_notification_preferences', { p_new_request_push: push, p_regions: regions, p_trades: trades });
  }
  const saveNotifyRegionBtn = document.getElementById('saveNotifyRegionBtn');
  if (saveNotifyRegionBtn) {
    saveNotifyRegionBtn.onclick = async () => {
      const checks = document.getElementById('notifyRegionChecks');
      if (!checks || !checks.querySelector('input:checked')) { alert('알림 받을 지역을 하나 이상 선택해주세요.'); return; }
      const { error } = await saveNotifyPreferences(true);
      if (error) { alert('저장에 실패했습니다: ' + error.message); return; }
      alert('알림 받을 지역을 저장했습니다.');
    };
  }

  const disableNotifyBtn = document.getElementById('disableNotifyBtn');
  if (disableNotifyBtn) {
    disableNotifyBtn.onclick = async () => {
      if (!window.OneSignalDeferred) return;
      OneSignalDeferred.push(async (OneSignal) => {
        try {
          if (OneSignal.User.PushSubscription && OneSignal.User.PushSubscription.optOut) {
            await OneSignal.User.PushSubscription.optOut();
          }
          // 푸시 동의만 끔(지역·분야 설정과 알림함은 유지)
          try { await supabaseClient.rpc('set_push_enabled', { p_on: false }); } catch (e) { /* 서버 기능 없음 */ }
          if (window.__checkNotifyStatus) window.__checkNotifyStatus();
          alert('휴대폰 푸시를 껐습니다. 새 알림은 마이페이지 > 알림함에서 계속 확인할 수 있어요.');
        } catch (err) {
          console.error('알림 끄기 오류:', err);
          alert('알림을 끄는 중 문제가 발생했습니다: ' + (err.message || err));
        }
      });
    };
  }

  const changeMyPagePasswordBtn = document.getElementById('changeMyPagePasswordBtn');
  if (changeMyPagePasswordBtn) {
    changeMyPagePasswordBtn.onclick = async () => {
      const pw = document.getElementById('myPageNewPassword').value;
      const pwConfirm = document.getElementById('myPageNewPasswordConfirm').value;
      if (pw.length < 6) { alert('비밀번호는 6자 이상이어야 합니다.'); return; }
      if (pw !== pwConfirm) { alert('비밀번호가 일치하지 않습니다.'); return; }
      const originalText = changeMyPagePasswordBtn.innerText;
      changeMyPagePasswordBtn.disabled = true;
      changeMyPagePasswordBtn.innerText = '변경 중...';
      const { error } = await supabaseClient.auth.updateUser({ password: pw });
      changeMyPagePasswordBtn.disabled = false;
      changeMyPagePasswordBtn.innerText = originalText;
      if (error) { alert('비밀번호 변경에 실패했습니다: ' + translateAuthError(error.message)); return; }
      alert('비밀번호가 변경되었습니다.');
      document.getElementById('myPageNewPassword').value = '';
      document.getElementById('myPageNewPasswordConfirm').value = '';
    };
  }

  function goToSignupStep3() {
    signupStep2.classList.add('hidden');
    signupStepCompany.classList.add('hidden');
    signupStepWorker.classList.add('hidden');
    signupStep3.classList.remove('hidden');
    document.getElementById('signupPhone').value = signupState.phone;
  }

  // --- 5. 인력 지원 요청: 화면에서 바로 직종 선택 + 시간대별 단가 ---
  const MP_SLOTS = {
    '종일': { start: '08:00', end: '17:00', hours: 8 },
    '오전 반일': { start: '08:00', end: '12:00', hours: 4 },
    '오후 반일': { start: '13:00', end: '17:00', hours: 4 },
    '아무때나 3시간': { start: '', end: '', hours: 3 },
    '직접 입력': { start: '', end: '', hours: null }
  };
  const MP_COEF_3H = 0.65;     // 3시간 이하 (반일과 같은 비율)
  const MP_COEF_HALF = 0.65;   // 4시간(반일)
  const mpState = { slot: '종일', cat: Object.keys(MANPOWER_HIERARCHY)[0], trade: '', items: [] };

  const mpStartEl = document.getElementById('manpowerStartTime');
  const mpEndEl = document.getElementById('manpowerEndTime');

  function mpTimeToMin(v) {
    if (!v) return null;
    const [h, m] = v.split(':').map(Number);
    return h * 60 + m;
  }

  // 실제 근무시간(시간). 직접입력은 시작~종료에서 점심 1시간(6시간 이상일 때)을 뺀다
  function mpWorkHours() {
    const slot = MP_SLOTS[mpState.slot];
    if (slot.hours != null) return slot.hours;
    const sm = mpTimeToMin(mpStartEl && mpStartEl.value);
    const em = mpTimeToMin(mpEndEl && mpEndEl.value);
    if (sm == null || em == null || em <= sm) return null;
    let span = (em - sm) / 60;
    if (span >= 6) span -= 1;
    return span;
  }

  // 기본 단가(일당) → 시간대 반영 단가
  // '개인장비지참' 항목은 장비비 5만원이 단가에 포함되어 있고, 이 금액은 근무시간과 상관없이 줄이지 않는다
  const MP_EQUIP_FEE = 50000;
  function mpAdjustWage(base, name) {
    const fee = (name && name.indexOf('개인장비지참') >= 0) ? MP_EQUIP_FEE : 0;
    return mpAdjustLabor(base - fee) + fee;
  }
  // 수수료 정책 (대표 확정 2026-12-16, 서버 fee_policies 'manpower' v1-2026-12-16 과 같은 값)
  //  - 사업자 수수료: 작업자 1인 1일 10,000원 (반일도 동일)
  //  - 작업자 수수료 10%: 고정 인건비 수정 지시(2026-12-25)에 따라 잠금(미적용). 서버 설정 manpower_worker_fee_enabled=false.
  // 여기 금액은 화면 안내용 "예상" 금액이며, 실제 결제·정산 금액은 서버(create_payment_intent)가 정책 버전으로 계산한다.
  const MP_BUSINESS_FEE_PER_WORKER_DAY = 10000;
  const MP_WORKER_FEE_RATE = 0; // 잠금 해제는 대표 승인 후 서버 설정으로만
  // 1인 1일 인건비 (시간대 반영). 개인장비지참 장비비는 근무시간과 상관없이 줄이지 않는다.
  function mpLabor(base, name) {
    const fee = (name && name.indexOf('개인장비지참') >= 0) ? MP_EQUIP_FEE : 0;
    return mpAdjustLabor(base - fee) + fee;
  }
  // 사업자(의뢰인)가 내는 1인 1일 금액 = 인건비 + 사업자 수수료
  function mpPrice(base, name) { return mpLabor(base, name) + MP_BUSINESS_FEE_PER_WORKER_DAY; }
  // 작업자가 받는 1인 1일 예상 금액 = 공고 인건비 (작업자 수수료 잠금 중)
  function mpWorkerPay(base, name) {
    const labor = mpLabor(base, name);
    return labor - Math.floor(labor * MP_WORKER_FEE_RATE);
  }
  function mpAdjustLabor(base) {
    const h = mpWorkHours();
    if (h == null) return base;
    let w;
    if (h <= 3) w = base * MP_COEF_3H;
    else if (h <= 4) w = base * (MP_COEF_3H + (MP_COEF_HALF - MP_COEF_3H) * (h - 3));
    else if (h <= 8) w = base * (MP_COEF_HALF + (1 - MP_COEF_HALF) * (h - 4) / 4);
    else w = base + (h - 8) * (base / 8) * 1.5; // 8시간 초과분은 시급 1.5배
    return Math.round(w / 1000) * 1000;
  }

  function mpFindNode(path) {
    let node = MANPOWER_HIERARCHY;
    for (const k of path) node = node && node[k];
    return node;
  }

  function mpRenderSlots() {
    document.querySelectorAll('#mpSlotList .mp-slot').forEach(b => b.classList.toggle('selected', b.dataset.slot === mpState.slot));
    const custom = document.getElementById('mpCustomTime');
    if (custom) custom.style.display = mpState.slot === '직접 입력' ? 'block' : 'none';
    const hidden = document.getElementById('manpowerTimeSlot');
    if (hidden) hidden.value = mpState.slot;
    const note = document.getElementById('mpTimeNote');
    if (!note) return;
    const slot = MP_SLOTS[mpState.slot];
    if (mpState.slot === '종일') note.innerText = '08:00 ~ 17:00 · 8시간 기준(점심 1시간 제외) · 기본 단가 100%';
    else if (mpState.slot === '오전 반일' || mpState.slot === '오후 반일') note.innerText = `${slot.start} ~ ${slot.end} · 4시간 · 기본 단가의 ${Math.round(MP_COEF_HALF * 100)}%`;
    else if (mpState.slot === '아무때나 3시간') note.innerText = `하루 중 3시간 · 기본 단가의 ${Math.round(MP_COEF_3H * 100)}% · 작업 시작 시각은 인력이 정해진 뒤 마이페이지에서 확정해주세요.`;
    else {
      const h = mpWorkHours();
      note.innerText = h == null ? '시작·종료 시각을 입력해주세요.' : `${h}시간 기준 단가 적용 (6시간 이상이면 점심 1시간 제외${h > 8 ? ', 8시간 초과분은 시급의 1.5배' : ''})`;
    }
  }

  function mpRenderCats() {
    const box = document.getElementById('mpCatTabs');
    if (!box) return;
    box.innerHTML = '';
    Object.keys(MANPOWER_HIERARCHY).forEach(cat => {
      const b = document.createElement('button');
      b.type = 'button';
      b.className = 'mp-tab' + (cat === mpState.cat ? ' selected' : '');
      b.dataset.cat = cat;
      b.innerText = cat;
      box.appendChild(b);
    });
  }

  function mpRenderTrades() {
    const box = document.getElementById('mpTradeList');
    if (!box) return;
    box.innerHTML = '';
    Object.keys(MANPOWER_HIERARCHY[mpState.cat] || {}).forEach(trade => {
      const b = document.createElement('button');
      b.type = 'button';
      b.className = 'mp-chip mp-trade' + (trade === mpState.trade ? ' selected' : '');
      b.dataset.trade = trade;
      b.innerText = trade;
      box.appendChild(b);
    });
  }

  function mpRenderDetails() {
    const box = document.getElementById('mpDetailList');
    if (!box) return;
    box.innerHTML = '';
    if (!mpState.trade) {
      box.innerHTML = '<p class="mp-hint">직종을 선택하면 작업 종류가 나옵니다.</p>';
      return;
    }
    const node = mpFindNode([mpState.cat, mpState.trade]) || {};
    Object.keys(node).forEach(name => {
      const base = node[name];
      const added = mpState.items.some(i => i.trade === mpState.trade && i.name === name);
      const b = document.createElement('button');
      b.type = 'button';
      b.className = 'mp-detail-row' + (added ? ' selected' : '');
      b.dataset.name = name;
      b.innerHTML = `<span>${added ? '✓ ' : ''}${name}</span><span class="mp-price">${mpPrice(base, name).toLocaleString()}원</span>`;
      box.appendChild(b);
    });
  }

  function mpRenderSelected() {
    const wrap = document.getElementById('mpSelectedBox');
    const list = document.getElementById('mpSelectedList');
    if (!wrap || !list) return;
    wrap.style.display = mpState.items.length ? 'block' : 'none';
    list.innerHTML = '';
    mpState.items.forEach((it, idx) => {
      const row = document.createElement('div');
      row.className = 'mp-selected-item';
      row.innerHTML = `
        <div class="mp-selected-name">${it.name}<small>${it.trade} · 1인 ${mpPrice(it.base, it.name).toLocaleString()}원</small></div>
        <div class="mp-stepper">
          <button type="button" data-mp-minus="${idx}">−</button>
          <span>${it.count}</span>
          <button type="button" data-mp-plus="${idx}">+</button>
        </div>
        <button type="button" class="mp-remove" data-mp-remove="${idx}">&times;</button>`;
      list.appendChild(row);
    });
  }

  function mpUpdateSummary() {
    const days = parseInt((document.getElementById('manpowerWorkDays') || {}).value) || 1;
    let sum = 0;
    mpState.items.forEach(i => { sum += mpPrice(i.base, i.name) * i.count; });
    const total = sum * days;
    const set = (id, v) => { const el = document.getElementById(id); if (el) el.innerText = v; };
    set('totalAmountDisplay', total.toLocaleString() + '원');
    set('mpBarTotal', total.toLocaleString() + '원');
    // 요청 내용을 저장할 수 있게 숨김 입력칸에 JSON으로 보관
    const json = document.getElementById('manpowerItemsJson');
    if (json) {
      json.value = JSON.stringify(mpState.items.map(i => ({
        group: i.group, trade: i.trade, name: i.name,
        base_wage: i.base, labor_wage: mpLabor(i.base, i.name), unit_wage: mpPrice(i.base, i.name), worker_wage: mpWorkerPay(i.base, i.name), count: i.count
      })));
    }
  }
  const updateManpowerSummary = mpUpdateSummary;
  // 서버(upsert_manpower_posting)에 보낼 모집 조건. 금액은 보내지 않는다(서버가 단가표로 계산).
  window.buildManpowerPostingArgs = function () {
    return {
      p_time_slot: mpState.slot,
      p_start_time: (mpStartEl && mpStartEl.value) || null,
      p_end_time: (mpEndEl && mpEndEl.value) || null,
      p_work_days: parseInt((document.getElementById('manpowerWorkDays') || {}).value, 10) || 1,
      p_items: mpState.items.map(i => ({ key: i.group + '/' + i.trade + '/' + i.name, count: i.count }))
    };
  };

  function mpRenderAll() {
    mpRenderSlots(); mpRenderCats(); mpRenderTrades(); mpRenderDetails(); mpRenderSelected(); mpUpdateSummary();
  }

  function mpApplySlot(name) {
    mpState.slot = name;
    const slot = MP_SLOTS[name];
    if (mpStartEl && mpEndEl) {
      if (name === '직접 입력') {
        if (!mpStartEl.value) mpStartEl.value = '08:00';
        if (!mpEndEl.value) mpEndEl.value = '17:00';
      } else {
        mpStartEl.value = slot.start;
        mpEndEl.value = slot.end;
      }
    }
    mpRenderAll();
  }

  window.resetManpowerForm = function () {
    mpState.items = [];
    mpState.trade = '';
    mpState.cat = Object.keys(MANPOWER_HIERARCHY)[0];
    const days = document.getElementById('manpowerWorkDays');
    if (days) days.value = '1';
    mpApplySlot('종일');
  };

  document.addEventListener('click', (e) => {
    const slotBtn = e.target.closest('.mp-slot');
    if (slotBtn) return mpApplySlot(slotBtn.dataset.slot);
    const tab = e.target.closest('.mp-tab');
    if (tab) { mpState.cat = tab.dataset.cat; mpState.trade = ''; mpRenderCats(); mpRenderTrades(); mpRenderDetails(); return; }
    const trade = e.target.closest('.mp-trade');
    if (trade) { mpState.trade = trade.dataset.trade; mpRenderTrades(); mpRenderDetails(); return; }
    const detail = e.target.closest('.mp-detail-row');
    if (detail) {
      const name = detail.dataset.name;
      const idx = mpState.items.findIndex(i => i.trade === mpState.trade && i.name === name);
      if (idx >= 0) mpState.items.splice(idx, 1);
      else mpState.items.push({ group: mpState.cat, trade: mpState.trade, name, base: mpFindNode([mpState.cat, mpState.trade])[name], count: 1 });
      mpRenderDetails(); mpRenderSelected(); mpUpdateSummary();
      return;
    }
    const minus = e.target.closest('[data-mp-minus]');
    const plus = e.target.closest('[data-mp-plus]');
    const rem = e.target.closest('[data-mp-remove]');
    if (minus) { const it = mpState.items[+minus.dataset.mpMinus]; if (it && it.count > 1) it.count--; }
    else if (plus) { const it = mpState.items[+plus.dataset.mpPlus]; if (it && it.count < 20) it.count++; }
    else if (rem) { mpState.items.splice(+rem.dataset.mpRemove, 1); mpRenderDetails(); }
    else return;
    mpRenderSelected(); mpUpdateSummary();
  });

  ['manpowerWorkDays', 'manpowerStartTime', 'manpowerEndTime'].forEach(id => {
    const el = document.getElementById(id);
    if (!el) return;
    el.addEventListener('input', () => { mpRenderSlots(); mpRenderDetails(); mpRenderSelected(); mpUpdateSummary(); });
  });

  mpRenderAll();

  // --- 6. 기타 서비스 및 모달 ---
  if (typeof confirmServiceBtn !== 'undefined' && confirmServiceBtn) {
    confirmServiceBtn.onclick = () => {
      const selected = document.querySelector('.service-item-btn.selected');
      if (!selected) return alert('서비스를 선택해주세요.');
      const txt = selected.dataset.service; closeAllModals();
      if (txt === 'demolition') demolitionModal.classList.remove('hidden');
      else if (txt === 'waste') wasteModal.classList.remove('hidden');
      else if (txt === 'electric') electricModal.classList.remove('hidden');
      else if (txt === 'pipe') pipeModal.classList.remove('hidden');
        else if (txt === 'other') otherRequestModal.classList.remove('hidden');
    };
  } else {
    // confirmServiceBtn이 정의되지 않았을 경우를 대비
    const confirmBtn = document.getElementById('confirmServiceBtn');
    if (confirmBtn) {
      confirmBtn.onclick = () => {
        const selected = document.querySelector('.service-item-btn.selected');
        if (!selected) return alert('서비스를 선택해주세요.');
        const txt = selected.dataset.service; closeAllModals();
        if (txt === 'demolition') demolitionModal.classList.remove('hidden');
        else if (txt === 'waste') wasteModal.classList.remove('hidden');
          else if (txt === 'electric') electricModal.classList.remove('hidden');
        else if (txt === 'pipe') pipeModal.classList.remove('hidden');
        else if (txt === 'other') otherRequestModal.classList.remove('hidden');
      };
    }
  }

  document.querySelectorAll('.service-item-btn').forEach(btn => { btn.onclick = () => { document.querySelectorAll('.service-item-btn').forEach(b => b.classList.remove('selected')); btn.classList.add('selected'); }; });

  // .env-selection 안의 버튼들은 라디오처럼 하나만 선택되도록 처리
  document.addEventListener('click', (e) => {
    const btn = e.target.closest('.type-btn');
    if (!btn || btn.classList.contains('manpower-type-btn') || btn.closest('#manpowerTypeModal') || btn.closest('#signupModal')) return;
    const radioContainer = btn.closest('.env-selection');
    if (radioContainer) {
      radioContainer.querySelectorAll('.type-btn').forEach(b => { if (b !== btn) b.classList.remove('selected'); });
    }
    btn.classList.toggle('selected');
  });

  // 철거: '원상복구 필요' 선택 시에만 복구 항목 노출
  document.addEventListener('click', (e) => {
    if (!e.target.closest('.demo-restore-opt-btn')) return;
    const yes = document.getElementById('demoRestoreYesBtn');
    const group = document.getElementById('demoRestoreScopeGroup');
    if (!yes || !group) return;
    const show = yes.classList.contains('selected');
    group.classList.toggle('hidden', !show);
    if (!show) group.querySelectorAll('.type-btn.selected').forEach(b => b.classList.remove('selected'));
  });

  // --- 7. 작업 요청 폼 제출 (실제 저장) ---
  const submitDemolitionBtn = document.getElementById('submitDemolitionBtn');
  if (submitDemolitionBtn) {
    submitDemolitionBtn.onclick = () => saveWorkRequest('demolition', demolitionModal, document.getElementById('photoInput'), submitDemolitionBtn);
  }

  const submitWasteBtn = document.getElementById('submitWasteBtn');
  if (submitWasteBtn) {
    submitWasteBtn.onclick = () => saveWorkRequest('waste', wasteModal, document.getElementById('wastePhotoInput'), submitWasteBtn);
  }

  const submitElectricBtn = document.getElementById('submitElectricBtn');
  if (submitElectricBtn) {
    submitElectricBtn.onclick = () => saveWorkRequest('electric', electricModal, document.getElementById('electricPhotoInput'), submitElectricBtn);
  }

  const submitPipeBtn = document.getElementById('submitPipeBtn');
  if (submitPipeBtn) {
    submitPipeBtn.onclick = () => saveWorkRequest('pipe', pipeModal, document.getElementById('pipePhotoInput'), submitPipeBtn);
  }

  const submitManpowerBtn = document.getElementById('submitManpowerBtn');
  if (submitManpowerBtn) {
    submitManpowerBtn.onclick = () => {
      if (mpState.items.length === 0) return alert('필요한 인력(직종과 작업 종류)을 선택해주세요.');
      if (mpState.slot === '직접 입력' && mpWorkHours() == null) return alert('작업 시작·종료 시각을 올바르게 입력해주세요.');
      if (!manpowerModal.querySelector('.meal-btn.selected')) {
        const mealBox = manpowerModal.querySelector('.meal-btn');
        if (mealBox) mealBox.closest('.input-group').scrollIntoView({ block: 'center', behavior: 'smooth' });
        return alert('중식 제공 여부를 선택해주세요.');
      }
      saveWorkRequest('manpower', manpowerModal, null, submitManpowerBtn);
    };
  }

  // --- 9. '기타' 선택 시 상세 입력창 열기 (restoreOtherBtn, electricOtherBtn, pipeOtherBtn 공통 처리) ---
  document.querySelectorAll('[id$="OtherBtn"]').forEach(btn => {
    const input = document.getElementById(btn.id.replace('OtherBtn', 'OtherInput'));
    if (!input) return;
    btn.addEventListener('click', () => {
      input.classList.toggle('hidden');
      if (!input.classList.contains('hidden')) input.focus();
      else input.value = '';
    });
  });

  // --- 12. 사진 업로드 드롭존 (클릭/드래그로 파일 선택 + 누적 미리보기 + 개별 삭제) ---
  const MAX_PHOTOS = 10;
  document.querySelectorAll('.dropzone').forEach(dropzone => {
    const fileInput = dropzone.querySelector('input[type="file"]');
    if (!fileInput) return;
    const previewId = fileInput.id.replace('Input', 'Preview');
    const preview = document.getElementById(previewId);
    let storedFiles = []; // 이 입력칸에서 누적으로 들고 있는 File 목록

    function syncInputFiles() {
      const dt = new DataTransfer();
      storedFiles.forEach(f => dt.items.add(f));
      fileInput.files = dt.files;
    }

    function renderPreview() {
      if (!preview) return;
      preview.innerHTML = '';
      storedFiles.forEach((file, idx) => {
        const url = URL.createObjectURL(file);
        const wrap = document.createElement('div');
        wrap.style.cssText = 'position:relative;';
        const img = document.createElement('img');
        img.src = url;
        img.style.cssText = 'width:100%; height:80px; object-fit:cover; border-radius:8px; border:1px solid #ddd6c5;';
        const removeBtn = document.createElement('button');
        removeBtn.type = 'button';
        removeBtn.innerText = '×';
        removeBtn.style.cssText = 'position:absolute; top:-6px; right:-6px; width:20px; height:20px; border-radius:50%; border:none; background:#ef4444; color:#fff; font-size:14px; line-height:1; cursor:pointer;';
        removeBtn.addEventListener('click', (e) => {
          e.stopPropagation();
          storedFiles.splice(idx, 1);
          syncInputFiles();
          renderPreview();
        });
        wrap.appendChild(img);
        wrap.appendChild(removeBtn);
        preview.appendChild(wrap);
      });
    }

    function addFiles(newFiles) {
      const incoming = Array.from(newFiles || []);
      storedFiles = storedFiles.concat(incoming).slice(0, MAX_PHOTOS);
      if (storedFiles.length + incoming.length > MAX_PHOTOS) {
        alert(`사진은 최대 ${MAX_PHOTOS}장까지 올릴 수 있어요.`);
      }
      syncInputFiles();
      renderPreview();
    }

    // saveWorkRequest 성공 후 사진 목록을 같이 비우기 위해 노출
    fileInput._resetStoredFiles = () => {
      storedFiles = [];
      syncInputFiles();
      renderPreview();
    };

    dropzone.addEventListener('click', () => fileInput.click());

    fileInput.addEventListener('click', (e) => e.stopPropagation());

    fileInput.addEventListener('change', (e) => {
      addFiles(e.target.files);
    });

    dropzone.addEventListener('dragover', (e) => {
      e.preventDefault();
      dropzone.style.borderColor = '#ff6a3d';
    });
    dropzone.addEventListener('dragleave', () => {
      dropzone.style.borderColor = '#ddd6c5';
    });
    dropzone.addEventListener('drop', (e) => {
      e.preventDefault();
      dropzone.style.borderColor = '#ddd6c5';
      if (e.dataTransfer && e.dataTransfer.files && e.dataTransfer.files.length) {
        addFiles(e.dataTransfer.files);
      }
    });
  });

  // --- 8. 초기 로그인 상태 반영 ---
  bindAuthOpenButtons();
  if (window.supabaseClient) {
    refreshAuthUI();
    supabaseClient.auth.onAuthStateChange(() => refreshAuthUI());
  }
});
