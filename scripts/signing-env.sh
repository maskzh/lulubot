#!/usr/bin/env bash
# LuluBot 签名配置（由 create-signing-cert.sh / build-app.sh / release.sh 共用，source 引入）

# 自签证书通用名称
SIGN_IDENTITY="${LULUBOT_SIGN_IDENTITY:-LuluBot Local Signing}"
# Apple Development 证书的团队 ID（证书 OU），由使用者通过 LULUBOT_TEAM_ID 指定；留空时匹配任意有效的 Apple Development 身份
SIGN_TEAM_ID="${LULUBOT_TEAM_ID:-}"
# 专用签名钥匙串：与登录钥匙串隔离，命令行即可解锁，不弹系统窗口
SIGN_KEYCHAIN="${HOME}/Library/Keychains/lulubot-signing.keychain-db"
# 本机签名机密目录（仅本账户可读）
SIGN_SECRETS_DIR="${HOME}/.config/lulubot"
# 专用钥匙串的解锁密码（同时是 p12 备份的口令）
SIGN_PASSWORD_FILE="${SIGN_SECRETS_DIR}/signing-keychain-password"
# 证书与私钥的 p12 备份
SIGN_BACKUP_P12="${SIGN_SECRETS_DIR}/lulubot-signing.p12"

# 实际用于 codesign 的身份：Apple Development 时为 SHA-1，自签时为证书名
SIGN_CODESIGN_IDENTITY="${SIGN_IDENTITY}"
# 身份所在钥匙串；空表示在登录钥匙串里（不传 --keychain）
SIGN_CODESIGN_KEYCHAIN="${SIGN_KEYCHAIN}"
# 是否使用 Apple Development 身份（团队 ID 校验与提示文案用）
SIGN_USES_APPLE_DEVELOPMENT=0

# 在登录钥匙串里查找本团队有效的 Apple Development 身份，输出 SHA-1；找不到返回 1
find_apple_development_identity() {
  local hashes hash subject
  # 先取有效签名身份（含私钥、未过期）的 SHA-1，避免选中过期的同名证书
  hashes="$(security find-identity -v -p codesigning 2>/dev/null \
    | sed -n 's/^ *[0-9]*) \([0-9A-Fa-f]\{40\}\) "Apple Development:.*/\1/p')"
  [ -n "${hashes}" ] || return 1
  while IFS= read -r hash; do
    [ -n "${hash}" ] || continue
    # 按哈希定位证书并核对团队 ID（证书 OU）
    subject="$(security find-certificate -a -Z -p 2>/dev/null | awk -v h="${hash}" '
      /^SHA-1 hash: / { found = ($3 == h) }
      found && /^-----BEGIN CERTIFICATE-----/ { printing = 1 }
      printing { print }
      printing && /^-----END CERTIFICATE-----/ { exit }
    ' | openssl x509 -noout -subject -nameopt RFC2253 2>/dev/null)"
    if [ -z "${SIGN_TEAM_ID}" ] || case "${subject}" in *"OU=${SIGN_TEAM_ID}"*) true ;; *) false ;; esac; then
      printf '%s\n' "${hash}"
      return 0
    fi
  done <<< "${hashes}"
  return 1
}

# 选择签名身份：优先本团队有效的 Apple Development 证书，找不到时回退自签证书与专用钥匙串
resolve_signing_identity() {
  # 显式设置时保持原有专用钥匙串流程；"-" 表示 ad-hoc 签名（公开发布不携带个人证书）
  if [ -n "${LULUBOT_SIGN_IDENTITY:-}" ]; then
    SIGN_CODESIGN_IDENTITY="${LULUBOT_SIGN_IDENTITY}"
    if [ "${LULUBOT_SIGN_IDENTITY}" = "-" ]; then
      SIGN_CODESIGN_KEYCHAIN=""
    else
      SIGN_CODESIGN_KEYCHAIN="${SIGN_KEYCHAIN}"
    fi
    SIGN_USES_APPLE_DEVELOPMENT=0
    return 0
  fi
  local hash
  if hash="$(find_apple_development_identity)"; then
    SIGN_CODESIGN_IDENTITY="${hash}"
    # Apple Development 证书在登录钥匙串里，签名时不传 --keychain
    SIGN_CODESIGN_KEYCHAIN=""
    SIGN_USES_APPLE_DEVELOPMENT=1
  else
    SIGN_CODESIGN_IDENTITY="${SIGN_IDENTITY}"
    SIGN_CODESIGN_KEYCHAIN="${SIGN_KEYCHAIN}"
    SIGN_USES_APPLE_DEVELOPMENT=0
  fi
}

# 当前签名身份的展示名（Apple Development 取证书全名）
signing_identity_display_name() {
  local name=""
  if [ "${SIGN_USES_APPLE_DEVELOPMENT}" = "1" ]; then
    name="$(security find-identity -v -p codesigning 2>/dev/null \
      | sed -n "s/^ *[0-9]*) ${SIGN_CODESIGN_IDENTITY} \"\(.*\)\"$/\1/p")"
  fi
  printf '%s\n' "${name:-${SIGN_CODESIGN_IDENTITY}}"
}

# 专用钥匙串与证书都就绪时解锁并返回 0，否则返回 1
unlock_signing_keychain() {
  [ -f "${SIGN_KEYCHAIN}" ] && [ -f "${SIGN_PASSWORD_FILE}" ] || return 1
  security unlock-keychain -p "$(cat "${SIGN_PASSWORD_FILE}")" "${SIGN_KEYCHAIN}" || return 1
  security find-certificate -c "${SIGN_IDENTITY}" "${SIGN_KEYCHAIN}" >/dev/null 2>&1
}

# 核对 Apple Development 签名产物的 TeamIdentifier：必须非空且非 not set；显式指定 LULUBOT_TEAM_ID 时须精确匹配
verify_signed_team_id() {
  local actual="${1:-}"
  [ "${SIGN_USES_APPLE_DEVELOPMENT}" = "1" ] || return 0
  if [ -z "${actual}" ] || [ "${actual}" = "not set" ]; then
    echo "签名身份异常：Apple Development 签名缺少 TeamIdentifier" >&2
    return 1
  fi
  if [ -n "${SIGN_TEAM_ID}" ] && [ "${actual}" != "${SIGN_TEAM_ID}" ]; then
    echo "签名身份异常：TeamIdentifier=${actual}（期望 ${SIGN_TEAM_ID}）" >&2
    return 1
  fi
  return 0
}
