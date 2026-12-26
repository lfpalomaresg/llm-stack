#!/bin/sh
# Tests del kill-switch (kill-switch.sh). Sin tocar launchctl, ssh, docker ni systemctl reales:
# todo con DOBLES con estado en un temporal (launchctl y ssh falsos que recuerdan qué está cargado,
# activo o habilitado). Rojo-verde del R1 (T2) y del careo infra r1 (13/12). Falla con exit !=0
# al primer error. KS_BAJO_PRUEBA permite pasar la suite contra otra copia del script.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
KS="${KS_BAJO_PRUEBA:-$HERE/kill-switch.sh}"
TMP="$(mktemp -d)" || { echo "FAIL: mktemp -d"; exit 1; }
case "$TMP" in /tmp/*|/var/folders/*|/private/var/folders/*|/private/tmp/*) [ -d "$TMP" ] || { echo "FAIL: mktemp -d no dejó un directorio"; exit 1; } ;; *) echo "FAIL: mktemp -d devolvió una ruta no temporal: [$TMP]"; exit 1 ;; esac
trap 'chmod -R u+w "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT
export KILL_FLAG="$TMP/FLAG" KILL_LOG="$TMP/log" KILL_LABEL="test.fake.gateway"
export KILL_VPS=0   # por defecto los tests NO tocan el VPS; los del lado VPS lo activan a mano
fail() { echo "FAIL: $1"; [ "${SEGUIR_TRAS_FALLO:-0}" = 1 ] && return 0; exit 1; }   # SEGUIR_TRAS_FALLO=1: lista todos los rojos
N=0; ok() { N=$((N+1)); }

# --- dobles con estado ---
# Mac: $M/loaded/<label> = cargado; $M/disabled/<label> = deshabilitado; $M/listfail, $M/pdfail.
M="$TMP/mac"; mkdir -p "$M/loaded" "$M/disabled"
cat > "$TMP/fake-lctl" <<'EOF'
#!/bin/sh
M="$FAKE_MAC"; echo "$*" >> "$M/log"
case "$1" in
  list) [ -e "$M/listfail" ] && exit 1
        printf 'PID\tStatus\tLabel\n'; for f in "$M"/loaded/*; do [ -e "$f" ] && printf -- '-\t0\t%s\n' "${f##*/}"; done; exit 0 ;;
  print-disabled) [ -e "$M/pdfail" ] && exit 1
        echo "disabled services = {"; for f in "$M"/disabled/*; do [ -e "$f" ] && printf '\t"%s" => disabled\n' "${f##*/}"; done; echo "}"; exit 0 ;;
  bootout) [ -n "${KILL_VPS_STATE:-}" ] && cp "$KILL_VPS_STATE" "$M/reg-en-bootout" 2>/dev/null
           rm -f "$M/loaded/${2##*/}"; exit 0 ;;
  disable) [ -e "$M/disablefail" ] && exit 1; : > "$M/disabled/${2##*/}"; exit 0 ;;
  enable)  rm -f "$M/disabled/${2##*/}"; exit 0 ;;
  bootstrap) l="${3##*/}"; l="${l%.plist}"; [ -e "$M/disabled/$l" ] && exit 5; : > "$M/loaded/$l"; exit 0 ;;
esac
exit 0
EOF
# VPS: $V/hermes = contenedor arriba; $V/flag; $V/active/<u>; $V/enabled/<u>; $V/down (SSH 255);
# $V/failon = subcadenas de comando que devuelven 255; $V/stuck/<u> = no para; $V/nostart/<u>.
# $V/list-basura = list-units devuelve una línea con un estado desconocido.
# $V/mono/<timer> = monotónico (OnBootSec+OnUnitActiveSec): al arrancarlo se queda en «elapsed», sin próxima
# ejecución, hasta que su .service arranca; $V/norearme/<timer> = ni así. Los demás quedan en «waiting».
# Las instancias de plantilla (alma-labor@x.service) en marcha son $V/active/<u> (oneshot: activating).
V="$TMP/vps"; mkdir -p "$V/active" "$V/enabled" "$V/stuck" "$V/nostart"
cat > "$TMP/fake-ssh" <<'EOF'
#!/bin/sh
V="$FAKE_VPS"
for a; do cmd="$a"; done
echo "$cmd" >> "$V/log"
[ -e "$V/down" ] && exit 255
if [ -f "$V/failon" ]; then
  while IFS= read -r p; do [ -n "$p" ] && case "$cmd" in *"$p"*) exit 255 ;; esac; done < "$V/failon"
fi
# $V/failprimero: subcadena que falla (255) SOLO la primera vez (p. ej. solo en la captura previa).
if [ -f "$V/failprimero" ] && [ ! -e "$V/failprimero.usado" ]; then
  p="$(cat "$V/failprimero")"; case "$cmd" in *"$p"*) : > "$V/failprimero.usado"; exit 255 ;; esac
fi
case "$cmd" in
  "docker ps -q") exit 0 ;;
  *"docker ps --format"*) [ -e "$V/hermes" ] && exit 0; exit 1 ;;
  "docker stop "*) [ -e "$V/stuck/hermes" ] || rm -f "$V/hermes"; exit 0 ;;
  "docker start "*) : > "$V/hermes"; exit 0 ;;
  "systemctl show -p SubState --value "*) set -- $cmd
    if [ ! -e "$V/active/$6" ]; then echo dead; elif [ -e "$V/elapsed/$6" ]; then echo elapsed; else echo waiting; fi; exit 0 ;;
  "systemctl is-active "*) set -- $cmd; [ -e "$V/active/$3" ] && echo active || echo inactive; exit 0 ;;
  "systemctl is-enabled "*) set -- $cmd
    if [ -e "$V/enabled/$3" ]; then echo enabled; elif [ -e "$V/enabled-rt/$3" ]; then echo enabled-runtime; else echo disabled; fi; exit 0 ;;
  "systemctl list-units "*)
    pat="${cmd#*\'}"; pat="${pat%\'*}"
    for f in "$V/active/"$pat; do [ -e "$f" ] && echo "${f##*/} loaded activating start Alma - labor de Hermes"; done
    echo "alma-labor@vieja.service loaded inactive dead Alma - labor de Hermes"
    echo "alma-labor@rota.service loaded failed failed Alma - labor de Hermes"
    [ -e "$V/list-basura" ] && echo "Welcome to the server"
    exit 0 ;;
  "sudo -n systemctl "*)
    set -f; set -- $cmd; set +f; verbo="$4"; shift 4; rt=""
    [ "${1:-}" = "--runtime" ] && { rt=1; shift; }
    [ "${1:-}" = "--no-block" ] && shift
    mkdir -p "$V/enabled-rt" "$V/elapsed"
    for u; do case "$verbo$rt" in
      stop) u="${u#\'}"; u="${u%\'}"   # el shell remoto quita las comillas; systemctl expande el patrón
            for f in "$V/active/"$u; do [ -e "$f" ] && { [ -e "$V/stuck/${f##*/}" ] || rm -f "$f"; }; done ;;
      start) [ -e "$V/nostart/$u" ] && continue
             : > "$V/active/$u"
             [ -e "$V/mono/$u" ] && : > "$V/elapsed/$u"
             t="${u%.service}.timer"
             [ "$t" != "$u.timer" ] && [ ! -e "$V/norearme/$t" ] && rm -f "$V/elapsed/$t" ;;
      enable) : > "$V/enabled/$u" ;;
      enable1) : > "$V/enabled-rt/$u" ;;
      disable) [ -e "$V/stuck/$u" ] || rm -f "$V/enabled/$u" ;;
      disable1) [ -e "$V/stuck/$u" ] || rm -f "$V/enabled-rt/$u" ;;
    esac; done; exit 0 ;;
  *"mkdir -p"*"touch "*) : > "$V/flag"; exit 0 ;;
  "sudo -n rm -f "*) rm -f "$V/flag"; exit 0 ;;
  "test -f "*|"test -e "*) [ -e "$V/flag" ] && exit 0; exit 1 ;;
esac
exit 0
EOF
chmod +x "$TMP/fake-lctl" "$TMP/fake-ssh"
export KILL_VPS_STATE="$TMP/estado" FAKE_MAC="$M" FAKE_VPS="$V" KILL_LOCK="$TMP/lock" KILL_LOCK_ESPERA=2
export KILL_LAUNCHCTL="$TMP/fake-lctl" KILL_SSH_CMD="$TMP/fake-ssh"
GW=test.fake.gateway
# Estado de partida típico: gateway cargado y habilitado; hermes arriba; alma-relevo y
# mia-soho-sync activos y habilitados (con mia-soho-sync.service en marcha); puente instalado
# pero apagado y deshabilitado (decisión del operador).
reset_estado() {
  chmod -R u+rwx "$TMP" 2>/dev/null
  rm -rf "$M" "$V"; mkdir -p "$M/loaded" "$M/disabled" "$V/active" "$V/enabled" "$V/enabled-rt" "$V/stuck" "$V/nostart"
  : > "$M/log"; : > "$V/log"; rm -f "$KILL_VPS_STATE" "$KILL_FLAG"
  : > "$M/loaded/$GW"; : > "$V/hermes"
  for u in alma-relevo.timer mia-soho-sync.timer; do : > "$V/active/$u"; : > "$V/enabled/$u"; done
  : > "$V/active/mia-soho-sync.service"
}
reg_completo() {  # registro válido con el estado de partida típico
  printf 'gateway cargado habilitado\ncontenedor corriendo\ntimer alma-relevo.timer activo habilitado\ntimer mia-soho-sync.timer activo habilitado\ntimer puente.timer inactivo deshabilitado\nfin\n' > "$KILL_VPS_STATE"
}
reset_estado

