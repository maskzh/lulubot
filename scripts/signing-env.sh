#!/usr/bin/env bash
# LuluBot 签名配置（由 create-signing-cert.sh / build-app.sh / release.sh 共用，source 引入）

# 证书通用名称
SIGN_IDENTITY="${LULUBOT_SIGN_IDENTITY:-LuluBot Local Signing}"
# 专用签名钥匙串：与登录钥匙串隔离，命令行即可解锁，不弹系统窗口
SIGN_KEYCHAIN="${HOME}/Library/Keychains/lulubot-signing.keychain-db"
# 本机签名机密目录（仅本账户可读）
SIGN_SECRETS_DIR="${HOME}/.config/lulubot"
# 专用钥匙串的解锁密码（同时是 p12 备份的口令）
SIGN_PASSWORD_FILE="${SIGN_SECRETS_DIR}/signing-keychain-password"
# 证书与私钥的 p12 备份
SIGN_BACKUP_P12="${SIGN_SECRETS_DIR}/lulubot-signing.p12"

# 专用钥匙串与证书都就绪时解锁并返回 0，否则返回 1
unlock_signing_keychain() {
  [ -f "${SIGN_KEYCHAIN}" ] && [ -f "${SIGN_PASSWORD_FILE}" ] || return 1
  security unlock-keychain -p "$(cat "${SIGN_PASSWORD_FILE}")" "${SIGN_KEYCHAIN}" || return 1
  security find-certificate -c "${SIGN_IDENTITY}" "${SIGN_KEYCHAIN}" >/dev/null 2>&1
}
