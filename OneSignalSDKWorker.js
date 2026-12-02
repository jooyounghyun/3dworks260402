importScripts("https://cdn.onesignal.com/sdks/web/v16/OneSignalSDK.sw.js");

// 설치 가능한 앱(PWA) 요건용 최소 fetch 핸들러 — 요청은 그대로 네트워크로 전달합니다.
self.addEventListener('fetch', function () {});
