#!/bin/bash
# 署名の証明書とプロファイルの期限 (30 日前から) と失効を見張る。
# 問題があれば通知を出して終了コード 1、無ければ 0。LaunchAgent から毎日実行する (Config/LaunchAgent.check-signing.plist)。
# 証明書は期限ではなく失効を見る: 期限内でも失効した証明書で署名したアプリは起動しなくなる (2026-11-29・2026-12-02)。
# 失効の確認は `security verify-cert -R online` (OCSP) で行う。`security find-identity -v` は失効を見ず、失効した証明書も valid と出す。
set -uo pipefail

problems=()
notes=()
now=$(date +%s)

check_cert_pem() {
    # $1: PEM ファイル, $2: どこで見つけたか
    local pem="$1" where="$2"
    local fp serial notafter expiry_epoch days
    fp=$(openssl x509 -in "$pem" -noout -fingerprint -sha1 2>/dev/null | cut -d= -f2 | tr -d :)
    serial=$(openssl x509 -in "$pem" -noout -serial 2>/dev/null | cut -d= -f2)
    notafter=$(openssl x509 -in "$pem" -noout -enddate 2>/dev/null | cut -d= -f2)
    expiry_epoch=$(date -j -f "%b %d %T %Y %Z" "$notafter" +%s 2>/dev/null || echo 0)
    days=$(( (expiry_epoch - now) / 86400 ))
    if ! security verify-cert -c "$pem" -p codeSign -R online >/dev/null 2>&1; then
        problems+=("証明書 ${fp:0:8}… (serial $serial, $where) が失効しているか確認できません")
        return
    fi
    if [ "$days" -lt 0 ]; then
        problems+=("証明書 ${fp:0:8}… (serial $serial, $where) の期限が切れています ($notafter)")
    elif [ "$days" -le 30 ]; then
        problems+=("証明書 ${fp:0:8}… (serial $serial, $where) の期限まで ${days} 日です ($notafter)")
    else
        notes+=("証明書 ${fp:0:8}… ($where) 期限まで ${days} 日・失効なし")
    fi
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# キーチェーンの Apple Development 証明書
for kc in ~/Library/Keychains/login.keychain-db ~/Library/Keychains/apple-development.keychain-db; do
    [ -f "$kc" ] || continue
    python3 - "$kc" "$work" <<'PY'
import subprocess, sys
kc, work = sys.argv[1], sys.argv[2]
out = subprocess.run(["security", "find-certificate", "-a", "-p", "-c", "Apple Development", kc],
                     capture_output=True, text=True).stdout
i = 0
for chunk in out.split("-----BEGIN CERTIFICATE-----"):
    if "MII" not in chunk:
        continue
    i += 1
    with open(f"{work}/cert-{i}.pem", "w") as f:
        f.write("-----BEGIN CERTIFICATE-----" + chunk)
PY
    for pem in "$work"/cert-*.pem; do
        [ -f "$pem" ] || continue
        check_cert_pem "$pem" "$(basename "$kc")"
        rm -f "$pem"
    done
done

# PadBridge の開発プロファイルの期限
profile_dir=~/Library/Developer/Xcode/UserData/"Provisioning Profiles"
if [ -d "$profile_dir" ]; then
    for pf in "$profile_dir"/*.mobileprovision; do
        [ -f "$pf" ] || continue
        name=$(security cms -D -i "$pf" 2>/dev/null | plutil -extract Name raw -o - - 2>/dev/null || echo "")
        case "$name" in *padbridge*|*PadBridge*) ;; *) continue ;; esac
        exp=$(security cms -D -i "$pf" 2>/dev/null | plutil -extract ExpirationDate raw -o - - 2>/dev/null)
        exp_epoch=$(date -j -f "%Y-%m-%dT%H:%M:%SZ" "$exp" +%s 2>/dev/null || echo 0)
        days=$(( (exp_epoch - now) / 86400 ))
        if [ "$days" -le 30 ]; then
            problems+=("プロファイル '$name' の期限まで ${days} 日です ($exp)")
        else
            notes+=("プロファイル '$name' 期限まで ${days} 日")
        fi
    done
fi

# インストール済み Host の署名の証明書
for app in "/Applications/PadBridge Host.app" ~/Documents/GitHub/pad-bridge/build/DerivedData/Build/Products/Debug/"PadBridge Host.app"; do
    [ -d "$app" ] || continue
    rm -rf "$work/leaf" && mkdir -p "$work/leaf"
    (cd "$work/leaf" && codesign -d --extract-certificates "$app" >/dev/null 2>&1)
    leaf=$(ls "$work"/leaf/codesign0 2>/dev/null || true)
    if [ -n "$leaf" ]; then
        openssl x509 -inform DER -in "$leaf" -out "$work/leaf.pem" 2>/dev/null
        check_cert_pem "$work/leaf.pem" "$app の署名"
    fi
    if ! codesign --verify --deep --strict "$app" >/dev/null 2>&1; then
        problems+=("$app の署名の検証に失敗しました")
    fi
done

echo "$(date '+%F %T') check-signing: ${#problems[@]} 件の問題"
for n in "${notes[@]:-}"; do [ -n "$n" ] && echo "  OK: $n"; done
if [ "${#problems[@]}" -gt 0 ]; then
    for p in "${problems[@]}"; do echo "  問題: $p"; done
    msg=$(printf '%s\n' "${problems[@]}")
    osascript -e "display notification \"$msg\" with title \"PadBridge 署名の見張り\"" >/dev/null 2>&1 || true
    exit 1
fi
exit 0
