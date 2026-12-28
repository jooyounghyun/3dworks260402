#!/usr/bin/env bash
# 같은 paymentId 로 확정 함수를 동시에 20번 호출해도 매칭 확정은 정확히 1번인지 확인
# (모바일 복귀 + 웹훅 + 새로고침이 동시에 들어오는 상황)
set -euo pipefail
read -r -a PSQL <<< "$PSQL_CMD"
# -o /dev/null 제거한 버전
PSQL_OUT=()
skip=0
for a in "${PSQL[@]}"; do
  if [ $skip = 1 ]; then skip=0; continue; fi
  if [ "$a" = "-o" ]; then skip=1; continue; fi
  PSQL_OUT+=("$a")
done
RID='20000000-0000-0000-0000-000000000001'
"${PSQL_OUT[@]}" -t -A <<SQL >/dev/null
insert into public.work_requests (id, user_id, request_type, status) values ('$RID', '00000000-0000-0000-0000-00000000000c', 'waste', 'pending');
insert into public.offers (request_id, company_id, price, price_amount, status) values ('$RID', '00000000-0000-0000-0000-000000000001', '500,000원', 500000, 'selected');
update public.work_requests set status = 'payment_pending' where id = '$RID';
SQL
PID=$("${PSQL_OUT[@]}" -t -A -c "begin; set local role authenticated; set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c'; select payment_id from public.create_payment_intent('$RID'); commit;" | grep '^pay-')
OUT="$(mktemp)"
chmod 666 "$OUT"
for i in $(seq 1 20); do
  ( "${PSQL_OUT[@]}" -t -A -c "begin; set local role service_role; select public.confirm_payment_match('$PID', 500000, 'KRW', 'tx-$i', 'PAID', t.pg('$PID')); commit;" | grep -E '^[a-z_]+$' >> "$OUT" ) &
done
wait
MATCHED=$(grep -c '^matched$' "$OUT" || true)
ALREADY=$(grep -c '^already_paid$' "$OUT" || true)
PAIDROWS=$("${PSQL_OUT[@]}" -t -A -c "select count(*) from public.payments where request_id='$RID' and status='paid'")
STATUS=$("${PSQL_OUT[@]}" -t -A -c "select status from public.work_requests where id='$RID'")
rm -f "$OUT"
echo "동시 호출 20회 결과: matched=$MATCHED already_paid=$ALREADY, paid 결제 행=$PAIDROWS, 의뢰 상태=$STATUS"
if [ "$MATCHED" = 1 ] && [ "$ALREADY" = 19 ] && [ "$PAIDROWS" = 1 ] && [ "$STATUS" = matched ]; then
  echo "PASS [원자성] 동시 20회 확정 요청 중 매칭 확정은 정확히 1회"
else
  echo "FAIL [원자성]"; exit 1
fi
