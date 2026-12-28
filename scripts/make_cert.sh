#!/bin/bash
# コード署名用の自己署名の証明書を作り、ログインのキーチェーンに入れる。
# 組み立て直しても、マイクとシステムオーディオ録音の許可が残るようにするため。
#
# - 鍵と証明書は macOS の openssl（LibreSSL）で作る。有効期限は 10 年。
# - キーチェーンに入れるとき、codesign にだけ鍵を使うことを許す（-T /usr/bin/codesign）。
# - 信頼の設定は変えない（変えるにはパスワードの入力が要る。codesign は信頼されていなくても署名できる）。
# - 同じ名前の証明書があれば、何もしない。
set -euo pipefail
umask 077

SIGN_NAME="${SIGN_NAME:-MinutesApp Local Signing}"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

if security find-certificate -c "$SIGN_NAME" "$KEYCHAIN" >/dev/null 2>&1; then
    echo "証明書 \"$SIGN_NAME\" はもうあります。"
    if ! security find-identity -p codesigning "$KEYCHAIN" | grep -Fq "\"$SIGN_NAME\""; then
        echo "同名の証明書に対応する署名鍵が見つかりません。追加は行いません。" >&2
        exit 1
    fi
    exit 0
fi

work="$(mktemp -d -t minutes-cert)"
trap 'rm -rf "$work"' EXIT

cat > "$work/cert.cnf" <<EOF
[ req ]
distinguished_name = dn
x509_extensions = ext
prompt = no
[ dn ]
CN = $SIGN_NAME
[ ext ]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
EOF

/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -config "$work/cert.cnf" -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
# p12 の受け渡しにだけ使う一時の合言葉。ファイルは終わったら消す。
pass="$(/usr/bin/openssl rand -hex 16)"
/usr/bin/openssl pkcs12 -export -inkey "$work/key.pem" -in "$work/cert.pem" \
    -name "$SIGN_NAME" -out "$work/identity.p12" -passout "pass:$pass"

/usr/bin/openssl pkcs12 -in "$work/identity.p12" -passin "pass:$pass" -noout
if ! security import "$work/identity.p12" -f pkcs12 -k "$KEYCHAIN" -P "$pass" -T /usr/bin/codesign >/dev/null; then
    echo "ログインキーチェーンに取り込めません。Mac のターミナルで scripts/make_cert.sh を実行してください。" >&2
    exit 1
fi
echo "証明書 \"$SIGN_NAME\" をログインのキーチェーンに入れました。"
security find-identity -p codesigning "$KEYCHAIN" | grep -Fq "\"$SIGN_NAME\""
