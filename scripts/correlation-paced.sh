#!/usr/bin/env bash
# Run scenarios/correlation-paced.js as a k6 Job in the shop namespace and
# wait for it: 25 order-service N+1 messaging requests 6 s apart, about
# 2.5 minutes. Since 0.52.0 the dense validate-findings bursts no longer
# pass the correlator's q-value gate; this paced traffic gives the daemon
# one real coupled pair to publish. Used by correlation-finding and
# grafana-dashboard. Exit 0 once the Job completed.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NAMESPACE="${NAMESPACE:-shop}"
K6_IMAGE="${K6_IMAGE:-grafana/k6:1.7.1}"
JOB="k6-correlation-paced"

kubectl -n "${NAMESPACE}" delete "job/${JOB}" --ignore-not-found --wait=true >/dev/null
kubectl -n "${NAMESPACE}" create configmap "k6-scenario-correlation-paced" \
  --from-file=scenario.js="${REPO_ROOT}/scenarios/correlation-paced.js" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
cat <<EOF | kubectl apply -f - >/dev/null
apiVersion: batch/v1
kind: Job
metadata:
  name: ${JOB}
  namespace: ${NAMESPACE}
  labels:
    app.kubernetes.io/component: k6
spec:
  ttlSecondsAfterFinished: 300
  backoffLimit: 0
  template:
    metadata:
      labels:
        app.kubernetes.io/component: k6
    spec:
      restartPolicy: Never
      containers:
        - name: k6
          image: ${K6_IMAGE}
          args: ["run", "--quiet", "/scripts/scenario.js"]
          volumeMounts:
            - name: script
              mountPath: /scripts
          resources:
            requests:
              cpu: 100m
              memory: 128Mi
            limits:
              cpu: 500m
              memory: 256Mi
      volumes:
        - name: script
          configMap:
            name: k6-scenario-correlation-paced
EOF
if ! kubectl -n "${NAMESPACE}" wait "job/${JOB}" --for=condition=Complete --timeout=300s >/dev/null; then
  kubectl -n "${NAMESPACE}" logs "job/${JOB}" --tail=20 >&2 || true
  exit 1
fi
kubectl -n "${NAMESPACE}" delete "job/${JOB}" "configmap/k6-scenario-correlation-paced" --ignore-not-found >/dev/null
