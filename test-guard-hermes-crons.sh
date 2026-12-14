#!/bin/sh
# Tests de guard-hermes-crons.sh (13/12). Sin ssh, launchctl ni osascript reales: dobles por PATH
# y HOME temporal. Cubre: «no pude mirar» (SSH/launchctl caídos) != «parado», y que el texto que
# llega a osascript no se interpreta como AppleScript (inyección). Falla con exit !=0 al primer error.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
G="$HERE/guard-hermes-crons.sh"
TMP="$(mktemp -d)" || { echo "FAIL: mktemp -d"; exit 1; }
case "$TMP" in /tmp/*|/var/folders/*|/private/var/folders/*|/private/tmp/*) [ -d "$TMP" ] || { echo "FAIL: mktemp -d no dejó un directorio"; exit 1; } ;; *) echo "FAIL: mktemp -d devolvió una ruta no temporal: [$TMP]"; exit 1 ;; esac
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $1"; exit 1; }

mkdir -p "$TMP/bin" "$TMP/home/.hermes/hermes-agent/venv/bin"
cat > "$TMP/bin/ssh" <<'EOF'
#!/bin/sh
for a; do cmd="$a"; done
echo "$cmd" >> "$FAKE_SSH_LOG"
[ "${FAKE_SSH_DOWN:-0}" = 1 ] && exit 255
# FAKE_SSH_FAIL_2A: la 2ª consulta del contenedor (tras el stop) pierde el SSH (255).
case "$cmd" in
  "docker ps -q") exit 0 ;;
  *"docker ps --format"*)
    n=$(grep -c "docker ps --format" "$FAKE_SSH_LOG")
    [ "${FAKE_SSH_FAIL_2A:-0}" = 1 ] && [ "$n" -ge 2 ] && exit 255
    [ "${FAKE_HERMES_UP:-0}" = 1 ] && exit 0; exit 1 ;;
  *) exit 0 ;;
esac
EOF
cat > "$TMP/bin/launchctl" <<'EOF'
#!/bin/sh
case "$1" in
  list) [ "${FAKE_LCTL_FAIL:-0}" = 1 ] && exit 1; echo "PID Status Label"
        [ "${FAKE_GW_UP:-0}" = 1 ] && [ ! -e "$FAKE_GW_CORTADO" ] && printf -- '-\t0\tai.hermes.gateway\n'; exit 0 ;;
  bootout) [ "${FAKE_BOOTOUT_FAIL:-0}" = 1 ] && exit 5
           [ "${FAKE_GW_STUCK:-0}" = 1 ] || : > "$FAKE_GW_CORTADO"; exit 0 ;;
  *) exit 0 ;;
esac
EOF
# osascript falso: un argumento por línea, separados por una marca, para poder inspeccionarlos.
cat > "$TMP/bin/osascript" <<'EOF'
#!/bin/sh
for a; do printf '%s\n' "$a"; done >> "$FAKE_OSA_LOG"
echo "--FIN--" >> "$FAKE_OSA_LOG"
exit 0
EOF
cat > "$TMP/home/.hermes/hermes-agent/venv/bin/python" <<'EOF'
#!/bin/sh
printf '%s\n' "${FAKE_CRON_LIST:-}"
exit "${FAKE_CRON_RC:-0}"
EOF
chmod +x "$TMP/bin/"* "$TMP/home/.hermes/hermes-agent/venv/bin/python"

export HOME="$TMP/home" PATH="$TMP/bin:$PATH"
export FAKE_SSH_LOG="$TMP/ssh.log" FAKE_OSA_LOG="$TMP/osa.log"
LOG="$HOME/.hermes/cron-guard.log"
export FAKE_GW_CORTADO="$TMP/gw-cortado"
limpia() { : > "$LOG"; : > "$FAKE_OSA_LOG"; : > "$FAKE_SSH_LOG"; rm -f "$FAKE_GW_CORTADO"; }

# 1) KILL puesto, VPS accesible y hermes parado => rc 0, sin aviso
: > "$HOME/.hermes/KILL_SWITCH"; limpia
sh "$G"; rc=$?
[ "$rc" -eq 0 ] || fail "kill + VPS parado deberia salir 0 (rc=$rc)"
[ -s "$FAKE_OSA_LOG" ] && fail "kill + todo parado no deberia notificar ($(cat "$FAKE_OSA_LOG"))"

# 2) KILL puesto y SSH caído => «no pude mirar»: rc!=0, log y aviso (no silencio, no «parado»)
limpia
FAKE_SSH_DOWN=1 sh "$G"; rc=$?
[ "$rc" -ne 0 ] || fail "SSH caido deberia salir !=0 (no es 'parado')"
grep -qi "no pude" "$LOG" || fail "SSH caido deberia dejar 'no pude comprobar' en el log ($(cat "$LOG"))"
[ -s "$FAKE_OSA_LOG" ] || fail "SSH caido deberia avisar por notificacion"

# 3) KILL puesto y launchctl list falla => tampoco es «gateway abajo (correcto)»
limpia
FAKE_LCTL_FAIL=1 sh "$G"; rc=$?
[ "$rc" -ne 0 ] || fail "launchctl caido deberia salir !=0"
grep -q "correcto" "$LOG" && fail "launchctl caido no puede registrarse como 'correcto' ($(cat "$LOG"))"

# 4) sin KILL, cron activo con nombre hostil: el nombre NO va dentro del script AppleScript
rm -f "$HOME/.hermes/KILL_SWITCH"; limpia
FAKE_CRON_LIST='[active] job1
  Name: x" & (do shell script "touch /tmp/pwn-guard") & "' sh "$G"
[ -s "$FAKE_OSA_LOG" ] || fail "cron activo deberia notificar"
# Los argumentos que siguen a -e son código AppleScript: ninguno puede contener el nombre.
awk 'p{print} {p=($0=="-e")}' "$FAKE_OSA_LOG" | grep -q "do shell script" \
  && fail "el texto del cron llega como codigo AppleScript (inyeccion): $(cat "$FAKE_OSA_LOG")"
grep -q "do shell script" "$FAKE_OSA_LOG" || fail "el nombre deberia llegar como dato (argv) a osascript"

# 5) sin KILL, 0 activos => OK y rc 0
limpia
FAKE_CRON_LIST='[paused] job1' sh "$G"; rc=$?
[ "$rc" -eq 0 ] || fail "0 activos deberia salir 0"
grep -q "OK — 0 crons activos" "$LOG" || fail "0 activos deberia registrarse OK ($(cat "$LOG"))"

# --- careo infra r1 (13/12) ---
# 6) (nº2) KILL puesto, hermes del VPS arriba; se para, pero la 2ª consulta pierde el SSH:
#    NO es «se volvió a cortar (verificado)»: rc!=0 y aviso de «no pude».
: > "$HOME/.hermes/KILL_SWITCH"; limpia
FAKE_HERMES_UP=1 FAKE_SSH_FAIL_2A=1 sh "$G"; rc=$?
[ "$rc" -ne 0 ] || fail "SSH perdido al verificar el re-corte deberia salir !=0"
grep -q "verificado" "$LOG" && fail "sin poder consultar no se puede anunciar un re-corte verificado ($(cat "$LOG"))"
grep -qi "no pude" "$LOG" || fail "deberia dejar 'no pude' en el log ($(cat "$LOG"))"
# 6b) la 1ª consulta del contenedor (tras un docker ps -q correcto) pierde el SSH: tampoco es «parado»
limpia
cat > "$TMP/bin/ssh2" <<'EOF'
#!/bin/sh
for a; do cmd="$a"; done
case "$cmd" in "docker ps -q") exit 0 ;; *) exit 255 ;; esac
EOF
chmod +x "$TMP/bin/ssh2"; cp "$TMP/bin/ssh" "$TMP/ssh.bak"; cp "$TMP/bin/ssh2" "$TMP/bin/ssh"
sh "$G"; rc=$?
cp "$TMP/ssh.bak" "$TMP/bin/ssh"
[ "$rc" -ne 0 ] || fail "la consulta del contenedor con SSH 255 deberia salir !=0"
# 7) (nº8) KILL puesto, gateway del Mac reaparecido y bootout FALLA: no es «se volvió a cortar»
limpia
FAKE_GW_UP=1 FAKE_BOOTOUT_FAIL=1 sh "$G"; rc=$?
[ "$rc" -ne 0 ] || fail "bootout fallido deberia salir !=0"
grep -q "se volvio a cortar" "$LOG" && fail "bootout fallido no puede registrarse como 'se volvio a cortar' ($(cat "$LOG"))"
[ -s "$FAKE_OSA_LOG" ] || fail "bootout fallido deberia avisar"
# 7a) re-corte que SÍ funciona (bootout ok y ya no está en la lista) => «se volvio a cortar», rc 0
limpia
FAKE_GW_UP=1 sh "$G"; rc=$?
[ "$rc" -eq 0 ] || fail "re-corte verificado del gateway deberia salir 0 (rc=$rc, $(cat "$LOG"))"
grep -q "se volvio a cortar" "$LOG" || fail "re-corte verificado deberia registrarse ($(cat "$LOG"))"
# 7b) bootout que dice ok pero el gateway sigue cargado: no es un re-corte
limpia
FAKE_GW_UP=1 FAKE_GW_STUCK=1 sh "$G"; rc=$?
[ "$rc" -ne 0 ] || fail "gateway aún cargado tras bootout deberia salir !=0"
grep -q "se volvio a cortar" "$LOG" && fail "gateway aún cargado no puede registrarse como cortado ($(cat "$LOG"))"
# 8) (nº8) sin KILL: `cron list` falla con salida de error no vacía => no es «0 crons activos»
rm -f "$HOME/.hermes/KILL_SWITCH"; limpia
FAKE_CRON_RC=1 FAKE_CRON_LIST='Error: gateway no responde' sh "$G"; rc=$?
[ "$rc" -ne 0 ] || fail "cron list con rc!=0 deberia salir !=0"
grep -q "OK — 0 crons activos" "$LOG" && fail "cron list fallido no puede dar 'OK — 0 crons' ($(cat "$LOG"))"
[ -s "$FAKE_OSA_LOG" ] || fail "cron list fallido deberia avisar"
# 8b) salida vacía => aviso y rc!=0 (no se pudo comprobar)
limpia
FAKE_CRON_LIST='' sh "$G"; rc=$?
[ "$rc" -ne 0 ] || fail "cron list vacío deberia salir !=0"
[ -s "$FAKE_OSA_LOG" ] || fail "cron list vacío deberia avisar"

# --- R8 (14/12): ámbito del kill ---
# 9) (careo r3, alto) KILL solo del Mac (KILL_VPS=0 on → flag «ambito=mac»): el guard NO toca el VPS
#    aunque Hermes del VPS esté arriba (no hay registro con el que restaurarlo después).
printf 'ambito=mac\n' > "$HOME/.hermes/KILL_SWITCH"; limpia
FAKE_HERMES_UP=1 sh "$G"; rc=$?
[ "$rc" -eq 0 ] || fail "kill solo-Mac con el gateway abajo deberia salir 0 (rc=$rc, $(cat "$LOG"))"
grep -q "docker stop" "$FAKE_SSH_LOG" && fail "kill solo-Mac NO debe parar Hermes del VPS ($(cat "$FAKE_SSH_LOG"))"
grep -qi "solo del Mac" "$LOG" || fail "kill solo-Mac deberia dejarlo dicho en el log ($(cat "$LOG"))"
# 9b) ámbito Mac+VPS: sí re-corta el VPS
printf 'ambito=mac+vps\n' > "$HOME/.hermes/KILL_SWITCH"; limpia
FAKE_HERMES_UP=1 sh "$G" >/dev/null 2>&1
grep -q "docker stop hermes" "$FAKE_SSH_LOG" || fail "kill Mac+VPS deberia re-cortar Hermes del VPS ($(cat "$FAKE_SSH_LOG"))"
# 9c) flag antiguo (vacío) o ilegible: cuenta como Mac+VPS (fail-closed)
for contenido in "" "basura"; do
  printf '%s' "$contenido" > "$HOME/.hermes/KILL_SWITCH"; limpia
  FAKE_HERMES_UP=1 sh "$G" >/dev/null 2>&1
  grep -q "docker stop hermes" "$FAKE_SSH_LOG" || fail "flag [$contenido] deberia contar como Mac+VPS ($(cat "$FAKE_SSH_LOG"))"
done
rm -f "$HOME/.hermes/KILL_SWITCH"

echo "OK — 13/13 guard-hermes-crons"