# ===================== DRY_RUN =====================
# 1) status sin flag
rm -f "$KILL_FLAG"
out=$(sh "$KS" status); echo "$out" | grep -q "flag: off" || fail "status sin flag deberia decir 'flag: off' ($out)"; ok
# 2) on en DRY_RUN: no crea flag real, pero ordena bootout del label
out=$(KILL_DRY_RUN=1 sh "$KS" on)
echo "$out" | grep -q "DRY: .*bootout gui/.*/test.fake.gateway" || fail "on dry deberia ordenar bootout ($out)"
echo "$out" | grep -q "kill-switch ON" || fail "on deberia confirmar ON ($out)"
[ -f "$KILL_FLAG" ] && fail "on en DRY_RUN NO debe crear el flag real"; ok
[ -f "$KILL_VPS_STATE" ] && fail "on en DRY_RUN NO debe escribir el registro"; ok
# 3) status con flag presente (lo creamos a mano)
: > "$KILL_FLAG"
out=$(sh "$KS" status); echo "$out" | grep -q "flag: ON" || fail "status con flag deberia decir 'flag: ON' ($out)"; ok
# 4) off en DRY_RUN con registro (gateway cargado y habilitado): ordena enable + bootstrap
reg_completo
out=$(KILL_DRY_RUN=1 sh "$KS" off)
echo "$out" | grep -q "DRY: .*enable gui/.*/test.fake.gateway" || fail "off dry deberia ordenar enable ($out)"
echo "$out" | grep -q "DRY: .*bootstrap" || fail "off dry deberia ordenar bootstrap ($out)"
echo "$out" | grep -q "kill-switch OFF" || fail "off deberia confirmar OFF ($out)"; ok
# 4b) (nº4) off sin registro: NO arranca el gateway (podía estar apagado a propósito) y avisa
rm -f "$KILL_VPS_STATE"
out=$(KILL_DRY_RUN=1 sh "$KS" off 2>&1)
echo "$out" | grep -qE "bootstrap|enable gui" && fail "off sin registro NO debe arrancar el gateway ($out)"
echo "$out" | grep -q "sin registro" || fail "off sin registro deberia avisar ($out)"; ok
# 5) argumento invalido => exit 2
sh "$KS" patata >/dev/null 2>&1; [ "$?" -eq 2 ] || fail "argumento invalido deberia dar exit 2"; ok
# 6) on en DRY_RUN con VPS activo: ordena PARAR el contenedor del VPS por ssh
out=$(KILL_DRY_RUN=1 KILL_VPS=1 KILL_SSH_HOST=test.host KILL_VPS_CONTAINER=fakehermes sh "$KS" on)
echo "$out" | grep -qE "DRY: .*test.host.*docker stop fakehermes" || fail "on dry deberia ordenar parar el contenedor del VPS ($out)"; ok
# 7) off en DRY_RUN con VPS y registro (contenedor corriendo): ordena ARRANCAR el contenedor
reg_completo
out=$(KILL_DRY_RUN=1 KILL_VPS=1 KILL_SSH_HOST=test.host KILL_VPS_CONTAINER=fakehermes sh "$KS" off)
echo "$out" | grep -qE "DRY: .*test.host.*docker start fakehermes" || fail "off dry deberia ordenar arrancar el contenedor del VPS ($out)"; ok
# 7b) (nº4) registro con contenedor parado: off NO lo arranca
sed 's/^contenedor corriendo/contenedor parado/' "$KILL_VPS_STATE" > "$TMP/r" && mv "$TMP/r" "$KILL_VPS_STATE"
out=$(KILL_DRY_RUN=1 KILL_VPS=1 sh "$KS" off)
echo "$out" | grep -q "docker start" && fail "off no debe arrancar un contenedor que estaba parado ($out)"; ok
rm -f "$KILL_VPS_STATE"
# 8) KILL_VPS=0 (por defecto) NO toca el VPS: 'on' no menciona docker/ssh/contenedor
out=$(KILL_DRY_RUN=1 KILL_VPS_CONTAINER=fakehermes sh "$KS" on)
echo "$out" | grep -qiE "docker|fakehermes" && fail "con KILL_VPS=0 no debe tocar el VPS ($out)" || ok
# 9) KILL_VPS_CONTAINER con metacaracteres => rechazado (exit 2), sin tocar nada (anti-inyección)
KILL_VPS=1 KILL_VPS_CONTAINER='h; echo pwn' sh "$KS" on >/dev/null 2>&1; [ "$?" -eq 2 ] || fail "contenedor con metacaracteres deberia dar exit 2"; ok
# 10) on/off en dry salen 0
KILL_DRY_RUN=1 sh "$KS" on  >/dev/null 2>&1; [ "$?" -eq 0 ] || fail "on dry deberia salir 0"
KILL_DRY_RUN=1 sh "$KS" off >/dev/null 2>&1; [ "$?" -eq 0 ] || fail "off dry deberia salir 0"; ok
# 10b) la simulación no deja rastro en el log: un «ON — corte solicitado» de un ensayo parecía un corte real (23/12)
printf 'previo\n' > "$KILL_LOG"
KILL_DRY_RUN=1 KILL_VPS=1 sh "$KS" on >/dev/null 2>&1; KILL_DRY_RUN=1 KILL_VPS=1 sh "$KS" off >/dev/null 2>&1
[ "$(cat "$KILL_LOG")" = "previo" ] || fail "on/off en DRY_RUN NO deben escribir en el log ($(cat "$KILL_LOG"))"; ok
# 15) on DRY con VPS: deshabilita y para los timers Y sus .service, deja el flag del VPS; también mia-voz (decisión 19/12)
out=$(KILL_DRY_RUN=1 KILL_VPS=1 sh "$KS" on)
for t in alma-relevo.timer mia-soho-sync.timer puente.timer; do
  echo "$out" | grep -qE "DRY: .*sudo -n systemctl stop .*$t" || fail "on dry deberia parar $t ($out)"
  echo "$out" | grep -qE "DRY: .*sudo -n systemctl disable .*$t" || fail "on dry deberia deshabilitar $t ($out)"
  echo "$out" | grep -qE "DRY: .*sudo -n systemctl stop .*${t%.timer}.service" || fail "on dry deberia parar ${t%.timer}.service ($out)"
done
echo "$out" | grep -qE "DRY: .*/var/lib/alma/KILL" || fail "on dry deberia dejar el flag del VPS ($out)"
echo "$out" | grep -q "systemctl stop .*mia-voz\.service" || fail "on deberia parar mia-voz.service (decisión del operador 19/12) ($out)"; ok
# 16) off DRY con VPS: habilita SOLO lo que estaba habilitado, arranca SOLO lo activo, quita el flag
reg_completo
out=$(KILL_DRY_RUN=1 KILL_VPS=1 sh "$KS" off)
echo "$out" | grep -q "systemctl start alma-relevo.timer mia-soho-sync.timer$" || fail "off dry deberia arrancar solo los activos ($out)"
echo "$out" | grep -q "systemctl enable alma-relevo.timer mia-soho-sync.timer$" || fail "off dry deberia habilitar solo los habilitados ($out)"
echo "$out" | grep -q "puente.timer" && fail "off no debe tocar puente.timer, que estaba apagado ($out)"
echo "$out" | grep -qE "DRY: .*rm -f /var/lib/alma/KILL" || fail "off dry deberia quitar el flag del VPS ($out)"; ok
# 16b) off sin registro: NO arranca ningún timer y avisa
rm -f "$KILL_VPS_STATE"
out=$(KILL_DRY_RUN=1 KILL_VPS=1 sh "$KS" off 2>&1)
echo "$out" | grep -qE "systemctl (start|enable)|docker start" && fail "off sin registro NO debe arrancar nada ($out)"
echo "$out" | grep -q "sin registro" || fail "off sin registro deberia avisar ($out)"; ok
# 16c) (17/12) Mía proactiva manda pushes: el kill-switch de serie también la corta
grep -q '^VPS_TIMERS=.*alma-proactiva\.timer' "$KS" || fail "alma-proactiva.timer deberia estar en los timers de serie"; ok
# 16d) (17/12) Hermes ritmo: las labores avisan por Telegram; el kill-switch de serie también las corta
for t in alma-labor-vigilancia.timer alma-labor-cierre.timer alma-labor-semanal.timer aios-pull.timer; do
  grep -q "^VPS_TIMERS=.*$t" "$KS" || fail "$t deberia estar en los timers de serie"
