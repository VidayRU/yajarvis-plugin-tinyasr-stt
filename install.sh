#!/usr/bin/env bash
# install.sh — установка локального STT TinyASR на Яндекс Станцию (Лайт/Мини)
# для ядра YaJarvis. Запускается на КОМПЬЮТЕРЕ (не на колонке!):
# у busybox-wget в прошивке нет HTTPS, поэтому скачивание — на ПК,
# а на колонку файлы доставляются через adb (или SSH) и разворачиваются там.
#
# Что ставится (всё локально, без облаков):
#   /data/opt/tinyasrd/tinyasrd              — нативный демон (aarch64, статика, GPL-3.0)
#   /data/opt/tinyasrd/models/en-ru-uk.tzf   — модель TinyASR (Apache-2.0, ~38 МБ)
#   /data/opt/tinyasrd/models/silero_vad.onnx
#   /etc/init.d/S99tinyasrd                  — автозапуск (когда ставим в /data)
#
# Использование:
#   bash <(curl -fsSL https://github.com/VidayRU/yajarvis-plugin-tinyasr-stt/releases/latest/download/install.sh) --speaker IP-КОЛОНКИ
#
# Опции:
#   --speaker IP        IP колонки (обязательно)
#   --method adb|ssh    способ доставки (по умолчанию adb; adb должен быть
#                       включён в прошивке — см. README; ssh — dropbear :2222)
#   --ssh-port PORT     порт SSH (по умолчанию 2222)
#   --force             переустановить, даже если демон уже работает
#   --offline DIR       брать файлы из локальной папки DIR вместо скачивания
#   --prefix PATH       ставить в PATH вместо /data/opt/tinyasrd (для теста;
#                       автозапуск при этом не устанавливается)
#
# Требования на ПК: bash + (curl или wget) + adb ИЛИ ssh.
set -euo pipefail

# Git Bash (MSYS) не должен превращать пути /data/... в Windows-пути;
# локальные пути для adb конвертируются явно через cygpath (см. push_dev).
export MSYS_NO_PATHCONV=1

REPO="VidayRU/yajarvis-plugin-tinyasr-stt"
BASE="https://github.com/$REPO/releases/latest/download"
PREFIX="/data/opt/tinyasrd"
METHOD="adb"
SSH_PORT="2222"
SPEAKER=""
FORCE=0
OFFLINE=""

ASSETS=(tinyasrd en-ru-uk.tzf.gz silero_vad.onnx.gz SHA256SUMS)

die() { echo "ОШИБКА: $*" >&2; exit 1; }
info() { echo ":: $*"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --speaker)  SPEAKER="${2:?}"; shift 2 ;;
    --method)   METHOD="${2:?}"; shift 2 ;;
    --ssh-port) SSH_PORT="${2:?}"; shift 2 ;;
    --force)    FORCE=1; shift ;;
    --offline)  OFFLINE="${2:?}"; shift 2 ;;
    --prefix)   PREFIX="${2:?}"; shift 2 ;;
    -h|--help)  grep '^#' "$0" | head -30; exit 0 ;;
    *) die "неизвестная опция: $1 (см. --help)" ;;
  esac
done

[ -n "$SPEAKER" ] || die "укажите --speaker IP-КОЛОНКИ"
case "$METHOD" in adb|ssh) ;; *) die "--method должен быть adb или ssh" ;; esac

# --- инструменты на ПК ---
fetch() { # fetch URL DEST
  if command -v curl >/dev/null 2>&1; then curl -fsSL --retry 2 -o "$2" "$1"
  elif command -v wget >/dev/null 2>&1; then wget -q -O "$2" "$1"
  else die "нужен curl или wget на компьютере"; fi
}

# --- скачивание ---
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
if [ -n "$OFFLINE" ]; then
  info "беру файлы из $OFFLINE"
  for a in "${ASSETS[@]}"; do
    [ -f "$OFFLINE/$a" ] || die "в $OFFLINE нет $a"
    cp "$OFFLINE/$a" "$TMP/$a"
  done
else
  info "скачиваю файлы релиза $REPO (~34 МБ)…"
  for a in "${ASSETS[@]}"; do fetch "$BASE/$a" "$TMP/$a"; done
fi

