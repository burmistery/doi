#!/usr/bin/env bash
# Подпись собранного debug .app и упаковка .ipa по текущему профилю xtool.
#
#   ./scripts/sign-ipa.sh --check    проверить, есть ли действующий профиль
#   ./scripts/sign-ipa.sh            подписать App/xtool/Stead.app в dist/Stead.ipa
#
# Зачем: xtool `dev build -s -i` при каждом обновлении профиля ходит в Apple
# через внешний anisette-сервис mac-ani.jkcoxson.com. Когда сервис отвечает
# 502, сборка .ipa падает, хотя на диске уже лежит действующий профиль
# (embedded.mobileprovision) и сертификат команды. Скрипт переиспользует
# профиль из прошлого dist/Stead.ipa (или из .app), подписывает rcodesign
# рекурсивно все вложенные dylib и собирает .ipa без обращения к Apple.
#
# Ключ и сертификат берутся из ~/.config/xtool/data/<TEAMID> (их сохраняет
# `xtool auth login`). Срок действия профиля проверяется: истёкший профиль
# скрипт не берёт — тогда нужен xtool с живым Apple-сервисом.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="${STEAD_APP_DIR:-$ROOT/App/xtool/Stead.app}"
OUT_IPA="${STEAD_IPA:-$ROOT/dist/Stead.ipa}"
XTOOL="${STEAD_XTOOL:-$HOME/.local/bin/xtool}"
RCODESIGN="${STEAD_RCODESIGN:-$HOME/.local/bin/rcodesign}"

die() { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }
info() { printf '==> %s\n' "$*"; }

[ -x "$RCODESIGN" ] || RCODESIGN="$(command -v rcodesign 2>/dev/null || true)"
[ -n "$RCODESIGN" ] && [ -x "$RCODESIGN" ] || die "не найден rcodesign (он идёт в комплекте xtool)"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/stead-sign.XXXXXX")"
trap 'rm -rf "$TMP"; rm -f "$OUT_IPA.tmp"' EXIT

# Команда и сертификат из хранилища xtool; fallback на ~/xtool-identity.
BUNDLE_ID="$(python3 - "$ROOT/App/xtool.yml" <<'PY'
import re, sys, pathlib
text = pathlib.Path(sys.argv[1]).read_text(encoding='utf-8')
m = re.search(r'^bundleID:\s*(\S+)', text, re.M)
print(m.group(1) if m else '')
PY
)"
[ -n "$BUNDLE_ID" ] || die "не найден bundleID в App/xtool.yml"

if [ -x "$XTOOL" ]; then
    XTOOL_TEAM="$("$XTOOL" auth status 2>/dev/null | sed -n 's/^- Team ID: //p' | head -1 || true)"
else
    XTOOL_TEAM=""