done; ok
# 16e) (19/12) Mía del VPS habla con terceros: el freno de serie también para mia-voz.service
grep -q '^VPS_TIMERS=.*mia-voz\.service' "$KS" || fail "mia-voz.service deberia estar en las unidades de serie"
reset_estado; : > "$V/active/mia-voz.service"; : > "$V/enabled/mia-voz.service"
out=$(KILL_VPS=1 sh "$KS" on 2>&1); rc=$?
[ "$rc" -eq 0 ] || fail "on con mia-voz deberia salir 0 (rc=$rc, $out)"
echo "$out" | grep -q "VERIFICADO" || fail "on con mia-voz deberia confirmar VERIFICADO ($out)"
out=$(KILL_VPS=1 sh "$KS" status 2>&1)
echo "$out" | grep -q "mia-voz.service" || fail "status deberia mostrar mia-voz.service ($out)"
[ -e "$V/active/mia-voz.service" ] && fail "on deberia PARAR mia-voz.service ($out)"
[ -e "$V/enabled/mia-voz.service" ] && fail "on deberia DESHABILITAR mia-voz.service ($out)"
grep -qx "timer mia-voz.service activo habilitado" "$KILL_VPS_STATE" || fail "registro: mia-voz ($(cat "$KILL_VPS_STATE"))"
out=$(KILL_VPS=1 sh "$KS" off 2>&1); rc=$?
[ "$rc" -eq 0 ] || fail "off con mia-voz deberia salir 0 (rc=$rc, $out)"
[ -e "$V/active/mia-voz.service" ] && [ -e "$V/enabled/mia-voz.service" ] || fail "off deberia volver a arrancar y habilitar mia-voz.service ($out)"; ok
# 16f) (19/12) registro de un on ANTERIOR al cambio (sin línea de mia-voz): off NO la arranca y lo dice
reset_estado; reg_completo; : > "$V/flag"; : > "$KILL_FLAG"
out=$(KILL_VPS=1 sh "$KS" off 2>&1); rc=$?
[ -e "$V/active/mia-voz.service" ] && fail "off con registro viejo NO debe arrancar mia-voz.service ($out)"
echo "$out" | grep -q "sin estado previo.*mia-voz.service" || fail "off con registro viejo deberia nombrar mia-voz.service ($out)"
echo "$out" | grep -q "unidades de KILL_VPS_TIMERS" || fail "el aviso deberia hablar de unidades, no de timers ($out)"
[ "$rc" -ne 0 ] || fail "off con unidades sin estado previo no puede salir 0 ($out)"; ok
# 16g) (19/12) un .service de la lista que sigue habilitado tras on => PARCIAL llamándolo unidad
reset_estado; : > "$V/active/mia-voz.service"; : > "$V/enabled/mia-voz.service"; printf 'systemctl disable\n' > "$V/failon"
out=$(KILL_VPS=1 sh "$KS" on 2>&1); rc=$?; rm -f "$V/failon"
[ "$rc" -ne 0 ] || fail "on con disable fallando no puede salir 0 ($out)"
echo "$out" | grep -q "la unidad mia-voz.service SIGUE habilitada" || fail "on deberia nombrar la unidad mia-voz.service ($out)"; ok
# 17) timers configurables; vacio = no se tocan; nombre con metacaracteres => exit 2
out=$(KILL_DRY_RUN=1 KILL_VPS=1 KILL_VPS_TIMERS="otro.timer" sh "$KS" on)
echo "$out" | grep -q "otro.timer" || fail "KILL_VPS_TIMERS deberia mandar ($out)"
echo "$out" | grep -q "puente.timer" && fail "con KILL_VPS_TIMERS propio no deberia tocar los de serie ($out)"
out=$(KILL_DRY_RUN=1 KILL_VPS=1 KILL_VPS_TIMERS="" sh "$KS" on)
echo "$out" | grep -q "systemctl" && fail "KILL_VPS_TIMERS vacio no deberia tocar systemctl ($out)"
KILL_VPS=1 KILL_VPS_TIMERS='a.timer;reboot' KILL_DRY_RUN=1 sh "$KS" on >/dev/null 2>&1; [ "$?" -eq 2 ] || fail "timer con metacaracteres deberia dar exit 2"
KILL_VPS=1 KILL_VPS_FLAG='/x;y' KILL_DRY_RUN=1 sh "$KS" on >/dev/null 2>&1; [ "$?" -eq 2 ] || fail "flag del VPS con metacaracteres deberia dar exit 2"; ok

# ===================== REAL (contra los dobles con estado) =====================
# 11) on con el directorio del flag inexistente: lo crea y confirma
reset_estado
out=$(KILL_FLAG="$TMP/nuevo/sub/FLAG" sh "$KS" on 2>&1); rc=$?
[ -f "$TMP/nuevo/sub/FLAG" ] || fail "on deberia crear el directorio del flag y el flag ($out)"
[ "$rc" -eq 0 ] || fail "on con flag creado y gateway abajo deberia salir 0 (rc=$rc, $out)"; ok
# 12) on sin poder crear el flag (directorio de solo lectura) => rc!=0 y mensaje claro
reset_estado; mkdir -p "$TMP/ro"; chmod 500 "$TMP/ro"
out=$(KILL_FLAG="$TMP/ro/x/FLAG" sh "$KS" on 2>&1); rc=$?
chmod 700 "$TMP/ro"
[ "$rc" -ne 0 ] || fail "on sin poder crear el flag deberia salir !=0 ($out)"
echo "$out" | grep -qi "flag" || fail "on sin flag deberia decir que el flag no se creo ($out)"
echo "$out" | grep -q "PARCIAL" || fail "on sin flag deberia avisar PARCIAL ($out)"; ok
# 13) status con launchctl que falla => rc!=0 (estado indeterminado)
reset_estado
sh "$KS" status >/dev/null 2>&1; [ "$?" -eq 0 ] || fail "status determinado (dobles ok, sin VPS) deberia salir 0"
: > "$M/listfail"; sh "$KS" status >/dev/null 2>&1; [ "$?" -ne 0 ] || fail "status con launchctl caido deberia salir !=0"; rm -f "$M/listfail"; ok
# 14) status con VPS inaccesible => rc!=0 y lo dice
: > "$V/down"; out=$(KILL_VPS=1 sh "$KS" status 2>&1); rc=$?; rm -f "$V/down"
[ "$rc" -ne 0 ] || fail "status con VPS inaccesible deberia salir !=0 ($out)"
echo "$out" | grep -q "INACCESIBLE" || fail "status con VPS inaccesible deberia decirlo ($out)"; ok

# 18) ciclo completo on/off: on VERIFICADO deja todo parado, deshabilitado y con flags; registra
#     el estado previo; un 2º on no lo pisa; off lo restaura EXACTO (puente sigue apagado).
reset_estado
out=$(KILL_VPS=1 sh "$KS" on 2>&1); rc=$?
[ "$rc" -eq 0 ] || fail "on completo deberia salir 0 (rc=$rc, $out)"
echo "$out" | grep -q "VERIFICADO" || fail "on completo deberia confirmar VERIFICADO ($out)"
[ -e "$M/loaded/$GW" ] && fail "on deberia descargar el gateway"
[ -e "$V/hermes" ] && fail "on deberia parar el contenedor"
for u in alma-relevo.timer mia-soho-sync.timer mia-soho-sync.service; do [ -e "$V/active/$u" ] && fail "on deberia parar $u"; done
for u in alma-relevo.timer mia-soho-sync.timer; do [ -e "$V/enabled/$u" ] && fail "on deberia DESHABILITAR $u (no volver tras reinicio)"; done
[ -e "$V/flag" ] || fail "on deberia dejar el flag del VPS"; ok
grep -qx "gateway cargado habilitado" "$KILL_VPS_STATE" || fail "registro: gateway ($(cat "$KILL_VPS_STATE"))"
grep -qx "contenedor corriendo" "$KILL_VPS_STATE" || fail "registro: contenedor ($(cat "$KILL_VPS_STATE"))"
grep -qx "timer mia-soho-sync.timer activo habilitado" "$KILL_VPS_STATE" || fail "registro: timer activo ($(cat "$KILL_VPS_STATE"))"
grep -qx "timer puente.timer inactivo deshabilitado" "$KILL_VPS_STATE" || fail "registro: timer apagado ($(cat "$KILL_VPS_STATE"))"
grep -qx "fin" "$KILL_VPS_STATE" || fail "registro sin fin ($(cat "$KILL_VPS_STATE"))"; ok
cp "$KILL_VPS_STATE" "$TMP/reg1"
KILL_VPS=1 sh "$KS" on >/dev/null 2>&1
cmp -s "$KILL_VPS_STATE" "$TMP/reg1" || fail "un on repetido no debe pisar el registro ($(cat "$KILL_VPS_STATE"))"; ok
out=$(KILL_VPS=1 sh "$KS" off 2>&1); rc=$?
[ "$rc" -eq 0 ] || fail "off completo deberia salir 0 (rc=$rc, $out)"
[ -e "$M/loaded/$GW" ] && [ ! -e "$M/disabled/$GW" ] || fail "off deberia volver a cargar y habilitar el gateway"
[ -e "$V/hermes" ] || fail "off deberia arrancar el contenedor que estaba arriba"
for u in alma-relevo.timer mia-soho-sync.timer; do
  [ -e "$V/active/$u" ] && [ -e "$V/enabled/$u" ] || fail "off deberia dejar $u activo y habilitado"
