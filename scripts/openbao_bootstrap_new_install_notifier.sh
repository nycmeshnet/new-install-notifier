#!/usr/bin/env bash
# Bootstrap OpenBao so the new-install-notifier helm chart can pull its secrets
# from OpenBao, the same way the website-map and garage charts do.
#
# Creates/updates:
#   kv/<cluster>/new-install-notifier             KV v2 secret (meshdb_api_key,
#                                                slack_bot_token, slack_app_token)
#   policy/<cluster>-new-install-notifier         read-only policy on that path
#   auth/kubernetes/role/<cluster>-new-install-notifier  role bound to the chart's
#                                                ServiceAccount
#
# Requires a token that can write secrets, policies and auth roles (e.g. an
# openbao-admin OIDC token:  bao login -address=https://bao.mesh.nycmesh.net -method=oidc)
#
#   BAO_ADDR=https://bao.mesh.nycmesh.net \
#     ./scripts/openbao_bootstrap_new_install_notifier.sh prod3 new-install-notifier
#
# Secret values are read from .env (MESHDB_API_KEY, SLACK_BOT_TOKEN,
# SLACK_APP_TOKEN) or from the environment.
#
# Re-running is safe: existing values are left alone unless --force.

set -euo pipefail

CLUSTER="${1:-prod3}"
NAMESPACE="${2:-new-install-notifier}"
BAO_ADDR="${BAO_ADDR:-https://bao.mesh.nycmesh.net}"
export BAO_ADDR

FORCE=0
for arg in "$@"; do
  [[ "$arg" == "--force" ]] && FORCE=1
done

ENV_FILE="${ENV_FILE:-.env}"
if [[ -f "$ENV_FILE" ]]; then
  # Only the three keys we need; .env also contains unrelated/commented lines.
  MESHDB_API_KEY="${MESHDB_API_KEY:-$(grep -oE '^MESHDB_API_KEY=.*' "$ENV_FILE" | cut -d= -f2-)}"
  SLACK_BOT_TOKEN="${SLACK_BOT_TOKEN:-$(grep -oE '^SLACK_BOT_TOKEN=.*' "$ENV_FILE" | cut -d= -f2-)}"
  SLACK_APP_TOKEN="${SLACK_APP_TOKEN:-$(grep -oE '^SLACK_APP_TOKEN=.*' "$ENV_FILE" | cut -d= -f2-)}"
fi

ROLE="${CLUSTER}-new-install-notifier"
KV_MOUNT="kv"
KV_PATH="${CLUSTER}/new-install-notifier"
SA_NAME="new-install-notifier"

echo "== OpenBao at ${BAO_ADDR}"
bao status | sed -n '1,6p'

if ! bao kv get -mount="$KV_MOUNT" "$KV_PATH" >/dev/null 2>&1; then
  if [[ -z "${MESHDB_API_KEY:-}" || -z "${SLACK_BOT_TOKEN:-}" || -z "${SLACK_APP_TOKEN:-}" ]]; then
    echo "ERROR: ${KV_PATH} does not exist and MESHDB_API_KEY /" >&2
    echo "       SLACK_BOT_TOKEN / SLACK_APP_TOKEN are not set (put them in ${ENV_FILE})." >&2
    exit 1
  fi
  echo "== ${KV_PATH} not found, writing secrets"
  bao kv put -mount="$KV_MOUNT" "$KV_PATH" \
    meshdb_api_key="$MESHDB_API_KEY" \
    slack_bot_token="$SLACK_BOT_TOKEN" \
    slack_app_token="$SLACK_APP_TOKEN"
elif [[ "$FORCE" == 1 ]]; then
  echo "== ${KV_PATH} already exists; --force given, overwriting values"
  bao kv put -mount="$KV_MOUNT" "$KV_PATH" \
    meshdb_api_key="${MESHDB_API_KEY:?MESHDB_API_KEY is required with --force}" \
    slack_bot_token="${SLACK_BOT_TOKEN:?SLACK_BOT_TOKEN is required with --force}" \
    slack_app_token="${SLACK_APP_TOKEN:?SLACK_APP_TOKEN is required with --force}"
else
  echo "== ${KV_PATH} already exists, leaving values untouched (use --force to replace)"
fi

echo "== policy ${ROLE}"
bao policy write "$ROLE" - <<EOF
path "${KV_MOUNT}/data/${KV_PATH}"
{
    capabilities = ["read"]
}

path "${KV_MOUNT}/metadata/${KV_PATH}"
{
    capabilities = ["read"]
}
EOF

# Kubernetes auth must exist for the injector to work. It has to be configured
# from inside the openbao pod so the pod's own service account is used as the
# TokenReview reviewer (no long-lived reviewer JWT to store).
KUBECONFIG_FILE="${KUBECONFIG:-$HOME/.kube/old_configs/config-prod3}"
if ! bao read auth/kubernetes/config >/dev/null 2>&1; then
  echo "== enabling kubernetes auth via the openbao pod"
  bao auth enable kubernetes
  kubectl --kubeconfig "$KUBECONFIG_FILE" exec -n openbao openbao-0 -- /bin/sh -c \
    "BAO_TOKEN='$BAO_TOKEN' bao write auth/kubernetes/config kubernetes_host=\"https://\$KUBERNETES_SERVICE_HOST:\$KUBERNETES_SERVICE_PORT\""
fi

echo "== kubernetes auth role ${ROLE} (bound to service account '${SA_NAME}' in namespace '${NAMESPACE}')"
bao write "auth/kubernetes/role/${ROLE}" \
  bound_service_account_names="$SA_NAME" \
  bound_service_account_namespaces="$NAMESPACE" \
  policies="$ROLE" \
  ttl=1h

echo "== verify"
if command -v jq >/dev/null 2>&1; then
  bao kv get -format=json -mount="$KV_MOUNT" "$KV_PATH" | jq -r '.data.data | keys[]'
else
  bao kv get -mount="$KV_MOUNT" "$KV_PATH" | sed -n '/Data/,$p'
fi
bao policy read "$ROLE"
bao read "auth/kubernetes/role/${ROLE}"

cat <<EOF

Next: helm --namespace ${NAMESPACE} upgrade --install ${SA_NAME} ./helm -f helm/values.yaml
Then: kubectl -n ${NAMESPACE} exec deploy/${SA_NAME} -- ls /vault/secrets
EOF
