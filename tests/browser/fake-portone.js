// 테스트 전용 가짜 PortOne 브라우저 SDK: 결제창 대신 요청 값을 기록하고 정해진 응답을 돌려준다.
window.PortOne = {
  requestPayment: async (req) => {
    window.__portoneRequests = (window.__portoneRequests || []).concat([req]);
    const cfg = window.__fakeConfig || {};
    return cfg.portoneResponse === undefined ? { paymentId: req.paymentId } : cfg.portoneResponse;
  },
};
