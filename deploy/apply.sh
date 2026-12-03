#!/bin/bash
# usage: bash deploy/apply.sh <image-tag> <aws-region> <rds-endpoint>
set -euo pipefail
export HOME=/root
export KUBECONFIG=/root/.kube/config
TAG="${1:?image tag required}"
REGION="${2:-us-east-1}"
DB_HOST="${3:?RDS endpoint required}"

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
REGISTRY="${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com"

# Kustomize overlay for this run: image + IRSA role ARN (depend on the account) and the RDS endpoint.
mkdir -p k8s/overlays/run
cat > k8s/overlays/run/kustomization.yaml <<KUST
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - ../dev
generatorOptions:
  disableNameSuffixHash: true
configMapGenerator:
  - name: streamnotify-config
    behavior: merge
    literals:
      - DB_HOST=${DB_HOST}
images:
  - name: streamnotify
    newName: ${REGISTRY}/streamnotify
    newTag: "${TAG}"
patches:
  - target: {kind: ServiceAccount, name: streamnotify}
    patch: |-
      - op: add
        path: /metadata/annotations
        value: {eks.amazonaws.com/role-arn: "arn:aws:iam::${ACCOUNT_ID}:role/streamnotify-role"}
KUST

# Create or sync the database, the app DB user (password from Secrets Manager) and the tables
bash deploy/db-bootstrap.sh

# The pod mounts these secrets through the CSI driver; with a value or key missing it never starts.
# Fail here, with the reason, instead of timing out on the rollout.
check_secret() {   # <secret-id> <key>...
  local id="$1"; shift
  local json
  if ! json=$(aws secretsmanager get-secret-value --region "$REGION" --secret-id "$id" --query SecretString --output text 2>&1); then
    if echo "$json" | grep -q AccessDenied; then
      echo "Skipping the check of ${id}: this role is not allowed to read it (the pod reads it with its own role)"; return 0
    fi
    echo "Secret ${id} has no usable value (missing or never set): $(echo "$json" | tail -1)"; return 1
  fi
  echo "$json" | python3 -c "
import sys, json
try:
    have = json.load(sys.stdin)
except Exception:
    sys.exit('Secret ${id} is not JSON')
missing = [k for k in sys.argv[1:] if not have.get(k)]
sys.exit('Secret ${id} is missing keys: ' + ', '.join(missing)) if missing else None
" "$@"
}
echo "Checking secrets..."
bad=0
check_secret ses/dev/smtp SMTP_USER SMTP_PASSWORD || bad=1
check_secret streamnotify/dev/app SECRET_KEY PUBLISH_KEY || bad=1
check_secret streamnotify/dev/rds-app username password || bad=1
[ "$bad" = "0" ] || { echo "Set the secrets above, then run the deploy again."; exit 1; }

# The Ingress and Service are checked by the AWS Load Balancer Controller's webhooks,
# so the controller must be running before we apply.
echo "Waiting for the AWS Load Balancer Controller..."
if ! kubectl rollout status deployment/aws-load-balancer-controller -n kube-system --timeout=300s; then
  echo "Load Balancer Controller is not ready. Check: kubectl get pods -n kube-system"
  exit 1
fi

applied=0
for attempt in 1 2 3 4 5; do
  if kubectl apply -k k8s/overlays/run; then
    applied=1; break
  fi
  echo "Apply failed (attempt $attempt of 5), retrying in 15s..."
  sleep 15
done
[ "$applied" = "1" ] || { echo "kubectl apply failed after 5 attempts"; exit 1; }

if ! kubectl rollout status deployment/streamnotify -n default --timeout=300s; then
  echo "=== Rollout failed. Pod state ==="
  kubectl get pods -n default -l app=streamnotify -o wide || true
  kubectl describe pod -n default -l app=streamnotify | tail -30 || true
  kubectl logs deploy/streamnotify -n default --all-containers --tail=30 || true
  exit 1
fi
kubectl get pods -n default -l app=streamnotify

# The ALB address for the DNS record (shown at the end of the deploy job log)
echo "Waiting for the ALB address..."
ALB=""
for i in $(seq 1 30); do
  ALB=$(kubectl get ingress streamnotify -n default -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)
  [ -n "$ALB" ] && break
  sleep 10
done
if [ -n "$ALB" ]; then
  echo "=============================================================="
  echo "DNS: create CNAME  streaming.windevopscloud.com  ->  ${ALB}"
  echo "=============================================================="
else
  echo "ALB address not ready yet. Run: kubectl get ingress streamnotify -n default"
fi