fi
TEAM_ID="${XTOOL_TEAM:-}"
if [ -z "$TEAM_ID" ]; then
    for f in "$HOME"/.config/xtool/data/*; do
        case "$(basename "$f")" in XTL*) continue ;; esac
        [ -f "$f" ] || continue
        if python3 - "$f" <<'PY' >/dev/null 2>&1
import plistlib, pathlib, sys
p = plistlib.loads(pathlib.Path(sys.argv[1]).read_bytes())
assert isinstance(p, dict) and 'certificate' in p and 'privateKey' in p
PY
        then
            TEAM_ID="$(basename "$f")"
            break
        fi
    done
fi
[ -n "$TEAM_ID" ] || die "нет сохранённой идентичности xtool: выполните xtool auth login"
IDENTITY_PLIST="$HOME/.config/xtool/data/$TEAM_ID"
[ -f "$IDENTITY_PLIST" ] || die "нет файла идентичности $IDENTITY_PLIST"

prepare_identity() {
    python3 - "$IDENTITY_PLIST" "$TMP" <<'PY'
import pathlib, plistlib, sys
plist, out = sys.argv[1], pathlib.Path(sys.argv[2])
data = plistlib.loads(pathlib.Path(plist).read_bytes())
key = data['privateKey']['data']
cert = data['certificate']
if isinstance(key, str):
    key = key.encode()
(out / 'cert.der').write_bytes(cert)
(out / 'key.pem').write_bytes(key)
PY
    openssl x509 -inform DER -in "$TMP/cert.der" -out "$TMP/cert.pem" >/dev/null 2>&1 \
        || openssl x509 -in "$TMP/cert.der" -out "$TMP/cert.pem" >/dev/null 2>&1 \
        || die "не читается сертификат из $IDENTITY_PLIST"
    cat "$TMP/key.pem" "$TMP/cert.pem" > "$TMP/identity.pem"
}

# Кандидаты профиля: прошлый .ipa, готовый .app, ~/xtool-identity.
PROFILE_CANDIDATES=()
if [ -f "$OUT_IPA" ]; then
    if unzip -p "$OUT_IPA" Payload/Stead.app/embedded.mobileprovision > "$TMP/from-ipa.mobileprovision" 2>/dev/null; then
        PROFILE_CANDIDATES+=("$TMP/from-ipa.mobileprovision")
    fi
fi
for f in "$ROOT"/App/xtool/*.app/embedded.mobileprovision "$HOME"/xtool-identity/embedded.mobileprovision; do
    [ -f "$f" ] && PROFILE_CANDIDATES+=("$f")
done
[ "${#PROFILE_CANDIDATES[@]}" -gt 0 ] || die "нет сохранённого профиля приложения (embedded.mobileprovision); выполните полную подпись через xtool, когда сервис Apple доступен"

prepare_identity
# Проверка профиля: действующий, нужная команда, тот же сертификат, наш bundle id.
PROFILE=""
for candidate in "${PROFILE_CANDIDATES[@]}"; do
    if python3 - "$candidate" "$TMP/cert.der" "$BUNDLE_ID" "$TEAM_ID" <<'PY'
import hashlib, pathlib, plistlib, re, sys, time
path, cert_path, bundle, team = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
raw = pathlib.Path(path).read_bytes()
m = re.search(rb'<\?xml.*?</plist>', raw, re.S)
if not m:
    raise SystemExit(1)
pl = plistlib.loads(m.group(0))
exp = pl.get('ExpirationDate')
if not exp or exp.timestamp() <= time.time() + 300:
    raise SystemExit(1)
if team not in (pl.get('TeamIdentifier') or []):
    raise SystemExit(1)
expected = f'{team}.XTL-{team}.{bundle}'
app_id = (pl.get('Entitlements') or {}).get('application-identifier', '')
if app_id != expected:
    raise SystemExit(1)
cert_sha1 = hashlib.sha1(pathlib.Path(cert_path).read_bytes()).digest()
if not any(hashlib.sha1(c).digest() == cert_sha1 for c in (pl.get('DeveloperCertificates') or [])):
    raise SystemExit(1)
PY
    then
        PROFILE="$candidate"
        break
    fi
done

if [ "${1:-}" = "--check" ]; then
    if [ -n "$PROFILE" ]; then
        info "действующий профиль есть: $(basename "$PROFILE") (до $(date -d @$(python3 - "$PROFILE" <<'PY'
import plistlib, re, sys
raw = open(sys.argv[1], 'rb').read(); m = re.search(rb'<\?xml.*?</plist>', raw, re.S)
print(int(plistlib.loads(m.group(0))['ExpirationDate'].timestamp()))
PY
) '+%d.%m.%Y %H:%M'))"
        exit 0
    fi
    exit 1
fi

[ -n "$PROFILE" ] || die "нет действующего профиля для $TEAM_ID.XTL-$TEAM_ID.$BUNDLE_ID; обновите профиль через xtool, когда сервис Apple доступен"
[ -d "$APP_DIR" ] || die "нет собранного приложения $APP_DIR — сначала ./scripts/ios.sh build"

cp -f "$PROFILE" "$APP_DIR/embedded.mobileprovision"
python3 - "$PROFILE" "$TMP/entitlements.plist" "$APP_DIR/Info.plist" "$TEAM_ID" "$TEAM_ID" <<'PY'
import pathlib, plistlib, re, sys
profile_path, ent_path, info_path, team, data_team = sys.argv[1:]
raw = pathlib.Path(profile_path).read_bytes()
m = re.search(rb'<\?xml.*?</plist>', raw, re.S)
profile = plistlib.loads(m.group(0))
entitlements = profile.get('Entitlements') or {}
pathlib.Path(ent_path).write_bytes(plistlib.dumps(entitlements))
info = plistlib.loads(pathlib.Path(info_path).read_bytes())
app_id = entitlements.get('application-identifier', '')
prefix = f'{team}.'
if app_id.startswith(prefix):
    # application-identifier = TEAM.XTL-TEAM.dev.stead.app
    bundle = app_id[len(prefix):]
    if not info.get('CFBundleIdentifier', '').startswith('XTL-'):
        info['CFBundleIdentifier'] = bundle
pathlib.Path(info_path).write_bytes(plistlib.dumps(info))
PY
# Отметка первой версии просит iCloud key-value; если профиль Apple не даёт
# этот entitlement, подпись всё равно соберётся, но iCloud-синхронизации не
# будет (локальная отметка работает) — предупреждаем явно.
python3 - "$ROOT/App/Support/Stead.entitlements" "$TMP/entitlements.plist" <<'PY'
import pathlib, plistlib, sys
want_path, profile_path = sys.argv[1], sys.argv[2]
if pathlib.Path(want_path).exists():
    want = plistlib.loads(pathlib.Path(want_path).read_bytes())
    have = plistlib.loads(pathlib.Path(profile_path).read_bytes())
    missing = [key for key in want if key not in have]
    if missing:
        print("ПРЕДУПРЕЖДЕНИЕ: профиль не содержит " + ", ".join(missing)
              + " — iCloud key-value недоступен, отметка первой версии только локально; "
              + "включите iCloud Key-value storage у App ID и обновите профиль", file=sys.stderr)
PY

$RCODESIGN sign --pem-file "$TMP/identity.pem" \
    -e "$TMP/entitlements.plist" \
    --timestamp-url none \
    "$APP_DIR" >/dev/null 2>&1 || die "rcodesign sign не подписал $APP_DIR"

STAGE="$TMP/Payload"
mkdir -p "$STAGE"
cp -a "$APP_DIR" "$STAGE/Stead.app"
mkdir -p "$(dirname "$OUT_IPA")"
rm -f "$OUT_IPA.tmp"
( cd "$TMP" && zip -qry -X "$OUT_IPA.tmp" Payload )
unzip -tq "$OUT_IPA.tmp" >/dev/null || die "собранный .ipa не читается zip"
# Список содержимого снимаем целиком в переменную: при `pipefail` и
# `grep -q` unzip получает SIGPIPE на закрытом канале, когда совпадение
# найдено до конца вывода, и проверка ложно падает «в .ipa нет подписи».
IPA_LISTING="$(unzip -l "$OUT_IPA.tmp")" || die "не читается список файлов .ipa"
case "$IPA_LISTING" in
    *Payload/Stead.app/_CodeSignature/CodeResources*) ;;
    *) die "в .ipa нет подписи" ;;
esac
case "$IPA_LISTING" in
    *Payload/Stead.app/embedded.mobileprovision*) ;;
    *) die "в .ipa нет профиля" ;;
esac
mv -f "$OUT_IPA.tmp" "$OUT_IPA"
info "ipa: $OUT_IPA (профиль $(basename "$PROFILE"), команда $TEAM_ID)"
