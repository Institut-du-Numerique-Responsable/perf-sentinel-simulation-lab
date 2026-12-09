// Paced cross-service traffic for correlation-finding.
//
// Since 0.52.0 the correlator publishes a pair only when it co-occurs more
// often than its two streams would by chance inside 30 s strata. The dense
// validate-findings bursts saturate both sides, so chance explains them. One
// request every 6 s, longer than the daemon's 5 s lag threshold, leaves gaps
// in which the order-service publish -> notification-service consumer coupling
// stands out: each order-service N+1 messaging finding is followed within the
// lag by the consumer's N+1 SQL finding, 25 times out of 25 against about 16
// by chance (q 2e-5 to 4e-5 on 0.52.0).
import http from 'k6/http';
import { check, sleep } from 'k6';

const ORDER = __ENV.ORDER_SVC_URL || 'http://order-service.shop.svc.cluster.local:8080';

export const options = {
    vus: 1,
    iterations: 25,
    tags: { antiPattern: 'n_plus_one_messaging' },
    thresholds: { checks: ['rate==1'] },
};

export default function () {
    const r = http.post(`${ORDER}/api/fault/n-plus-one-messaging?messages=8`);
    check(r, { 'publishes the messages': (res) => res.status === 200 });
    sleep(6);
}
