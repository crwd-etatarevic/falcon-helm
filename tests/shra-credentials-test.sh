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

########################################################################
# Extended combinations
########################################################################
yqv() { # yqv <file> <expr>: yq output minus document separators and blank lines
  "${YQ}" "$2" "$1" | grep -v -e '^---$' -e '^$'
}
eq() { # eq <description> <actual> <expected>
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (got '$2', want '$3')"; fi
}
render_must() { # render_must <label> <outfile> [helm args...]: render or record a failure
  local label="$1" out="$2"; shift 2
  if render "${out}" "$@"; then return 0; fi
  fail "[${label}] helm template failed"; cat "${out}.err" >&2
  return 1
}
env_names() { yqv "$1" "${SS_SEL} | $(container_path "$2") | .env[]? | .name"; }
envfrom_names() { # envfrom_names <file> <container> <secretRef|configMapRef>
  yqv "$1" "${SS_SEL} | $(container_path "$2") | .envFrom[]? | .$3.name | select(. != null)"
}
all_secret_keys() { # sorted, space-joined keys across every rendered Secret
  yqv "$1" 'select(.kind=="Secret") | ((.data // {}) + (.stringData // {})) | keys | .[]' | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//'
}
configmap_keys() { # configmap_keys <file> <name>
  yqv "$1" "select(.kind==\"ConfigMap\" and .metadata.name==\"$2\") | (.data // {}) | keys | .[]" | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//'
}
count_kind() { yqv "$1" "select(.kind==\"$2\") | .metadata.name" | wc -l | tr -d ' '; }
ann() { yqv "$1" "${SS_SEL} | .spec.template.metadata.annotations[\"$2\"]"; }
secret_key_env_ref() { # secret_key_env_ref <file> <container> <var>: "<secret>/<key>" of the env secretKeyRef
  yqv "$1" "${SS_SEL} | $(container_path "$2") | .env[]? | select(.name==\"$3\") | .valueFrom.secretKeyRef | .name + \"/\" + .key"
}
chart_cm_rendered() { [ "$(yqv "$1" "select(.kind==\"ConfigMap\" and .metadata.name==\"$2\") | .metadata.name" | wc -l | tr -d ' ')" -ge 1 ]; }

PROXY_HTTP='http://proxyuser:proxypass@proxy.example:3128'
PROXY_HTTPS='http://proxyuser:proxypass@proxy.example:3129'
PROXY_NO='localhost,.cluster.local'
PROXY_NO_SET='localhost\,.cluster.local'

echo "== 6. proxyConfig set: proxy keys live in the credentials Secret, never in a ConfigMap =="
PXY="${TMP}/proxy.yaml"
if render_must 6 "${PXY}" --set "registryConfigs[0].credentials.password=${REG_PASSWORD_VAL}" \
     --set "proxyConfig.HTTP_PROXY=${PROXY_HTTP}" --set "proxyConfig.HTTPS_PROXY=${PROXY_HTTPS}" --set "proxyConfig.NO_PROXY=${PROXY_NO_SET}"; then
  eq "[6] no ConfigMap is rendered for the executor" "$(yqv "${PXY}" 'select(.kind=="ConfigMap") | .metadata.name' | grep -c -- '-executor')" "0"
  for c in "${CONTAINERS[@]}"; do
    eq "[6] ${c}: no envFrom.configMapRef" "$(envfrom_names "${PXY}" "${c}" configMapRef | grep -c .)" "0"
    eq "[6] ${c}: credentials Secret wired via envFrom.secretRef" \
      "$(envfrom_names "${PXY}" "${c}" secretRef | grep -c -- '-credentials$')" "1"
    for var in HTTP_PROXY HTTPS_PROXY NO_PROXY; do
      eq "[6] ${c}: ${var} has no literal env value" "$(yqv "${PXY}" "${SS_SEL} | $(container_path "${c}") | .env[]? | select(.name==\"${var}\") | .name" | grep -c .)" "0"
    done
  done
  PXY_SEC="$(envfrom_names "${PXY}" executor secretRef | grep -- '-credentials$' | head -n1)"
  eq "[6] Secret keys are credentials plus the proxy keys" "$(all_secret_keys "${PXY}")" "CLIENT_ID CLIENT_SECRET HTTPS_PROXY HTTP_PROXY NO_PROXY REGISTRY_CREDENTIALS"
  eq "[6] Secret HTTP_PROXY value rendered" "$(secret_key_value "${PXY}" "${PXY_SEC}" HTTP_PROXY)" "${PROXY_HTTP}"
  eq "[6] Secret HTTPS_PROXY value rendered" "$(secret_key_value "${PXY}" "${PXY_SEC}" HTTPS_PROXY)" "${PROXY_HTTPS}"
  eq "[6] Secret NO_PROXY value rendered" "$(secret_key_value "${PXY}" "${PXY_SEC}" NO_PROXY)" "${PROXY_NO}"
  "${YQ}" 'select(.kind != "Secret")' "${PXY}" >"${TMP}/proxy-nonsecret.yaml"
  for v in "${PROXY_HTTP}" "${PROXY_HTTPS}" "proxyuser" "proxypass" "${PROXY_NO}"; do
    check "[6] '${v}' not in any non-Secret object" bash -c "! grep -qF -- '${v}' '${TMP}/proxy-nonsecret.yaml'"
  done
  check "[6] registry password not in any non-Secret object" bash -c "! grep -qF -- '${REG_PASSWORD_VAL}' '${TMP}/proxy-nonsecret.yaml'"
  check "[6] clientSecret not in any non-Secret object" bash -c "! grep -qF -- '${CLIENT_SECRET_VAL}' '${TMP}/proxy-nonsecret.yaml'"
  for c in "${CONTAINERS[@]}"; do
    for var in CLIENT_ID CLIENT_SECRET; do
      lit="$(yqv "${PXY}" "${SS_SEL} | $(container_path "${c}") | .env[] | select(.name==\"${var}\") | .value // \"\"")"
      eq "[6] ${c}: ${var} still has no literal value with proxy set" "${lit}" ""
    done
  done
fi

PXY1="${TMP}/proxy-one.yaml"
if render_must 6 "${PXY1}" --set "proxyConfig.NO_PROXY=${PROXY_NO_SET}"; then
  eq "[6] only NO_PROXY set: Secret holds credentials plus only NO_PROXY" "$(all_secret_keys "${PXY1}")" "CLIENT_ID CLIENT_SECRET NO_PROXY REGISTRY_CREDENTIALS"
fi

PXYONLY="${TMP}/proxy-only.yaml"
if render_must 6 "${PXYONLY}" --set crowdstrikeConfig.clientID= --set crowdstrikeConfig.clientSecret= --set-json 'registryConfigs=[]' \
     --set "proxyConfig.HTTP_PROXY=${PROXY_HTTP}"; then
  eq "[6] proxy only: exactly one Secret rendered" "$(count_kind "${PXYONLY}" Secret)" "1"
  eq "[6] proxy only: no ConfigMap rendered for the executor" "$(yqv "${PXYONLY}" 'select(.kind=="ConfigMap") | .metadata.name' | grep -c -- '-executor')" "0"
  eq "[6] proxy only: Secret holds only HTTP_PROXY" "$(all_secret_keys "${PXYONLY}")" "HTTP_PROXY"
  for c in "${CONTAINERS[@]}"; do
    names="$(envfrom_names "${PXYONLY}" "${c}" secretRef)"
    eq "[6] proxy only: ${c} has exactly one secretRef" "$(printf '%s\n' "${names}" | grep -c .)" "1"
    if [ -n "${names}" ] && secret_has_key "${PXYONLY}" "${names}" HTTP_PROXY; then
      pass "[6] proxy only: ${c} secretRef resolves to a rendered Secret holding HTTP_PROXY"
    else
      fail "[6] proxy only: ${c} secretRef '${names}' does not resolve to a rendered Secret holding HTTP_PROXY"
    fi
    eq "[6] proxy only: ${c} has no configMapRef" "$(envfrom_names "${PXYONLY}" "${c}" configMapRef | grep -c .)" "0"
    eq "[6] proxy only: ${c} has no CLIENT_* env" "$(env_names "${PXYONLY}" "${c}" | grep -c -e '^CLIENT_ID$' -e '^CLIENT_SECRET$')" "0"
  done
fi

PXYREF="${TMP}/proxy-ref.yaml"
if render_must 6 "${PXYREF}" --set crowdstrikeConfig.clientSecretRef=my-secret --set-json 'registryConfigs=[]' --set "proxyConfig.HTTP_PROXY=${PROXY_HTTP}"; then
  eq "[6] proxy with clientSecretRef: Secret holds only HTTP_PROXY" "$(all_secret_keys "${PXYREF}")" "HTTP_PROXY"
  for c in "${CONTAINERS[@]}"; do
    eq "[6] proxy with clientSecretRef: ${c} has chart secretRef" "$(envfrom_names "${PXYREF}" "${c}" secretRef | grep -c -- '-credentials$')" "1"
    eq "[6] proxy with clientSecretRef: ${c} has my-secret secretRef" "$(envfrom_names "${PXYREF}" "${c}" secretRef | grep -cx 'my-secret')" "1"
  done
fi

echo "== 6b. Every secretRef/configMapRef to a chart-named object resolves, across scenarios =="
for f in "${DEF}" "${EMPTY}" "${PXY}" "${PXYONLY}" "${PXYREF}" "${NOCRED:-${EMPTY}}"; do
  [ -f "${f}" ] || continue
  for c in "${CONTAINERS[@]}"; do
    while IFS= read -r sn; do
      [ -z "${sn}" ] && continue
      case "${sn}" in *-credentials) ;; *) continue ;; esac
      if [ "$(yqv "${f}" "select(.kind==\"Secret\" and .metadata.name==\"${sn}\") | ((.stringData // {}) + (.data // {})) | keys | .[]" | grep -c .)" -ge 1 ]; then
        pass "[6b] $(basename "${f}") ${c}: secretRef '${sn}' resolves to a non-empty rendered Secret"
      else
        fail "[6b] $(basename "${f}") ${c}: secretRef '${sn}' dangling or empty Secret"
      fi
    done < <(envfrom_names "${f}" "${c}" secretRef)
    eq "[6b] $(basename "${f}") ${c}: no configMapRef to an executor ConfigMap" "$(envfrom_names "${f}" "${c}" configMapRef | grep -c -- '-executor')" "0"
  done
done

echo "== 7. Partial credentials: clientID only / clientSecret only / neither =="
partial_case() { # partial_case <label> <present-var> <absent-var> <expected-value> helm-args...
  local label="$1" present="$2" absent="$3" want="$4"; shift 4
  local f="${TMP}/partial-${label}.yaml"
  render_must 7 "${f}" --set-json 'registryConfigs=[]' "$@" || return
  eq "[7] ${label}: Secret holds only ${present}" "$(all_secret_keys "${f}")" "${present}"
  for c in "${CONTAINERS[@]}"; do
    eq "[7] ${label}: ${c} has ${present} env" "$(env_names "${f}" "${c}" | grep -c "^${present}\$")" "1"
    eq "[7] ${label}: ${c} has no ${absent} env" "$(env_names "${f}" "${c}" | grep -c "^${absent}\$")" "0"
    ref="$(secret_key_env_ref "${f}" "${c}" "${present}")"
    sname="${ref%/*}"
    if secret_has_key "${f}" "${sname}" "${present}"; then pass "[7] ${label}: ${c} ${present} secretKeyRef resolves to a rendered Secret key"; else fail "[7] ${label}: ${c} ${present} secretKeyRef '${ref}' does not resolve"; fi
    eq "[7] ${label}: ${c} ${present} has no literal value" "$(yqv "${f}" "${SS_SEL} | $(container_path "${c}") | .env[] | select(.name==\"${present}\") | .value // \"\"")" ""
  done
  eq "[7] ${label}: ${present} value in Secret" "$(secret_key_value "${f}" "$(secret_key_env_ref "${f}" executor "${present}" | sed 's#/.*##')" "${present}")" "${want}"
}
partial_case clientID-only CLIENT_ID CLIENT_SECRET "${CLIENT_ID_VAL}" --set crowdstrikeConfig.clientSecret=
partial_case clientSecret-only CLIENT_SECRET CLIENT_ID "${CLIENT_SECRET_VAL}" --set crowdstrikeConfig.clientID=

NOCRED="${TMP}/nocred.yaml"
if render_must 7 "${NOCRED}" --set crowdstrikeConfig.clientID= --set crowdstrikeConfig.clientSecret= --set-json 'registryConfigs=[]'; then
  eq "[7] no credentials, no registries: no Secret rendered" "$(count_kind "${NOCRED}" Secret)" "0"
  for c in "${CONTAINERS[@]}"; do
    eq "[7] no credentials: ${c} has no envFrom.secretRef" "$(envfrom_names "${NOCRED}" "${c}" secretRef | grep -c .)" "0"
    eq "[7] no credentials: ${c} has no CLIENT_* env" "$(env_names "${NOCRED}" "${c}" | grep -c -e '^CLIENT_ID$' -e '^CLIENT_SECRET$')" "0"
  done
fi

echo "== 8. executor.additionalSecretEnvFrom / additionalCMEnvFrom =="
ADD_ARGS=(--set-json 'executor.additionalSecretEnvFrom=[{"name":"extra-secret","optional":true}]'
          --set-json 'executor.additionalCMEnvFrom=[{"name":"extra-cm","optional":true}]')
ADD="${TMP}/additional.yaml"
if render_must 8 "${ADD}" "${ADD_ARGS[@]}"; then
  for c in "${CONTAINERS[@]}"; do
    eq "[8] ${c}: additionalSecretEnvFrom rendered as secretRef" "$(envfrom_names "${ADD}" "${c}" secretRef | grep -cx 'extra-secret')" "1"
    eq "[8] ${c}: additionalCMEnvFrom rendered as configMapRef" "$(envfrom_names "${ADD}" "${c}" configMapRef | grep -cx 'extra-cm')" "1"
    eq "[8] ${c}: chart credentials secretRef still present" "$(envfrom_names "${ADD}" "${c}" secretRef | grep -c -- '-credentials$')" "1"
    eq "[8] ${c}: additionalSecretEnvFrom optional flag kept" "$(yqv "${ADD}" "${SS_SEL} | $(container_path "${c}") | .envFrom[] | select(.secretRef.name==\"extra-secret\") | .secretRef.optional")" "true"
  done
fi
ADD2="${TMP}/additional-only.yaml"
if render_must 8 "${ADD2}" --set crowdstrikeConfig.clientID= --set crowdstrikeConfig.clientSecret= --set-json 'registryConfigs=[]' "${ADD_ARGS[@]}"; then
  for c in "${CONTAINERS[@]}"; do
    eq "[8] extras only: ${c} envFrom is exactly extra-secret + extra-cm" \
      "$(envfrom_names "${ADD2}" "${c}" secretRef | tr '\n' ' ')|$(envfrom_names "${ADD2}" "${c}" configMapRef | tr '\n' ' ')" "extra-secret |extra-cm "
  done
fi

echo "== 9. tls.enable: credential handling unchanged =="
TLS="${TMP}/tls.yaml"
if render_must 9 "${TLS}" --set tls.enable=true --set "registryConfigs[0].credentials.password=${REG_PASSWORD_VAL}"; then
  for ss_name in shra-executor shra-job-controller; do
    eq "[9] ${ss_name} StatefulSet pod volume 'tls' uses secret shra-tls" \
      "$(yqv "${TLS}" "select(.kind==\"StatefulSet\" and .metadata.name==\"${ss_name}\") | .spec.template.spec.volumes[]? | select(.name==\"tls\") | .secret.secretName")" "shra-tls"
  done
  eq "[9] credentials Secret holds CLIENT_ID CLIENT_SECRET REGISTRY_CREDENTIALS" "$(all_secret_keys "${TLS}")" "CLIENT_ID CLIENT_SECRET REGISTRY_CREDENTIALS"
  "${YQ}" 'select(.kind != "Secret")' "${TLS}" >"${TMP}/tls-nonsecret.yaml"
  check "[9] registry password not in any non-Secret object" bash -c "! grep -qF -- '${REG_PASSWORD_VAL}' '${TMP}/tls-nonsecret.yaml'"
  check "[9] clientSecret not in any non-Secret object" bash -c "! grep -qF -- '${CLIENT_SECRET_VAL}' '${TMP}/tls-nonsecret.yaml'"
  for c in "${CONTAINERS[@]}"; do
    for var in CLIENT_ID CLIENT_SECRET; do
      eq "[9] ${c}: ${var} uses secretKeyRef" "$(secret_key_env_ref "${TLS}" "${c}" "${var}")" "shra-executor-credentials/${var}"
    done
    eq "[9] ${c}: envFrom.secretRef to credentials Secret" "$(envfrom_names "${TLS}" "${c}" secretRef | grep -c -- '-credentials$')" "1"
  done
fi

echo "== 10. clientSecretRef together with registryConfigs =="
RR="${TMP}/ref-registry.yaml"
if render_must 10 "${RR}" --set crowdstrikeConfig.clientSecretRef=my-secret --set "registryConfigs[0].credentials.password=${REG_PASSWORD_VAL}"; then
  eq "[10] chart Secret holds only REGISTRY_CREDENTIALS" "$(all_secret_keys "${RR}")" "REGISTRY_CREDENTIALS"
  check "[10] clientSecret value not rendered anywhere" bash -c "! grep -qF -- '${CLIENT_SECRET_VAL}' '${RR}'"
  for c in "${CONTAINERS[@]}"; do
    eq "[10] ${c}: no CLIENT_* env entries" "$(env_names "${RR}" "${c}" | grep -c -e '^CLIENT_ID$' -e '^CLIENT_SECRET$')" "0"
    eq "[10] ${c}: envFrom.secretRef my-secret present" "$(envfrom_names "${RR}" "${c}" secretRef | grep -cx 'my-secret')" "1"
    eq "[10] ${c}: envFrom.secretRef to chart credentials Secret present" "$(envfrom_names "${RR}" "${c}" secretRef | grep -c -- '-credentials$')" "1"
  done
  val="$(secret_key_value "${RR}" shra-executor-credentials REGISTRY_CREDENTIALS)"
  if printf '%s' "${val}" | grep -qF -- "${REG_PASSWORD_VAL}"; then pass "[10] chart Secret REGISTRY_CREDENTIALS carries the registry password"; else fail "[10] chart Secret REGISTRY_CREDENTIALS missing the registry password"; fi
fi

echo "== 11. checksum/secret tracks credential and proxy values; no checksum/config =="
BASE_ARGS=(--set "registryConfigs[0].credentials.password=${REG_PASSWORD_VAL}")
CS_BASE="${TMP}/cs-base.yaml"; CS_BASE2="${TMP}/cs-base2.yaml"
render_must 11 "${CS_BASE}" "${BASE_ARGS[@]}" && render_must 11 "${CS_BASE2}" "${BASE_ARGS[@]}" || true
SEC0="$(ann "${CS_BASE}" checksum/secret)"
check "[11] checksum/secret is a sha256 hex digest" bash -c "[[ '${SEC0}' =~ ^[0-9a-f]{64}\$ ]]"
eq "[11] identical values: checksum/secret stable" "$(ann "${CS_BASE2}" checksum/secret)" "${SEC0}"
eq "[11] checksum/config annotation is gone" "$(yqv "${CS_BASE}" "${SS_SEL} | .spec.template.metadata.annotations | has(\"checksum/config\")")" "false"

checksum_case() { # checksum_case <label> <secret: changed|same> helm-args...
  local label="$1" wsec="$2"; shift 2
  local f="${TMP}/cs-${label}.yaml"
  render_must 11 "${f}" "${BASE_ARGS[@]}" "$@" || return
  local s; s="$(ann "${f}" checksum/secret)"
  if [ "${wsec}" = changed ]; then
    [ -n "${s}" ] && [ "${s}" != "${SEC0}" ] && pass "[11] ${label}: checksum/secret changes" || fail "[11] ${label}: checksum/secret did not change"
  else
    [ -n "${s}" ] && [ "${s}" = "${SEC0}" ] && pass "[11] ${label}: checksum/secret unchanged" || fail "[11] ${label}: checksum/secret unexpectedly changed"
  fi
}
checksum_case clientSecret-change changed --set crowdstrikeConfig.clientSecret=rotated-secret-value
checksum_case clientID-change changed --set crowdstrikeConfig.clientID=rotated-client-id
checksum_case registry-password-change changed --set "registryConfigs[0].credentials.password=${REG_PASSWORD_VAL}-rotated"
checksum_case registry-username-change changed --set "registryConfigs[0].credentials.username=otherUser"
checksum_case clientSecretRef-set changed --set crowdstrikeConfig.clientSecretRef=my-secret
checksum_case proxy-http-added changed --set "proxyConfig.HTTP_PROXY=${PROXY_HTTP}"
checksum_case proxy-https-added changed --set "proxyConfig.HTTPS_PROXY=${PROXY_HTTPS}"
checksum_case proxy-no-added changed --set "proxyConfig.NO_PROXY=${PROXY_NO_SET}"
checksum_case no-proxy-secret-untouched-by-additionalEnv same --set-json 'executor.additionalEnv=[{"name":"X","value":"1"}]'

CS_PA="${TMP}/cs-proxyA.yaml"; CS_PB="${TMP}/cs-proxyB.yaml"
if render_must 11 "${CS_PA}" "${BASE_ARGS[@]}" --set "proxyConfig.HTTP_PROXY=${PROXY_HTTP}" && \
   render_must 11 "${CS_PB}" "${BASE_ARGS[@]}" --set "proxyConfig.HTTP_PROXY=${PROXY_HTTP}-changed"; then
  a="$(ann "${CS_PA}" checksum/secret)"; b="$(ann "${CS_PB}" checksum/secret)"
  [ -n "${a}" ] && [ "${a}" != "${b}" ] && pass "[11] proxy value change: checksum/secret changes" || fail "[11] proxy value change: checksum/secret did not change"
fi

echo
echo "passed=${PASSES} failed=${FAILURES}"
[ "${FAILURES}" -eq 0 ]
