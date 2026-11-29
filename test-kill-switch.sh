#!/bin/sh
# Tests del kill-switch (kill-switch.sh). Sin tocar launchctl ni Hermes: todo en DRY_RUN
# y con flag/log en un temporal. Rojo-verde del R1 (T2). Falla con exit !=0 al primer error.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
KS="$HERE/kill-switch.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export KILL_FLAG="$TMP/FLAG" KILL_LOG="$TMP/log" KILL_LABEL="test.fake.gateway"
export KILL_VPS=0   # por defecto los tests NO tocan el VPS; los del lado VPS lo activan a mano
fail() { echo "FAIL: $1"; exit 1; }

# 1) status sin flag
out=$(sh "$KS" status); echo "$out" | grep -q "flag: off" || fail "status sin flag deberia decir 'flag: off' ($out)"

# 2) on en DRY_RUN: no crea flag real, pero ordena bootout del label
out=$(KILL_DRY_RUN=1 sh "$KS" on)
echo "$out" | grep -q "DRY: launchctl bootout gui/.*/test.fake.gateway" || fail "on dry deberia ordenar bootout ($out)"
echo "$out" | grep -q "kill-switch ON" || fail "on deberia confirmar ON ($out)"
[ -f "$KILL_FLAG" ] && fail "on en DRY_RUN NO debe crear el flag real"

# 3) status con flag presente (lo creamos a mano)
: > "$KILL_FLAG"
out=$(sh "$KS" status); echo "$out" | grep -q "flag: ON" || fail "status con flag deberia decir 'flag: ON' ($out)"

# 4) off en DRY_RUN: ordena bootstrap de vuelta
out=$(KILL_DRY_RUN=1 sh "$KS" off)
echo "$out" | grep -q "DRY: launchctl bootstrap" || fail "off dry deberia ordenar bootstrap ($out)"
echo "$out" | grep -q "kill-switch OFF" || fail "off deberia confirmar OFF ($out)"

# 5) argumento invalido => exit 2
sh "$KS" patata >/dev/null 2>&1; [ "$?" -eq 2 ] || fail "argumento invalido deberia dar exit 2"

# 6) on en DRY_RUN con VPS activo: ordena PARAR el contenedor del VPS por ssh
out=$(KILL_DRY_RUN=1 KILL_VPS=1 KILL_SSH_HOST=test.host KILL_VPS_CONTAINER=fakehermes sh "$KS" on)
echo "$out" | grep -qE "DRY: ssh.*test.host.*docker stop fakehermes" || fail "on dry deberia ordenar parar el contenedor del VPS ($out)"

# 7) off en DRY_RUN con VPS activo: ordena ARRANCAR el contenedor del VPS por ssh
out=$(KILL_DRY_RUN=1 KILL_VPS=1 KILL_SSH_HOST=test.host KILL_VPS_CONTAINER=fakehermes sh "$KS" off)
echo "$out" | grep -qE "DRY: ssh.*test.host.*docker start fakehermes" || fail "off dry deberia ordenar arrancar el contenedor del VPS ($out)"

# 8) KILL_VPS=0 (por defecto) NO toca el VPS: 'on' no menciona docker/ssh/contenedor
out=$(KILL_DRY_RUN=1 KILL_VPS_CONTAINER=fakehermes sh "$KS" on)
echo "$out" | grep -qiE "docker|fakehermes" && fail "con KILL_VPS=0 no debe tocar el VPS ($out)" || true

# 9) KILL_VPS_CONTAINER con metacaracteres => rechazado (exit 2), sin tocar nada (anti-inyección)
KILL_VPS=1 KILL_VPS_CONTAINER='h; echo pwn' sh "$KS" on >/dev/null 2>&1; [ "$?" -eq 2 ] || fail "contenedor con metacaracteres deberia dar exit 2"

# 10) on/off en dry salen 0
KILL_DRY_RUN=1 sh "$KS" on  >/dev/null 2>&1; [ "$?" -eq 0 ] || fail "on dry deberia salir 0"
KILL_DRY_RUN=1 sh "$KS" off >/dev/null 2>&1; [ "$?" -eq 0 ] || fail "off dry deberia salir 0"

echo "OK — 10/10 kill-switch"
