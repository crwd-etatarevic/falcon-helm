#!/usr/bin/env bash
# Verifies the self-hosted registry assessment chart never renders credentials
# in plaintext env values or ConfigMaps, and delivers them via Secrets instead.
# Usage: bash tests/shra-credentials-test.sh
set -u

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHART="${REPO_ROOT}/helm-charts/falcon-self-hosted-registry-assessment"
CI_VALUES="${CHART}/ci/cid-values.yaml"
YQ="${YQ:-yq}"

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

FAILURES=0
PASSES=0
fail() { echo "FAIL: $*" >&2; FAILURES=$((FAILURES + 1)); }
pass() { echo "PASS: $*"; PASSES=$((PASSES + 1)); }
check() { # check <description> <command...>
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then pass "${desc}"; else fail "${desc}"; fi
}

for tool in helm "${YQ}"; do
  command -v "${tool}" >/dev/null 2>&1 || { echo "missing required tool: ${tool}" >&2; exit 2; }
done

# Values from the CI fixture, read rather than hard-coded.
CLIENT_ID_VAL="$("${YQ}" '.crowdstrikeConfig.clientID' "${CI_VALUES}")"
CLIENT_SECRET_VAL="$("${YQ}" '.crowdstrikeConfig.clientSecret' "${CI_VALUES}")"
# Unique registry password so substring searches cannot match JSON key names.
REG_PASSWORD_VAL="reg-pw-$(date +%s)-Zq7Xk2"

render() { # render <outfile> [helm args...]
  local out="$1"; shift
  helm template rel "${CHART}" -f "${CI_VALUES}" "$@" >"${out}" 2>"${out}.err"
}

CONTAINERS=(executor-init executor)

# Selector: the executor StatefulSet (the one holding the executor-init container).
SS_SEL='select(.kind=="StatefulSet" and ([.spec.template.spec.initContainers[]?.name] | contains(["executor-init"])))'
container_path() { # container_path <name> -> yq path expression to the container
  if [ "$1" = "executor-init" ]; then
    echo ".spec.template.spec.initContainers[] | select(.name==\"executor-init\")"
  else
    echo ".spec.template.spec.containers[] | select(.name==\"$1\")"
  fi
}