done
[ -e "$V/active/puente.timer" ] || [ -e "$V/enabled/puente.timer" ] && fail "off NO debe encender ni habilitar puente.timer"
[ -e "$V/flag" ] && fail "off deberia quitar el flag del VPS"
[ -e "$KILL_FLAG" ] && fail "off deberia quitar el flag local"
[ -f "$KILL_VPS_STATE" ] && fail "off verificado deberia cerrar el ciclo borrando el registro"; ok

# 19) (nº4) gateway y contenedor APAGADOS antes del on: tras on/off siguen apagados (y rc 0)
reset_estado; rm -f "$M/loaded/$GW" "$V/hermes"; : > "$M/disabled/$GW"
KILL_VPS=1 sh "$KS" on >/dev/null 2>&1
out=$(KILL_VPS=1 sh "$KS" off 2>&1); rc=$?
[ -e "$M/loaded/$GW" ] && fail "off no debe cargar un gateway que estaba descargado ($out)"
[ -e "$M/disabled/$GW" ] || fail "off no debe habilitar un gateway que estaba deshabilitado ($out)"
[ -e "$V/hermes" ] && fail "off no debe arrancar un contenedor que estaba parado ($out)"
[ "$rc" -eq 0 ] || fail "off que restaura exactamente lo anterior deberia salir 0 (rc=$rc, $out)"; ok
# 19a) gateway cargado pero deshabilitado antes del on: off lo vuelve a cargar y lo deja deshabilitado
reset_estado; : > "$M/disabled/$GW"
KILL_VPS=1 sh "$KS" on >/dev/null 2>&1
out=$(KILL_VPS=1 sh "$KS" off 2>&1); rc=$?
[ -e "$M/loaded/$GW" ] || fail "off deberia volver a cargar el gateway ($out)"
[ -e "$M/disabled/$GW" ] || fail "off deberia dejarlo deshabilitado como estaba ($out)"
[ "$rc" -eq 0 ] || fail "off exacto con gateway cargado+deshabilitado deberia salir 0 (rc=$rc, $out)"; ok
# 19b) (nº4) off sin ciclo previo (sin registro): no enciende nada, quita los flags y sale !=0
reset_estado; rm -f "$M/loaded/$GW" "$V/hermes"; : > "$KILL_FLAG"; : > "$V/flag"
out=$(KILL_VPS=1 sh "$KS" off 2>&1); rc=$?
[ -e "$M/loaded/$GW" ] && fail "off sin registro no debe cargar el gateway ($out)"
[ -e "$V/hermes" ] && fail "off sin registro no debe arrancar el contenedor ($out)"
[ -e "$KILL_FLAG" ] || [ -e "$V/flag" ] && fail "off sin registro deberia quitar los flags ($out)"
[ "$rc" -ne 0 ] || fail "off sin registro no puede salir 0 ($out)"; ok

# 20) (nº2) «no pude consultar» != «parado»: SSH 255 en las consultas de systemctl o de docker
for patron in "systemctl is-active" "systemctl is-enabled" "docker ps --format" "test -e"; do
  reset_estado; rm -f "$KILL_VPS_STATE"
  # el estado ya quedaría parado: solo falla la CONSULTA
  rm -f "$V/hermes" "$V/active/"* "$V/enabled/"*; : > "$V/flag"
  printf '%s\n' "$patron" > "$V/failon"
  out=$(KILL_VPS=1 sh "$KS" on 2>&1); rc=$?
  rm -f "$V/failon"
  [ "$rc" -ne 0 ] || fail "on con '$patron' fallando (255) no puede salir 0 ($out)"
  echo "$out" | grep -q "VERIFICADO" && fail "on con '$patron' fallando no puede decir VERIFICADO ($out)"
done; ok
reset_estado; printf 'systemctl is-active\n' > "$V/failon"
out=$(KILL_VPS=1 sh "$KS" status 2>&1); rc=$?; rm -f "$V/failon"
[ "$rc" -ne 0 ] || fail "status con consultas fallidas deberia salir !=0 ($out)"
echo "$out" | grep -q "no pude consultar" || fail "status deberia decir 'no pude consultar' ($out)"; ok

# 21) (nº3) un .service que sigue en marcha tras parar el timer => PARCIAL nombrándolo
reset_estado; : > "$V/stuck/mia-soho-sync.service"
out=$(KILL_VPS=1 sh "$KS" on 2>&1); rc=$?
[ "$rc" -eq 1 ] || fail "on con el .service vivo deberia salir 1 (rc=$rc, $out)"
echo "$out" | grep -q "mia-soho-sync.service" || fail "on deberia nombrar el .service vivo ($out)"; ok
# 21b) (nº3) un timer que sigue habilitado (disable falla) => PARCIAL
reset_estado; printf 'systemctl disable\n' > "$V/failon"
out=$(KILL_VPS=1 sh "$KS" on 2>&1); rc=$?; rm -f "$V/failon"
[ "$rc" -eq 1 ] || fail "on con un timer aún habilitado deberia salir 1 (rc=$rc, $out)"
echo "$out" | grep -q "SIGUE habilitad" || fail "on deberia decir que el timer sigue habilitado ($out)"; ok

# 22) (nº5) off solo arranca unidades de KILL_VPS_TIMERS: una unidad ajena del registro se ignora
reset_estado; KILL_VPS=1 sh "$KS" on >/dev/null 2>&1
sed 's/^fin$//' "$KILL_VPS_STATE" > "$TMP/r"; printf 'timer evil.service activo habilitado\nfin\n' >> "$TMP/r"; mv "$TMP/r" "$KILL_VPS_STATE"
: > "$V/log"; out=$(KILL_VPS=1 sh "$KS" off 2>&1); rc=$?
grep -q "evil.service" "$V/log" && fail "off NO debe arrancar una unidad ajena a KILL_VPS_TIMERS ($(cat "$V/log"))"
echo "$out" | grep -q "evil.service" || fail "off deberia avisar de la unidad ajena ($out)"
[ "$rc" -ne 0 ] || fail "off con registro manipulado no deberia salir 0 ($out)"; ok
# 22b) lista blanca vacía: off no arranca ningún timer aunque el registro los nombre
reset_estado; reg_completo; : > "$V/log"
KILL_VPS=1 KILL_VPS_TIMERS="" sh "$KS" off >/dev/null 2>&1
grep -q "systemctl start\|systemctl enable" "$V/log" && fail "con KILL_VPS_TIMERS vacío off no debe arrancar timers ($(cat "$V/log"))"; ok

# 23) (nº6) si falla la captura del estado previo, el registro queda INVÁLIDO: off no arranca nada
reset_estado; printf 'systemctl is-enabled\n' > "$V/failon"
KILL_VPS=1 sh "$KS" on >/dev/null 2>&1; rm -f "$V/failon"
grep -q "^invalido" "$KILL_VPS_STATE" || fail "captura fallida deberia marcar el registro inválido ($(cat "$KILL_VPS_STATE"))"
cp "$KILL_VPS_STATE" "$TMP/reg-inv"
KILL_VPS=1 sh "$KS" on >/dev/null 2>&1
cmp -s "$KILL_VPS_STATE" "$TMP/reg-inv" || fail "un 2º on no debe pisar el registro (aunque sea inválido)"
: > "$V/log"; : > "$M/log"; out=$(KILL_VPS=1 sh "$KS" off 2>&1); rc=$?
grep -qE "systemctl (start|enable)|docker start" "$V/log" && fail "off con registro inválido NO debe arrancar nada en el VPS ($(cat "$V/log"))"
grep -qE "bootstrap|^enable" "$M/log" && fail "off con registro inválido NO debe arrancar el gateway ($(cat "$M/log"))"
echo "$out" | grep -q "INVÁLIDO" || fail "off con registro inválido deberia avisar ($out)"
[ "$rc" -ne 0 ] || fail "off con registro inválido no puede salir 0"; ok
# 23b) VPS inaccesible durante la captura => registro inválido
reset_estado; : > "$V/down"; KILL_VPS=1 sh "$KS" on >/dev/null 2>&1; rm -f "$V/down"
grep -q "^invalido" "$KILL_VPS_STATE" || fail "VPS caído en la captura deberia marcar el registro inválido ($(cat "$KILL_VPS_STATE" 2>/dev/null))"; ok
# 23c) launchctl print-disabled falla en la captura => registro inválido
reset_estado; : > "$M/pdfail"; sh "$KS" on >/dev/null 2>&1; rm -f "$M/pdfail"
grep -q "^invalido" "$KILL_VPS_STATE" || fail "print-disabled caído deberia marcar el registro inválido ($(cat "$KILL_VPS_STATE" 2>/dev/null))"; ok
# 23d) registro incompleto (sin 'fin') => inválido
reset_estado; reg_completo; sed '/^fin$/d' "$KILL_VPS_STATE" > "$TMP/r"; mv "$TMP/r" "$KILL_VPS_STATE"
: > "$M/log"; out=$(KILL_VPS=1 sh "$KS" off 2>&1)
grep -q "bootstrap" "$M/log" && fail "off con registro incompleto no debe arrancar el gateway ($out)"; ok