# --- проверка контрольных сумм на ПК ---
if command -v sha256sum >/dev/null 2>&1 || command -v shasum >/dev/null 2>&1; then
  [ -f "$TMP/SHA256SUMS" ] || die "нет SHA256SUMS — не чем проверять целостность"
  ( cd "$TMP" && (sha256sum -c SHA256SUMS --ignore-missing 2>/dev/null || \
    shasum -a 256 -c SHA256SUMS --ignore-missing) ) >/dev/null \
    || die "контрольная сумма ассета не совпала — прервано (файл повреждён или подменён)"
  info "контрольные суммы верны"
else
  info "ВНИМАНИЕ: на ПК нет sha256sum/shasum — проверка пропущена"
fi

# --- доставка на колонку ---
# staging кладём рядом с префиксом (тот же раздел; после установки удаляется)
DEV_TMP="$(dirname "$PREFIX")/tmp-tinyasrd-install"
run_dev() {
  case "$METHOD" in
    adb) adb -s "$SPEAKER:5555" shell "$@" ;;
    ssh) ssh -o ConnectTimeout=8 -p "$SSH_PORT" "root@$SPEAKER" "$@" ;;
  esac
}
push_dev() { # push_dev LOCAL REMOTE
  case "$METHOD" in
    adb)
      local_src="$1"
      if command -v cygpath >/dev/null 2>&1; then local_src="$(cygpath -w "$local_src")"; fi
      adb -s "$SPEAKER:5555" push "$local_src" "$2" >/dev/null ;;
    ssh) cat "$1" | ssh -o ConnectTimeout=8 -p "$SSH_PORT" "root@$SPEAKER" "cat > '$2'" ;;
  esac
}

info "проверяю колонку $SPEAKER ($METHOD)…"
if [ "$METHOD" = adb ]; then
  adb connect "$SPEAKER:5555" >/dev/null 2>&1 || true
  run_dev "echo OK" >/dev/null 2>&1 || die "adb не отвечает на $SPEAKER:5555. Включите сетевой adb (см. README) или используйте --method ssh"
else
  run_dev "echo OK" >/dev/null 2>&1 || die "ssh не отвечает на root@$SPEAKER:$SSH_PORT (dropbear ставится по см. README)"
fi

# уже установлен?
if [ "$FORCE" != 1 ]; then
  H="$(run_dev "wget -q -O- http://127.0.0.1:8765/health 2>/dev/null" | tr -d '\r' || true)"
  case "$H" in
    *'"ok":true'*)
      info "TinyASR уже установлен и работает: $H"
      info "чтобы переустановить, запустите с --force"
      exit 0 ;;
  esac
fi

# место на диске (нужно ~80 МБ: сжатые архивы + распакованная модель)
AVAIL_K="$(run_dev "df -k $(dirname "$PREFIX") 2>/dev/null | awk 'NR==2{print \$4}'" | tr -d '\r')"
case "$AVAIL_K" in
  ''|*[!0-9]*) AVAIL_K=0 ;;
esac
if [ "$AVAIL_K" -lt 81920 ]; then
  die "мало места: свободно $((AVAIL_K/1024)) МБ, нужно ~80 МБ. Освободите /data (например, удалите старый бэкап jarvisd.0.11.5.bak) и повторите"
fi

# порт: у тестового префикса не занимаем 8765 (там может работать боевой демон)
PORT=8765
if [ "$PREFIX" != "/data/opt/tinyasrd" ]; then PORT=8766; fi

info "разворачиваю в $PREFIX (демон на порту $PORT)…"
run_dev "mkdir -p '$PREFIX/models' '$DEV_TMP'" >/dev/null
for a in tinyasrd en-ru-uk.tzf.gz silero_vad.onnx.gz SHA256SUMS; do
  info "  -> $a"
  push_dev "$TMP/$a" "$DEV_TMP/$a"
done