# secret_has_key <file> <secret-name> <key>: rendered Secret has key in data or stringData.
secret_has_key() {
  local f="$1" name="$2" key="$3"
  [ "$("${YQ}" "select(.kind==\"Secret\" and .metadata.name==\"${name}\") | ((.data // {}) | has(\"${key}\")) or ((.stringData // {}) | has(\"${key}\"))" "${f}" | grep -c '^true$')" -ge 1 ]
}

# secret_key_value <file> <secret-name> <key>: decoded value of key (data or stringData).
secret_key_value() {
  local f="$1" name="$2" key="$3" v
  v="$("${YQ}" "select(.kind==\"Secret\" and .metadata.name==\"${name}\") | .stringData.${key} // \"\"" "${f}" | grep -v -e '^---$' -e '^$')"
  if [ -n "${v}" ] && [ "${v}" != "null" ]; then printf '%s' "${v}"; return; fi
  v="$("${YQ}" "select(.kind==\"Secret\" and .metadata.name==\"${name}\") | .data.${key} // \"\"" "${f}" | grep -v -e '^---$' -e '^$' | head -n1)"
  [ -n "${v}" ] && printf '%s' "${v}" | base64 -d 2>/dev/null
}

any_secret_has_key() { # any_secret_has_key <file> <key>
  [ "$("${YQ}" "select(.kind==\"Secret\") | ((.data // {}) | has(\"$2\")) or ((.stringData // {}) | has(\"$2\"))" "$1" | grep -c '^true$')" -ge 1 ]
}

envfrom_secret_names() { # envfrom_secret_names <file> <container>
  "${YQ}" "${SS_SEL} | $(container_path "$2") | .envFrom[]? | .secretRef.name | select(. != null)" "$1" | grep -v -e '^---$' -e '^$'
}

envfrom_configmap_names() { # envfrom_configmap_names <file> <container>
  "${YQ}" "${SS_SEL} | $(container_path "$2") | .envFrom[]? | .configMapRef.name | select(. != null)" "$1" | grep -v -e '^---$' -e '^$'
}

########################################################################
# Default render (ci values: clientID/clientSecret + dockerhub registry)
########################################################################
DEF="${TMP}/default.yaml"
if ! render "${DEF}" --set "registryConfigs[0].credentials.password=${REG_PASSWORD_VAL}"; then
  echo "helm template failed for default render:" >&2; cat "${DEF}.err" >&2; exit 2
fi
if [ "$("${YQ}" "${SS_SEL} | .metadata.name" "${DEF}" | grep -vc -e '^---$' -e '^$')" -lt 1 ]; then
  echo "could not locate executor StatefulSet in default render" >&2; exit 2
fi

echo "== 1. CLIENT_ID / CLIENT_SECRET are not plaintext env values =="
for c in "${CONTAINERS[@]}"; do
  for var in CLIENT_ID CLIENT_SECRET; do
    entry="${SS_SEL} | $(container_path "${c}") | .env[] | select(.name==\"${var}\")"
    n="$("${YQ}" "${entry} | .name" "${DEF}" | grep -c "^${var}\$")"
    if [ "${n}" -lt 1 ]; then
      fail "[1] ${c}: env ${var} missing entirely"
      continue
    fi
    lit="$("${YQ}" "${entry} | .value // \"\"" "${DEF}" | grep -v -e '^---$' -e '^$')"
    if [ -n "${lit}" ]; then
      fail "[1] ${c}: env ${var} has literal value (plaintext in pod spec)"
      continue
    fi
    sname="$("${YQ}" "${entry} | .valueFrom.secretKeyRef.name // \"\"" "${DEF}" | grep -v -e '^---$' -e '^$')"
    skey="$("${YQ}" "${entry} | .valueFrom.secretKeyRef.key // \"\"" "${DEF}" | grep -v -e '^---$' -e '^$')"
    if [ -z "${sname}" ] || [ -z "${skey}" ]; then
      fail "[1] ${c}: env ${var} has no valueFrom.secretKeyRef"
    elif ! secret_has_key "${DEF}" "${sname}" "${skey}"; then
      fail "[1] ${c}: env ${var} references Secret '${sname}' key '${skey}' which the chart does not render"
    else
      pass "[1] ${c}: env ${var} uses secretKeyRef ${sname}/${skey}"
    fi
  done
done

echo "== 2. No credentials in ConfigMaps / non-Secret objects =="
check "[2] no rendered ConfigMap has a REGISTRY_CREDENTIALS key" \
  bash -c "[ \"\$('${YQ}' 'select(.kind==\"ConfigMap\") | (.data // {}) | has(\"REGISTRY_CREDENTIALS\")' '${DEF}' | grep -c '^true\$')\" -eq 0 ]"
NONSECRET="${TMP}/nonsecret.yaml"
"${YQ}" 'select(.kind != "Secret")' "${DEF}" >"${NONSECRET}"
check "[2] registry password does not appear in any non-Secret object" \
  bash -c "! grep -qF -- '${REG_PASSWORD_VAL}' '${NONSECRET}'"
check "[2] clientSecret does not appear in any non-Secret object" \
  bash -c "! grep -qF -- '${CLIENT_SECRET_VAL}' '${NONSECRET}'"

echo "== 3. REGISTRY_CREDENTIALS lives in a chart-rendered Secret, wired via envFrom =="
check "[3] a rendered Secret contains REGISTRY_CREDENTIALS" any_secret_has_key "${DEF}" REGISTRY_CREDENTIALS
for c in "${CONTAINERS[@]}"; do
  found=0
  while IFS= read -r sname; do
    [ -z "${sname}" ] && continue
    if secret_has_key "${DEF}" "${sname}" REGISTRY_CREDENTIALS; then found=1; break; fi
  done < <(envfrom_secret_names "${DEF}" "${c}")
  if [ "${found}" -eq 1 ]; then
    pass "[3] ${c}: envFrom.secretRef points to a Secret holding REGISTRY_CREDENTIALS"
    val="$(secret_key_value "${DEF}" "${sname}" REGISTRY_CREDENTIALS)"
    if printf '%s' "${val}" | grep -qF -- "${REG_PASSWORD_VAL}"; then
      pass "[3] ${c}: Secret REGISTRY_CREDENTIALS carries the registry password"
    else
      fail "[3] ${c}: Secret ${sname} REGISTRY_CREDENTIALS does not contain the registry password"
    fi
  else
    fail "[3] ${c}: no envFrom.secretRef to a rendered Secret with REGISTRY_CREDENTIALS"
  fi
done
sname_cs="$("${YQ}" "${SS_SEL} | $(container_path executor) | .env[] | select(.name==\"CLIENT_SECRET\") | .valueFrom.secretKeyRef.name // \"\"" "${DEF}" | grep -v -e '^---$' -e '^$')"
if [ -n "${sname_cs}" ] && [ "$(secret_key_value "${DEF}" "${sname_cs}" CLIENT_SECRET)" = "${CLIENT_SECRET_VAL}" ]; then
  pass "[3] chart Secret CLIENT_SECRET equals values clientSecret"
else
  fail "[3] chart Secret CLIENT_SECRET missing or does not equal values clientSecret"
fi
if [ -n "${sname_cs}" ] && [ "$(secret_key_value "${DEF}" "${sname_cs}" CLIENT_ID)" = "${CLIENT_ID_VAL}" ]; then
  pass "[3] chart Secret CLIENT_ID equals values clientID"
else
  fail "[3] chart Secret CLIENT_ID missing or does not equal values clientID"
fi

echo "== 4. clientSecretRef set: no chart-managed CLIENT_* anywhere =="
REF="${TMP}/ref.yaml"
if ! render "${REF}" --set crowdstrikeConfig.clientSecretRef=my-secret; then
  fail "[4] helm template failed with clientSecretRef"; cat "${REF}.err" >&2
else
  check "[4] no chart-managed Secret has CLIENT_ID" bash -c "$(declare -f any_secret_has_key); YQ='${YQ}'; ! any_secret_has_key '${REF}' CLIENT_ID"
  check "[4] no chart-managed Secret has CLIENT_SECRET" bash -c "$(declare -f any_secret_has_key); YQ='${YQ}'; ! any_secret_has_key '${REF}' CLIENT_SECRET"
  for c in "${CONTAINERS[@]}"; do
    cnt="$("${YQ}" "${SS_SEL} | $(container_path "${c}") | .env[]? | select(.name==\"CLIENT_ID\" or .name==\"CLIENT_SECRET\") | .name" "${REF}" | grep -vc -e '^---$' -e '^$')"
    if [ "${cnt}" -eq 0 ]; then pass "[4] ${c}: no CLIENT_ID/CLIENT_SECRET env entries"; else fail "[4] ${c}: ${cnt} CLIENT_* env entries present with clientSecretRef"; fi
    if envfrom_secret_names "${REF}" "${c}" | grep -qx 'my-secret'; then
      pass "[4] ${c}: envFrom.secretRef my-secret present"
    else
      fail "[4] ${c}: envFrom.secretRef my-secret missing"
    fi
  done
  check "[4] clientSecret value not rendered anywhere" bash -c "! grep -qF -- '${CLIENT_SECRET_VAL}' '${REF}'"
fi

echo "== 5. No registryConfigs / no proxy: renders, no dangling configMapRef =="
EMPTY="${TMP}/empty.yaml"
if ! render "${EMPTY}" --set-json 'registryConfigs=[]'; then
  fail "[5] helm template failed with registryConfigs=[]"; cat "${EMPTY}.err" >&2
else
  pass "[5] helm template succeeds with registryConfigs=[]"
  for c in "${CONTAINERS[@]}"; do
    dangling=0
    while IFS= read -r cm; do
      [ -z "${cm}" ] && continue
      if [ "$("${YQ}" "select(.kind==\"ConfigMap\" and .metadata.name==\"${cm}\") | .metadata.name" "${EMPTY}" | grep -vc -e '^---$' -e '^$')" -lt 1 ]; then
        fail "[5] ${c}: envFrom.configMapRef '${cm}' is not rendered by the chart"; dangling=1
      fi
    done < <(envfrom_configmap_names "${EMPTY}" "${c}")
    [ "${dangling}" -eq 0 ] && pass "[5] ${c}: no dangling envFrom.configMapRef"
  done
  check "[5] no REGISTRY_CREDENTIALS key in any rendered object" \
    bash -c "! any=\$('${YQ}' 'select(.kind==\"ConfigMap\" or .kind==\"Secret\") | ((.data // {}) | has(\"REGISTRY_CREDENTIALS\")) or ((.stringData // {}) | has(\"REGISTRY_CREDENTIALS\"))' '${EMPTY}' | grep -c '^true\$') && [ \"\$any\" -eq 0 ]"
fi

echo
echo "passed=${PASSES} failed=${FAILURES}"
[ "${FAILURES}" -eq 0 ]