# 24) (nº7) off que no puede borrar el flag local => rc!=0 y sin VERIFICADO
reset_estado; KILL_VPS=1 KILL_FLAG="$TMP/flagro/FLAG" sh "$KS" on >/dev/null 2>&1
chmod 500 "$TMP/flagro"
out=$(KILL_VPS=1 KILL_FLAG="$TMP/flagro/FLAG" sh "$KS" off 2>&1); rc=$?
chmod 700 "$TMP/flagro"
[ "$rc" -ne 0 ] || fail "off sin poder borrar el flag local no puede salir 0 ($out)"
echo "$out" | grep -q "VERIFICADO" && fail "off sin borrar el flag no puede decir VERIFICADO ($out)"
echo "$out" | grep -qi "flag" || fail "off deberia decir que no pudo borrar el flag ($out)"; ok

# 25) off con un timer que no arranca => PARCIAL nombrándolo; VPS caído => PARCIAL
reset_estado; KILL_VPS=1 sh "$KS" on >/dev/null 2>&1; : > "$V/nostart/mia-soho-sync.timer"
out=$(KILL_VPS=1 sh "$KS" off 2>&1); rc=$?
[ "$rc" -eq 1 ] || fail "off con un timer sin arrancar deberia salir 1 (rc=$rc, $out)"
echo "$out" | grep -q "mia-soho-sync.timer" || fail "off deberia nombrar el timer que no arranco ($out)"
[ -f "$KILL_VPS_STATE" ] || fail "off PARCIAL debe conservar el registro para reintentar"; ok
rm -f "$V/nostart/mia-soho-sync.timer"
out=$(KILL_VPS=1 sh "$KS" off 2>&1); rc=$?
[ "$rc" -eq 0 ] || fail "reintento de off con todo ya bien deberia salir 0 (rc=$rc, $out)"; ok
reset_estado; KILL_VPS=1 sh "$KS" on >/dev/null 2>&1; : > "$V/down"
out=$(KILL_VPS=1 sh "$KS" off 2>&1); rc=$?; rm -f "$V/down"
[ "$rc" -ne 0 ] || fail "off con VPS caído no puede salir 0 ($out)"; ok

# ===================== careo infra r2 =====================
# 26) (nº6) captura previa inválida (la consulta falla SOLO en la captura): on corta, pero NO dice
#     VERIFICADO ni «reversible» y sale !=0
reset_estado; printf 'systemctl is-enabled alma-relevo.timer' > "$V/failprimero"
out=$(KILL_VPS=1 sh "$KS" on 2>&1); rc=$?
grep -q "^invalido" "$KILL_VPS_STATE" || fail "la captura fallida deberia dejar el registro inválido ($(cat "$KILL_VPS_STATE"))"
[ -e "$V/hermes" ] && fail "con captura inválida on deberia cortar igualmente"
[ "$rc" -ne 0 ] || fail "on con captura inválida no puede salir 0 ($out)"
echo "$out" | grep -qE "VERIFICADO|reversible" && fail "on con captura inválida no puede decir VERIFICADO/reversible ($out)"; ok
# 26b) registro previo inválido conservado: un 2º on con todo cortado tampoco es VERIFICADO
out=$(KILL_VPS=1 sh "$KS" on 2>&1); rc=$?
[ "$rc" -ne 0 ] || fail "on con registro inválido conservado no puede salir 0 ($out)"; ok
# 27) (nº6) el estado del gateway se registra ANTES de cortarlo
reset_estado; rm -f "$M/reg-en-bootout"
KILL_VPS=1 sh "$KS" on >/dev/null 2>&1
grep -qx "gateway cargado habilitado" "$M/reg-en-bootout" 2>/dev/null \
  || fail "al hacer bootout el registro ya deberia tener el gateway ($(cat "$M/reg-en-bootout" 2>/dev/null))"; ok
# 28) (nº7) sin acceso al directorio del flag no se puede confirmar que no está: off rc!=0, sin «restaurado»
reset_estado; KILL_VPS=1 KILL_FLAG="$TMP/flagdir/FLAG" sh "$KS" on >/dev/null 2>&1
chmod 000 "$TMP/flagdir"
out=$(KILL_VPS=1 KILL_FLAG="$TMP/flagdir/FLAG" sh "$KS" off 2>&1); rc=$?
chmod 700 "$TMP/flagdir"
[ -e "$TMP/flagdir/FLAG" ] || fail "el flag deberia seguir ahí (no se pudo borrar)"
[ "$rc" -ne 0 ] || fail "off sin acceso al directorio del flag no puede salir 0 ($out)"
echo "$out" | grep -qE "VERIFICADO|restaurado y" && fail "off sin confirmar el flag no puede anunciar restauración ($out)"; ok
# 29) (alto 1) off solo-Mac tras un on Mac+VPS: restaura el Mac, conserva el registro del VPS y avisa
reset_estado; KILL_VPS=1 sh "$KS" on >/dev/null 2>&1
out=$(KILL_VPS=0 sh "$KS" off 2>&1); rc=$?
[ "$rc" -ne 0 ] || fail "off con KILL_VPS=0 tras cortar el VPS no puede salir 0 ($out)"
[ -f "$KILL_VPS_STATE" ] || fail "off con KILL_VPS=0 no debe borrar el registro compartido"
grep -q "^timer mia-soho-sync.timer activo habilitado" "$KILL_VPS_STATE" || fail "deben conservarse las líneas del VPS ($(cat "$KILL_VPS_STATE"))"
[ -e "$M/loaded/$GW" ] || fail "off con KILL_VPS=0 deberia restaurar el gateway del Mac"
echo "$out" | grep -q "VPS sigue cortado" || fail "deberia avisar de que el VPS sigue cortado ($out)"
out=$(KILL_VPS=1 sh "$KS" off 2>&1); rc=$?
[ "$rc" -eq 0 ] || fail "el off completo posterior deberia restaurar y salir 0 (rc=$rc, $out)"
[ -e "$V/hermes" ] && [ -e "$V/active/mia-soho-sync.timer" ] || fail "el off completo deberia restaurar el VPS"; ok
# 30) (alto 2) un disable fallido no se da por bueno: on (gateway) y off (cargado+deshabilitado)
reset_estado; : > "$M/disablefail"
out=$(sh "$KS" on 2>&1); rc=$?; rm -f "$M/disablefail"
[ "$rc" -ne 0 ] || fail "on con disable del gateway fallido no puede salir 0 ($out)"; ok
reset_estado; : > "$M/disabled/$GW"; sh "$KS" on >/dev/null 2>&1
: > "$M/disablefail"; out=$(sh "$KS" off 2>&1); rc=$?; rm -f "$M/disablefail"
[ -e "$M/disabled/$GW" ] && fail "precondición: el disable final deberia haber fallado"
[ "$rc" -ne 0 ] || fail "off que deja habilitado un gateway que estaba deshabilitado no puede salir 0 ($out)"; ok
# 31) (medio) enabled-runtime: se registra aparte, on lo retira y off lo restaura con --runtime
reset_estado; rm -f "$V/enabled/alma-relevo.timer"; : > "$V/enabled-rt/alma-relevo.timer"
out=$(KILL_VPS=1 sh "$KS" on 2>&1); rc=$?
grep -qx "timer alma-relevo.timer activo habilitado-runtime" "$KILL_VPS_STATE" || fail "registro de enabled-runtime ($(cat "$KILL_VPS_STATE"))"
[ -e "$V/enabled-rt/alma-relevo.timer" ] && fail "on deberia retirar también la habilitación runtime"
[ "$rc" -eq 0 ] || fail "on con enabled-runtime deberia verificar (rc=$rc, $out)"
out=$(KILL_VPS=1 sh "$KS" off 2>&1); rc=$?
[ -e "$V/enabled/alma-relevo.timer" ] && fail "off NO debe habilitar de forma persistente lo que era runtime"
[ -e "$V/enabled-rt/alma-relevo.timer" ] || fail "off deberia restaurar la habilitación runtime"
[ "$rc" -eq 0 ] || fail "off con runtime restaurado deberia salir 0 (rc=$rc, $out)"; ok

