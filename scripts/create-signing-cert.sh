#!/usr/bin/env bash
# 创建 LuluBot 专用签名钥匙串与自签名代码签名证书（每台机器执行一次）。
# 固定签名身份后，用户升级 LuluBot 时「辅助功能 / 屏幕录制」等系统授权不会失效。
# 全程命令行完成、不弹任何系统窗口：远程访问与自动化发布都可用。
# 证书不需要标记为「受信任」：系统记授权认的是证书本身，与是否受信任无关。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=signing-env.sh
source "${ROOT_DIR}/scripts/signing-env.sh"
# 证书有效期（天）
VALID_DAYS=3650

if [ -f "${SIGN_KEYCHAIN}" ] && security find-certificate -c "${SIGN_IDENTITY}" "${SIGN_KEYCHAIN}" >/dev/null 2>&1; then
  echo "签名证书「${SIGN_IDENTITY}」已存在：${SIGN_KEYCHAIN}"
  exit 0
fi

mkdir -p "${SIGN_SECRETS_DIR}"
chmod 700 "${SIGN_SECRETS_DIR}"
# 钥匙串解锁密码（同时作为 p12 备份的口令），只有本账户可读
umask 077
/usr/bin/openssl rand -hex 24 > "${SIGN_PASSWORD_FILE}"
PASSWORD="$(cat "${SIGN_PASSWORD_FILE}")"

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${WORK_DIR}"' EXIT
cat > "${WORK_DIR}/cert.conf" <<CONF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = ${SIGN_IDENTITY}
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CONF
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days "${VALID_DAYS}" \
  -keyout "${WORK_DIR}/key.pem" -out "${WORK_DIR}/cert.pem" -config "${WORK_DIR}/cert.conf" 2>/dev/null
/usr/bin/openssl pkcs12 -export -inkey "${WORK_DIR}/key.pem" -in "${WORK_DIR}/cert.pem" \
  -out "${SIGN_BACKUP_P12}" -passout "pass:${PASSWORD}"

rm -f "${SIGN_KEYCHAIN}"
security create-keychain -p "${PASSWORD}" "${SIGN_KEYCHAIN}"
# 不自动上锁（签名前也会显式解锁）
security set-keychain-settings "${SIGN_KEYCHAIN}"
security unlock-keychain -p "${PASSWORD}" "${SIGN_KEYCHAIN}"
security import "${SIGN_BACKUP_P12}" -k "${SIGN_KEYCHAIN}" -P "${PASSWORD}" -T /usr/bin/codesign >/dev/null
# 预先允许 codesign 使用私钥，签名时不再弹窗询问
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "${PASSWORD}" "${SIGN_KEYCHAIN}" >/dev/null

echo "已创建签名证书「${SIGN_IDENTITY}」：${SIGN_KEYCHAIN}"
echo "请备份 ${SIGN_BACKUP_P12} 与其口令 ${SIGN_PASSWORD_FILE}（建议存入密码管理器）："
echo "私钥丢失后只能换新证书，所有用户升级时都要重新授予一次辅助功能与屏幕录制权限。"
