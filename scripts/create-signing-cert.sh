#!/usr/bin/env bash
# 在本机登录钥匙串中创建自签名代码签名证书（每台机器执行一次）。
# 固定签名身份后，重新构建不会让「辅助功能 / 屏幕录制」等系统授权失效。
set -euo pipefail

# 证书通用名称，需与 build-app.sh 中的默认签名身份保持一致
CERT_NAME="${AGENTBOT_SIGN_IDENTITY:-AgentBot Local Signing}"
# 证书有效期（天）
VALID_DAYS=3650
KEYCHAIN="${HOME}/Library/Keychains/login.keychain-db"

if security find-certificate -c "${CERT_NAME}" "${KEYCHAIN}" >/dev/null 2>&1; then
  echo "证书「${CERT_NAME}」已存在，无需重复创建"
  exit 0
fi

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${WORK_DIR}"' EXIT
# p12 临时导出口令，仅用于本次导入
P12_PASS="agentbot-$$"

cat > "${WORK_DIR}/cert.conf" <<CONF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = ${CERT_NAME}
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CONF

/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days "${VALID_DAYS}" \
  -keyout "${WORK_DIR}/key.pem" -out "${WORK_DIR}/cert.pem" -config "${WORK_DIR}/cert.conf"
/usr/bin/openssl pkcs12 -export -inkey "${WORK_DIR}/key.pem" -in "${WORK_DIR}/cert.pem" \
  -out "${WORK_DIR}/cert.p12" -passout "pass:${P12_PASS}"

security import "${WORK_DIR}/cert.p12" -k "${KEYCHAIN}" -P "${P12_PASS}" -T /usr/bin/codesign
# 将证书标记为代码签名受信任（会弹出系统密码确认）
security add-trusted-cert -p codeSign -k "${KEYCHAIN}" "${WORK_DIR}/cert.pem"

echo "已创建签名证书「${CERT_NAME}」。之后 scripts/build-app.sh 会自动使用它。"
echo "首次切换签名后，需要在系统设置中重新授予一次 AgentBot 的辅助功能与屏幕录制权限。"