# ===================== R8 (14/12): pendientes del careo r3 =====================
# 32) (a) timers añadidos entre dos `on`: el 2º on registra su estado previo ANTES de cortarlos
#     y off los restaura (antes: cortados sin registro y off decía VERIFICADO).
reset_estado
KILL_VPS=1 KILL_VPS_TIMERS="alma-relevo.timer" sh "$KS" on >/dev/null 2>&1
grep -q "mia-soho-sync" "$KILL_VPS_STATE" && fail "precondición: el 1er on no debía registrar mia-soho-sync"
[ -e "$V/active/mia-soho-sync.timer" ] || fail "precondición: el 1er on no debía tocar mia-soho-sync"
out=$(KILL_VPS=1 sh "$KS" on 2>&1); rc=$?
[ "$rc" -eq 0 ] || fail "2º on con timers añadidos deberia verificar (rc=$rc, $out)"
grep -qx "timer mia-soho-sync.timer activo habilitado" "$KILL_VPS_STATE" || fail "2º on deberia registrar el timer añadido ($(cat "$KILL_VPS_STATE"))"
grep -qx "timer puente.timer inactivo deshabilitado" "$KILL_VPS_STATE" || fail "2º on deberia registrar puente.timer ($(cat "$KILL_VPS_STATE"))"
grep -qx "timer alma-relevo.timer activo habilitado" "$KILL_VPS_STATE" || fail "2º on debe conservar lo ya registrado ($(cat "$KILL_VPS_STATE"))"
[ "$(tail -n 1 "$KILL_VPS_STATE")" = "fin" ] || fail "el registro completado debe acabar en fin ($(cat "$KILL_VPS_STATE"))"
[ "$(grep -c '^fin$' "$KILL_VPS_STATE")" = 1 ] || fail "el registro completado debe tener un solo fin ($(cat "$KILL_VPS_STATE"))"
[ -e "$V/active/mia-soho-sync.timer" ] && fail "2º on deberia cortar el timer añadido"
out=$(KILL_VPS=1 sh "$KS" off 2>&1); rc=$?
[ "$rc" -eq 0 ] || fail "off tras ampliar los timers deberia restaurar y salir 0 (rc=$rc, $out)"
[ -e "$V/active/mia-soho-sync.timer" ] && [ -e "$V/enabled/mia-soho-sync.timer" ] || fail "off deberia restaurar el timer añadido"
[ -e "$V/active/puente.timer" ] && fail "off no debe encender puente.timer"; ok
# 32b) off con un timer de la lista que NO está en el registro: no lo arranca, lo nombra y sale !=0
reset_estado; KILL_VPS=1 sh "$KS" on >/dev/null 2>&1
grep -v "^timer mia-soho-sync.timer" "$KILL_VPS_STATE" > "$TMP/r"; mv "$TMP/r" "$KILL_VPS_STATE"
out=$(KILL_VPS=1 sh "$KS" off 2>&1); rc=$?
[ "$rc" -ne 0 ] || fail "off con un timer sin registrar no puede salir 0 ($out)"
echo "$out" | grep -q "mia-soho-sync.timer" || fail "off deberia nombrar el timer sin registrar ($out)"
[ -e "$V/active/mia-soho-sync.timer" ] && fail "off no debe arrancar un timer sin registro"
[ -e "$V/active/alma-relevo.timer" ] || fail "off deberia restaurar igualmente lo registrado"; ok
# 32c) 2º on cuya captura de lo añadido falla: registro INVÁLIDO (off no arranca nada)
reset_estado; KILL_VPS=1 KILL_VPS_TIMERS="alma-relevo.timer" sh "$KS" on >/dev/null 2>&1
printf 'systemctl is-enabled mia-soho-sync.timer\n' > "$V/failon"
out=$(KILL_VPS=1 sh "$KS" on 2>&1); rc=$?; rm -f "$V/failon"
[ "$rc" -ne 0 ] || fail "2º on con captura fallida no puede salir 0 ($out)"
grep -q "^invalido" "$KILL_VPS_STATE" || fail "captura fallida al completar deberia invalidar el registro ($(cat "$KILL_VPS_STATE"))"; ok
# 32d) on solo-Mac y después on con VPS: se registran contenedor y timers; off los restaura
reset_estado; KILL_VPS=0 sh "$KS" on >/dev/null 2>&1
out=$(KILL_VPS=1 sh "$KS" on 2>&1); rc=$?
[ "$rc" -eq 0 ] || fail "on con VPS tras un on solo-Mac deberia verificar (rc=$rc, $out)"
grep -qx "contenedor corriendo" "$KILL_VPS_STATE" || fail "deberia registrar el contenedor ($(cat "$KILL_VPS_STATE"))"
out=$(KILL_VPS=1 sh "$KS" off 2>&1); rc=$?
[ "$rc" -eq 0 ] || fail "off tras on solo-Mac + on VPS deberia salir 0 (rc=$rc, $out)"
[ -e "$V/hermes" ] && [ -e "$V/active/alma-relevo.timer" ] || fail "off deberia restaurar contenedor y timers"; ok

# 33) (b) KILL_VPS=0 on: el flag local dice «solo Mac» (el guard no debe tocar el VPS); un on con
#     VPS lo amplía y un on solo-Mac posterior NO lo rebaja.
reset_estado; KILL_VPS=0 sh "$KS" on >/dev/null 2>&1
[ "$(cat "$KILL_FLAG")" = "ambito=mac" ] || fail "on solo-Mac deberia marcar el flag como ambito=mac ($(cat "$KILL_FLAG"))"
KILL_VPS=1 sh "$KS" on >/dev/null 2>&1
[ "$(cat "$KILL_FLAG")" = "ambito=mac+vps" ] || fail "on con VPS deberia marcar ambito=mac+vps ($(cat "$KILL_FLAG"))"
KILL_VPS=0 sh "$KS" on >/dev/null 2>&1
[ "$(cat "$KILL_FLAG")" = "ambito=mac+vps" ] || fail "un on solo-Mac no debe rebajar el ámbito ($(cat "$KILL_FLAG"))"; ok
# 33b) ciclo solo-Mac cerrado con un off normal (con VPS): restaura el Mac, NO toca contenedor ni timers, rc 0
reset_estado; KILL_VPS=0 sh "$KS" on >/dev/null 2>&1; : > "$V/log"
out=$(KILL_VPS=1 sh "$KS" off 2>&1); rc=$?
[ "$rc" -eq 0 ] || fail "off de un ciclo solo-Mac deberia salir 0 (rc=$rc, $out)"
[ -e "$M/loaded/$GW" ] || fail "off deberia restaurar el gateway"
grep -qE "docker (start|stop)|systemctl (start|stop|enable|disable)" "$V/log" && fail "off de un ciclo solo-Mac no debe tocar el VPS ($(cat "$V/log"))"
[ -f "$KILL_VPS_STATE" ] && fail "off verificado deberia cerrar el ciclo"; ok

# 34) (c) off que no puede borrar el registro: NO anuncia éxito (el próximo on reutilizaría una
#     captura vieja) y lo dice.
reset_estado; mkdir -p "$TMP/regdir"
KILL_VPS=1 KILL_VPS_STATE="$TMP/regdir/estado" sh "$KS" on >/dev/null 2>&1
chmod 500 "$TMP/regdir"
out=$(KILL_VPS=1 KILL_VPS_STATE="$TMP/regdir/estado" sh "$KS" off 2>&1); rc=$?
chmod 700 "$TMP/regdir"
[ -f "$TMP/regdir/estado" ] || fail "precondición: el registro debía seguir ahí"
[ "$rc" -ne 0 ] || fail "off sin poder borrar el registro no puede salir 0 ($out)"
echo "$out" | grep -q "VERIFICADO" && fail "off sin borrar el registro no puede decir VERIFICADO ($out)"
echo "$out" | grep -q "registro" || fail "off deberia decir que no pudo borrar el registro ($out)"; ok

# 35) la poda de Soho (mia-soho-poda.timer) queda FUERA del corte por defecto: la retención no se pausa
out=$(KILL_DRY_RUN=1 KILL_VPS=1 sh "$KS" on 2>&1)
echo "$out" | grep -q "mia-soho-poda" && fail "el kill-switch no debe parar la poda de Soho ($out)"; ok