# проверка суммы НА колонке + распаковка + конфиг
run_dev "set -e
cd '$DEV_TMP'
grep -E ' (tinyasrd|en-ru-uk\.tzf\.gz|silero_vad\.onnx\.gz)$' SHA256SUMS > /tmp/.tasums 2>/dev/null || true
if [ -s /tmp/.tasums ]; then sha256sum -c /tmp/.tasums; else echo 'warn: нет сумм для проверки на колонке'; fi
mv tinyasrd '$PREFIX/tinyasrd'
chmod +x '$PREFIX/tinyasrd'
gunzip -c en-ru-uk.tzf.gz    > '$PREFIX/models/en-ru-uk.tzf'
gunzip -c silero_vad.onnx.gz > '$PREFIX/models/silero_vad.onnx'
printf '{\"resident\": false}' > '$PREFIX/config.json'
rm -rf '$DEV_TMP' /tmp/.tasums" | tr -d '\r'

# автозапуск (только когда ставим в /data и rootfs можно перемонтировать)
if [ "$PREFIX" = "/data/opt/tinyasrd" ]; then
  info "устанавливаю автозапуск /etc/init.d/S99tinyasrd…"
  S99_LOCAL="$TMP/S99tinyasrd"
  cat > "$S99_LOCAL" <<EOF
#!/bin/sh
# tinyasrd — локальный STT TinyASR (плагин tinyasr-stt, github.com/$REPO).
# Удалить этот файл = отключить автозапуск.
case "\$1" in
start)
    [ -x $PREFIX/tinyasrd ] || exit 0
    mkdir -p /tmp/tinyasrd
    if [ -f /tmp/tinyasrd/tinyasrd.pid ] && kill -0 "\$(cat /tmp/tinyasrd/tinyasrd.pid)" 2>/dev/null; then
        exit 0
    fi
    start-stop-daemon -S -b -m -p /tmp/tinyasrd/tinyasrd.pid -x $PREFIX/tinyasrd -- \
        --data $PREFIX --threads 3 --lang ru --beam 1 --log /tmp/tinyasrd/tinyasrd.log
    ;;
stop)
    [ -f /tmp/tinyasrd/tinyasrd.pid ] || exit 0
    kill "\$(cat /tmp/tinyasrd/tinyasrd.pid)" 2>/dev/null
    rm -f /tmp/tinyasrd/tinyasrd.pid
    ;;
esac
exit 0
EOF
  push_dev "$S99_LOCAL" /tmp/S99tinyasrd.new
  run_dev "set -e
mount -o remount,rw /
mv /tmp/S99tinyasrd.new /etc/init.d/S99tinyasrd
chmod +x /etc/init.d/S99tinyasrd
mount -o remount,ro /
/etc/init.d/S99tinyasrd start || true" | tr -d '\r'
else
  info "префикс $PREFIX — автозапуск не ставлю (после перезагрузки всё исчезнет)"
  # через adb shell фоновый процесс переживает только start-stop-daemon/setsid
  run_dev "mkdir -p /tmp/tinyasrd
start-stop-daemon -S -b -m -p /tmp/tinyasrd-test.pid -x '$PREFIX/tinyasrd' -- --data '$PREFIX' --threads 3 --lang ru --beam 1 --port $PORT --log /tmp/tinyasrd/test.log" | tr -d '\r' || true
fi

# --- проверка работоспособности ---
info "жду первый ответ демона (первая загрузка модели — до ~10 с)…"
OK=0
for i in $(seq 1 12); do
  sleep 3
  H="$(run_dev "wget -q -O- http://127.0.0.1:$PORT/health 2>/dev/null" | tr -d '\r' || true)"
  case "$H" in
    *'"ok":true'*) OK=1; break ;;
  esac
done
if [ "$OK" != 1 ]; then
  die "демон не ответил. Смотрите лог на колонке: cat /tmp/tinyasrd/tinyasrd.log (или /tmp/tinyasrd/test.log)"
fi
info "ГОТОВО! Демон работает: $H"
cat <<EOF

Дальше:
  1. В панели Джарвиса установите плагин «TinyASR»: каталог плагинов ->
     «От сообщества» -> $REPO (или загрузите jarvis-plugin.zip из релиза).
  2. В профиле назначьте движок «слух» = tinyasr-stt.
     ВНИМАНИЕ: плагин даёт только STT — для «мозга» и «голоса» выберите
     другие движки/плагины либо «none» (Джарвис будет молчать, ответы видны в панели).
  3. Режим памяти (постоянно/по требованию) переключается в настройках плагина.

EOF