# ===================== careo R8 r1 =====================
# 36) (nº1) on/off serializados: con el cerrojo en manos de un proceso VIVO, off no hace nada (rc!=0)
#     y on, tras esperar, corta igualmente (el freno manda) pero avisa PARCIAL; un cerrojo huérfano
#     (pid muerto) se recupera.
reset_estado; KILL_VPS=1 sh "$KS" on >/dev/null 2>&1
sleep 30 & VIVO=$!
mkdir -p "$KILL_LOCK"; echo "$VIVO" > "$KILL_LOCK/pid"
: > "$M/log"; out=$(KILL_VPS=1 sh "$KS" off 2>&1); rc=$?
[ "$rc" -ne 0 ] || fail "off con el cerrojo ocupado no puede salir 0 ($out)"
grep -qE "bootstrap|enable" "$M/log" && fail "off con el cerrojo ocupado no debe restaurar nada ($(cat "$M/log"))"
echo "$out" | grep -qi "en curso" || fail "off deberia decir que hay otra operación en curso ($out)"
[ -f "$KILL_VPS_STATE" ] || fail "off bloqueado no debe tocar el registro"
reset_estado
out=$(KILL_VPS=1 sh "$KS" on 2>&1); rc=$?
[ -e "$M/loaded/$GW" ] && fail "on con el cerrojo ocupado debe cortar igualmente ($out)"
[ "$rc" -ne 0 ] || fail "on sin cerrojo no puede salir 0 ($out)"
# (careo R8 r2, nº2) sin cerrojo NO se toca el registro compartido: se marca «corte sin captura»
[ -f "$KILL_VPS_STATE" ] && fail "on sin cerrojo no debe escribir el registro ($(cat "$KILL_VPS_STATE"))"
[ -e "$KILL_VPS_STATE.sin-captura" ] || fail "on sin cerrojo deberia dejar la marca de corte sin captura"
kill "$VIVO" 2>/dev/null; wait "$VIVO" 2>/dev/null
[ "$(cat "$KILL_LOCK/pid" 2>/dev/null)" = "$VIVO" ] || fail "on no debe robar un cerrojo vivo"
# con la marca de corte sin captura, off no da nada por restaurado aunque haya registro
reset_estado; reg_completo; : > "$KILL_VPS_STATE.sin-captura"
out=$(KILL_VPS=1 sh "$KS" off 2>&1); rc=$?
[ "$rc" -ne 0 ] || fail "off con la marca de corte sin captura no puede salir 0 ($out)"
echo "$out" | grep -q "sin-captura" || fail "off deberia nombrar la marca ($out)"
rm -f "$KILL_VPS_STATE.sin-captura"
reset_estado; KILL_VPS=1 sh "$KS" on >/dev/null 2>&1          # el pid del cerrojo ya está muerto
out=$(KILL_VPS=1 sh "$KS" off 2>&1); rc=$?
[ "$rc" -eq 0 ] || fail "con el cerrojo huérfano off deberia recuperarlo y salir 0 (rc=$rc, $out)"
[ -e "$KILL_LOCK" ] && fail "off deberia soltar el cerrojo al terminar"; ok
# 37) (nº2) el flag se escribe de forma atómica (temporal + mv): nunca se ve vacío a medias
reset_estado; : > "$M/log"
KILL_VPS=0 sh "$KS" on >/dev/null 2>&1
ls "$TMP" | grep -q "FLAG\.tmp" && fail "no debe quedar el temporal del flag"
[ "$(cat "$KILL_FLAG")" = "ambito=mac" ] || fail "flag solo-Mac ($(cat "$KILL_FLAG"))"
grep -q 'printf .*> "\$FLAG"' "$KS" && fail "el flag no debe escribirse truncando en sitio"; ok

# 38) (careo R8 r2, nº3) cerrojo sin pid o con pid basura (proceso muerto entre mkdir y pid): se recupera
for basura in "" "no-es-un-pid"; do
  reset_estado; KILL_VPS=1 sh "$KS" on >/dev/null 2>&1
  mkdir -p "$KILL_LOCK"; rm -f "$KILL_LOCK/pid"; [ -n "$basura" ] && echo "$basura" > "$KILL_LOCK/pid"
  out=$(KILL_LOCK_ESPERA=5 KILL_VPS=1 sh "$KS" off 2>&1); rc=$?
  [ "$rc" -eq 0 ] || fail "cerrojo con pid [$basura] deberia recuperarse (rc=$rc, $out)"
done; ok
# 39) (careo R8 r2, nº1) el ámbito Mac+VPS se publica DESPUÉS de registrar el VPS: en el momento de
#     consultar el contenedor el flag aún no dice mac+vps (el guard no cortaría antes de la captura).
reset_estado
cat > "$TMP/ssh-espia" <<EOF
#!/bin/sh
for a; do cmd="\$a"; done
case "\$cmd" in *"docker ps --format"*) cat "$KILL_FLAG" >> "$TMP/flag-en-captura" 2>/dev/null || echo NADA >> "$TMP/flag-en-captura" ;; esac
exec "$TMP/fake-ssh" "\$@"
EOF
chmod +x "$TMP/ssh-espia"; rm -f "$TMP/flag-en-captura"
KILL_VPS=1 KILL_SSH_CMD="$TMP/ssh-espia" sh "$KS" on >/dev/null 2>&1
[ "$(head -n 1 "$TMP/flag-en-captura")" != "ambito=mac+vps" ] || fail "durante la captura el flag ya decía mac+vps"
[ "$(cat "$KILL_FLAG")" = "ambito=mac+vps" ] || fail "al acabar el on el flag deberia decir mac+vps ($(cat "$KILL_FLAG"))"; ok

# 40) (careo R8 r3, nº1) ampliación capturada pero NO escrita (falla el mv del temporal): el
#     registro viejo (solo-Mac) no puede pasar por válido: marca .sin-captura y off no da éxito.
reset_estado; mkdir -p "$TMP/rd"; KILL_VPS=0 KILL_VPS_STATE="$TMP/rd/estado" sh "$KS" on >/dev/null 2>&1
mkdir -p "$TMP/rd/estado.tmp.bloq"
cat > "$TMP/mv-roto" <<'EOF'
#!/bin/sh
case "$*" in *estado.tmp.*) exit 1 ;; esac
exec /bin/mv "$@"
EOF
chmod +x "$TMP/mv-roto"; mkdir -p "$TMP/mvbin"; cp "$TMP/mv-roto" "$TMP/mvbin/mv"
out=$(PATH="$TMP/mvbin:$PATH" KILL_VPS=1 KILL_VPS_STATE="$TMP/rd/estado" sh "$KS" on 2>&1); rc=$?
[ "$rc" -ne 0 ] || fail "on con la ampliación sin escribir no puede salir 0 ($out)"
[ -e "$TMP/rd/estado.sin-captura" ] || fail "on con la ampliación sin escribir deberia dejar la marca .sin-captura"
out=$(KILL_VPS=1 KILL_VPS_STATE="$TMP/rd/estado" sh "$KS" off 2>&1); rc=$?
[ "$rc" -ne 0 ] || fail "off tras una ampliación sin registro no puede salir 0 ($out)"
[ -f "$TMP/rd/estado" ] || fail "off no debe borrar el registro en ese caso"; ok

# ===================== 22/12: labores = plantilla alma-labor@.service =====================
# Los timers alma-labor-<x>.timer disparan alma-labor@<x>.service (no alma-labor-<x>.service, que no existe).
labor() { : > "$V/active/alma-labor@$1.service"; }
# 41) una labor ya en marcha (también una lanzada a mano) se para con el on, y queda verificado
reset_estado; labor cierre; labor a-mano
out=$(KILL_VPS=1 sh "$KS" on 2>&1); rc=$?
[ -e "$V/active/alma-labor@cierre.service" ] && fail "on deberia parar la labor en marcha ($out)"
[ -e "$V/active/alma-labor@a-mano.service" ] && fail "on deberia parar toda instancia de alma-labor@ ($out)"
[ "$rc" -eq 0 ] || fail "on parando las labores deberia salir 0 (rc=$rc, $out)"
grep -qF "systemctl stop 'alma-labor@*.service'" "$V/log" || fail "el patrón debe llegar entrecomillado al VPS ($(cat "$V/log"))"
grep -qE "alma-labor-[a-z]+\.service" "$V/log" && fail "no debe usar unidades alma-labor-x.service, que no existen ($(cat "$V/log"))"
# las labores se paran DESPUÉS que sus timers (si no, un timer podría disparar otra entre medias)
lt=$(grep -n "systemctl stop .*alma-labor-cierre.timer" "$V/log" | head -n 1 | cut -d: -f1)
ls_=$(grep -nF "systemctl stop 'alma-labor@*.service'" "$V/log" | head -n 1 | cut -d: -f1)
[ -n "$lt" ] && [ -n "$ls_" ] && [ "$lt" -lt "$ls_" ] || fail "parar timers antes que las labores (timers=$lt labores=$ls_)"; ok
# 41b) off NO arranca las labores (un solo disparo, del timer)
: > "$V/log"; out=$(KILL_VPS=1 sh "$KS" off 2>&1); rc=$?
[ "$rc" -eq 0 ] || fail "off tras parar labores deberia salir 0 (rc=$rc, $out)"
grep -q "alma-labor@" "$V/log" && fail "off no debe tocar las instancias de labores ($(cat "$V/log"))"; ok
# 42) una labor que no para => PARCIAL nombrándola
reset_estado; labor semanal; : > "$V/stuck/alma-labor@semanal.service"
out=$(KILL_VPS=1 sh "$KS" on 2>&1); rc=$?
[ "$rc" -eq 1 ] || fail "on con una labor viva deberia salir 1 (rc=$rc, $out)"
echo "$out" | grep -qF "alma-labor@semanal.service" || fail "on deberia nombrar la labor viva ($out)"
echo "$out" | grep -q "VERIFICADO" && fail "on con una labor viva no puede decir VERIFICADO ($out)"
echo "$out" | grep -qE "alma-labor@(vieja|rota)" && fail "una instancia inactiva o fallida no cuenta como activa ($out)"; ok
# 43) «no pude listar» o salida irreconocible != «ninguna activa»
reset_estado; printf 'systemctl list-units\n' > "$V/failon"
out=$(KILL_VPS=1 sh "$KS" on 2>&1); rc=$?; rm -f "$V/failon"
[ "$rc" -ne 0 ] || fail "on sin poder listar las labores no puede salir 0 ($out)"
echo "$out" | grep -q "VERIFICADO" && fail "on sin poder listar las labores no puede decir VERIFICADO ($out)"; ok
reset_estado; : > "$V/list-basura"
out=$(KILL_VPS=1 sh "$KS" on 2>&1); rc=$?
[ "$rc" -ne 0 ] || fail "on con un listado irreconocible no puede salir 0 ($out)"; ok
# 44) status dice qué labores siguen en marcha, y si no puede consultarlo sale !=0
reset_estado; labor vigilancia
out=$(KILL_VPS=1 sh "$KS" status 2>&1); rc=$?
[ "$rc" -eq 0 ] || fail "status con consultas bien deberia salir 0 (rc=$rc, $out)"
echo "$out" | grep -F "alma-labor@*.service" | grep -qF "alma-labor@vigilancia.service" || fail "status deberia nombrar la labor en marcha ($out)"
rm -f "$V/active/alma-labor@vigilancia.service"
out=$(KILL_VPS=1 sh "$KS" status 2>&1)
echo "$out" | grep -F "alma-labor@*.service" | grep -q "ninguna activa" || fail "status sin labores deberia decir 'ninguna activa' ($out)"
printf 'systemctl list-units\n' > "$V/failon"
out=$(KILL_VPS=1 sh "$KS" status 2>&1); rc=$?; rm -f "$V/failon"
[ "$rc" -ne 0 ] || fail "status sin poder listar las labores deberia salir !=0 ($out)"
echo "$out" | grep -F "alma-labor@*.service" | grep -q "no pude consultar" || fail "status deberia decirlo ($out)"; ok
# 45) el patrón va a un shell remoto: valores raros se rechazan antes de tocar nada
for malo in "alma-labor@*.service;reboot" "a'b@*.service" '$(id)@*.service' "*" "*.service" "sshd@*.socket"; do
  reset_estado
  out=$(KILL_VPS=1 KILL_VPS_PLANTILLAS="$malo" sh "$KS" on 2>&1); rc=$?
  [ "$rc" -eq 2 ] || fail "KILL_VPS_PLANTILLAS=[$malo] deberia rechazarse (rc=$rc, $out)"
  [ -s "$V/log" ] && fail "con una plantilla inválida no debe ejecutar nada ($(cat "$V/log"))"
done; ok
# 45b) el simulacro enuncia la parada de las labores
out=$(KILL_DRY_RUN=1 KILL_VPS=1 sh "$KS" on 2>&1)
echo "$out" | grep -qF "systemctl stop 'alma-labor@*.service'" || fail "on dry deberia enunciar la parada de las labores ($out)"; ok

# ===================== 26/12: temporizadores monotónicos sin próxima ejecución =====================
# Con OnBootSec ya vencido y sin que su .service haya corrido, `systemctl start x.timer` deja el timer
# «active (elapsed)»: is-active dice que sí y no vuelve a disparar (el puente estuvo 4 días parado).
mono() { mkdir -p "$V/mono" "$V/norearme"; for u; do : > "$V/mono/$u"; done; }
# 46) off arranca UNA vez el .service de los que quedan elapsed, y solo el de esos
reset_estado; mono mia-soho-sync.timer; KILL_VPS=1 sh "$KS" on >/dev/null 2>&1; : > "$V/log"
out=$(KILL_VPS=1 sh "$KS" off 2>&1); rc=$?
[ "$rc" -eq 0 ] || fail "off que rearma el timer deberia salir 0 (rc=$rc, $out)"
[ -e "$V/elapsed/mia-soho-sync.timer" ] && fail "off deja mia-soho-sync.timer sin próxima ejecución ($out)"
[ "$(grep -c "systemctl start .*mia-soho-sync\.service" "$V/log")" = 1 ] || fail "off deberia arrancar mia-soho-sync.service una sola vez ($(cat "$V/log"))"
grep -q "systemctl start .*alma-relevo\.service" "$V/log" && fail "off no debe arrancar el .service de un timer en waiting"; ok
# 46b) si ni así se rearma: PARCIAL nombrándolo, y conserva el registro para reintentar
reset_estado; mono mia-soho-sync.timer; : > "$V/norearme/mia-soho-sync.timer"; KILL_VPS=1 sh "$KS" on >/dev/null 2>&1
out=$(KILL_REARME_ESPERA=1 KILL_VPS=1 sh "$KS" off 2>&1); rc=$?
[ "$rc" -eq 1 ] || fail "off con un timer sin rearmar deberia salir 1 (rc=$rc, $out)"
echo "$out" | grep -q "mia-soho-sync.timer.*próxima ejecución" || fail "off deberia nombrar el timer sin rearmar ($out)"
echo "$out" | grep -q "VERIFICADO" && fail "off con un timer sin rearmar no puede decir VERIFICADO ($out)"
[ -f "$KILL_VPS_STATE" ] || fail "off con un timer sin rearmar debe conservar el registro"; ok
# 46b2) (careo r1 y r2) una espera no numérica o desmesurada no deja a off en bucle: usa la de serie (10 s)
for raro in diez 99999999999999999999; do
  reset_estado; mono mia-soho-sync.timer; : > "$V/norearme/mia-soho-sync.timer"; KILL_VPS=1 sh "$KS" on >/dev/null 2>&1
  KILL_REARME_ESPERA=$raro KILL_VPS=1 sh "$KS" off >/dev/null 2>&1 & P=$!
  i=0; while kill -0 "$P" 2>/dev/null && [ "$i" -lt 30 ]; do i=$((i+1)); sleep 1; done
  kill -0 "$P" 2>/dev/null && { kill "$P"; fail "off con KILL_REARME_ESPERA=$raro se queda en bucle"; }; wait "$P"; rc=$?
  [ "$rc" -eq 1 ] || fail "off con KILL_REARME_ESPERA=$raro deberia acabar PARCIAL (rc=$rc)"
done; ok
# 46c) «no pude consultar» la próxima ejecución != «rearmado», y no arranca nada a ciegas
reset_estado; mono mia-soho-sync.timer; KILL_VPS=1 sh "$KS" on >/dev/null 2>&1; : > "$V/log"
printf 'systemctl show\n' > "$V/failon"; out=$(KILL_VPS=1 sh "$KS" off 2>&1); rc=$?; rm -f "$V/failon"
[ "$rc" -ne 0 ] || fail "off sin poder consultar la próxima ejecución no puede salir 0 ($out)"
grep -q "systemctl start .*\.service" "$V/log" && fail "off no debe arrancar servicios sin saber el estado del timer"; ok
# 46d) un timer de labor (plantilla) elapsed: off sigue sin arrancar labores; avisa y sale !=0
reset_estado; mono alma-labor-cierre.timer; for d in active enabled; do : > "$V/$d/alma-labor-cierre.timer"; done
KILL_VPS=1 sh "$KS" on >/dev/null 2>&1; : > "$V/log"
out=$(KILL_VPS=1 sh "$KS" off 2>&1); rc=$?
[ "$rc" -ne 0 ] || fail "off con una labor sin próxima ejecución no puede salir 0 ($out)"
echo "$out" | grep -q "alma-labor-cierre.timer.*próxima ejecución" || fail "off deberia nombrar el timer de la labor ($out)"
grep -qE "systemctl start .*alma-labor(@|-[a-z]+\.service)" "$V/log" && fail "off no debe arrancar labores ($(cat "$V/log"))"; ok

echo "OK — $N/$N kill-switch"
