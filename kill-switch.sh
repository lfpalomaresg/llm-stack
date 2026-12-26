#!/bin/sh
# kill-switch.sh — interruptor DURO de la superficie autónoma de Hermes (R1 cerebro, T2).
# A diferencia de guard-hermes-crons.sh (que solo AVISA), este CORTA y lo VERIFICA:
#   - Mac: baja el gateway por launchctl.
#   - VPS: para el contenedor `hermes` por SSH (el Hermes always-on vive ahí, no solo en el Mac),
#     para Y deshabilita los timers autónomos (alma-relevo, mia-soho-sync, puente, alma-proactiva, labores de Hermes, aios-pull: con el freno no llega código nuevo de main) con
#     `sudo -n systemctl` (así no vuelven tras un reinicio), para el .service que el timer ya
#     hubiera disparado, y deja un flag en el VPS (/var/lib/alma/KILL) que los propios servicios
#     consultan (soho-sync.sh y eco.sh salen sin hacer nada si existe) (13/12).
#     mia-voz.service SÍ se para y deshabilita (decisión del operador 19/12: el freno corta también lo que habla
#     con terceros); `off` la vuelve a arrancar si estaba activa. Su parte de agendar además ve el flag (drop-in 18/12).
#     Las labores de Hermes son una plantilla (alma-labor@.service, disparada por alma-labor-<x>.timer): tras
#     los timers se paran por patrón todas las instancias en marcha y se comprueba que no queda ninguna.
#     `off` no las arranca (un solo disparo por timer) (22/12).
#     Un timer monotónico (OnBootSec/OnUnitActiveSec) puede volver «active (elapsed)»: activo pero sin próxima
#     ejecución. `off` arranca entonces UNA vez su .service (eso lo rearma) y lo comprueba; si no, PARCIAL (26/12).
#     mia-soho-poda.timer NO se toca A PROPÓSITO (R8, 14/12): solo borra en local las copias de Soho
#     de más de 72 h (`soho-sync.sh --solo-poda`, nunca llama a rclone); la retención no se pausa.
# Disparo remoto (R8): kill-remoto.py (launchd, ntfy) ejecuta `kill-switch.sh on` ante «ALMA KILL ON»
#     desde el móvil. Solo enciende; `off` siempre en el Mac.
# Tras actuar, comprueba el ESTADO REAL y sale !=0 con mensaje honesto si el freno no quedó aplicado.
# «No pude consultar» (SSH caído, rc 255, docker/systemctl sin respuesta) NUNCA cuenta como
# «parado»: es un freno NO verificado (rc!=0) (careo infra r1, nº2).
# Best-effort en el orden: el corte LOCAL se hace ANTES del SSH, así un VPS caído no deja el Mac sin cortar.
# Reversible con `off`. Ver AI_OS/REFERENCES/cerebro-threat-model.md (T2) y [[feedback-hermes-actua-solo-pese-a-pausa]].
#
# REGISTRO (KILL_VPS_STATE): `on` anota, ANTES de cortar y una sola vez por ciclo, el estado previo:
#   gateway <cargado|descargado> <habilitado|deshabilitado>
#   contenedor <corriendo|parado>                         (solo con VPS)
#   timer <unidad> <activo|inactivo> <habilitado|deshabilitado>   (solo con VPS)
#   invalido <motivo>     ← si alguna consulta falló: el registro NO vale para restaurar
#   fin                   ← sin esta línea el registro está incompleto (= inválido)
# Un `on` repetido NO pisa un registro existente (se perdería qué había que restaurar); si trae
# unidades que el registro aún no tiene (KILL_VPS_TIMERS ampliado, o un `on` con VPS tras uno
# solo-Mac), las REGISTRA antes de cortarlas y las añade al registro (R8, 14/12). Si no puede,
# el registro queda inválido o sin ellas, y `off` lo dice (rc!=0) en vez de darlo por restaurado.
# FLAG LOCAL con ámbito (R8): `ambito=mac+vps` o `ambito=mac` (KILL_VPS=0). guard-hermes-crons.sh
# solo re-corta Hermes del VPS si el ámbito NO es `ambito=mac` (un flag vacío o antiguo cuenta como
# Mac+VPS). Un `on` solo-Mac nunca rebaja un ámbito más amplio ya puesto.
# `off` restaura EXACTAMENTE eso: arranca el gateway/contenedor solo si estaban arriba, habilita
# solo los timers que estaban habilitados y arranca solo los que estaban activos, y SOLO unidades
# que estén en KILL_VPS_TIMERS (lista blanca). Sin registro, o con registro inválido, `off` quita
# los flags pero NO arranca nada (no enciende lo que el operador tenía apagado) y sale !=0
# diciendo qué revisar a mano. Tras un `off` verificado el registro se borra.
#
# Uso:  kill-switch.sh [on|off|status]   KILL_DRY_RUN=1 simula sin tocar nada.
# Overrides (tests): KILL_LABEL, KILL_FLAG, KILL_LOG, KILL_VPS(0/1), KILL_SSH_HOST, KILL_VPS_CONTAINER, KILL_SSH_CMD,
#   KILL_LAUNCHCTL (doble de launchctl en los tests), KILL_VPS_TIMERS (lista separada por espacios;
#   vacía = no tocar timers ni, salvo que se den, las plantillas), KILL_VPS_PLANTILLAS (patrones
#   `nombre@*.service`; vacía = no tocar), KILL_VPS_FLAG (ruta absoluta del flag en el VPS), KILL_VPS_STATE
#   (registro del estado previo, ver arriba), KILL_REARME_ESPERA (segundos de espera al rearme de un timer).
# status sale !=0 si el estado es indeterminado (launchctl falla, VPS inaccesible, consulta fallida).
set -u
LABEL="${KILL_LABEL:-ai.hermes.gateway}"
PLIST="$HOME/Library/LaunchAgents/${LABEL}.plist"
FLAG="${KILL_FLAG:-$HOME/.hermes/KILL_SWITCH}"
LOG="${KILL_LOG:-$HOME/.hermes/kill-switch.log}"
DOM="gui/$(id -u)"
DRY="${KILL_DRY_RUN:-0}"
VPS="${KILL_VPS:-1}"
SSH_CMD="${KILL_SSH_CMD:-ssh}"
LCTL="${KILL_LAUNCHCTL:-launchctl}"
SSH_HOST="${KILL_SSH_HOST:-oracle-staging}"
VPS_CONTAINER="${KILL_VPS_CONTAINER:-hermes}"
VPS_TIMERS="${KILL_VPS_TIMERS-alma-relevo.timer mia-soho-sync.timer puente.timer alma-proactiva.timer alma-labor-vigilancia.timer alma-labor-cierre.timer alma-labor-semanal.timer aios-pull.timer mia-voz.service}"
VPS_PLANTILLAS="${KILL_VPS_PLANTILLAS-alma-labor@*.service}"
[ -z "$VPS_TIMERS" ] && [ -z "${KILL_VPS_PLANTILLAS+x}" ] && VPS_PLANTILLAS=""   # sin timers, sin systemctl
VPS_FLAG="${KILL_VPS_FLAG:-/var/lib/alma/KILL}"
VPS_STATE="${KILL_VPS_STATE:-$HOME/.hermes/kill-switch.vps-timers}"
LOCK="${KILL_LOCK:-$HOME/.hermes/kill-switch.lock}"
LOCK_ESPERA="${KILL_LOCK_ESPERA:-300}"
REARME_ESPERA="${KILL_REARME_ESPERA:-10}"
case "$REARME_ESPERA" in *[!0-9]*|????*) REARME_ESPERA=10 ;; esac   # solo 0-999: si no, `[ -ge ]` fallaría siempre (bucle)
# ConnectTimeout limita el establecer la conexión; ServerAlive* corta una conexión colgada (~10s).
SSH_OPTS="-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=2"
if [ "$VPS" = "1" ]; then AMBITO="Mac + VPS"; else AMBITO="Mac"; fi

ts() { date "+%Y-%m-%d %H:%M:%S"; }
# Cerrojo (careo R8 r1, nº1): on y off NO pueden solaparse (p. ej. una orden remota con un off
# manual): leer, ampliar, actuar, verificar y borrar el registro van bajo un mismo cerrojo (mkdir
# atómico + pid). Un cerrojo cuyo pid ya no vive se recupera. Sin cerrojo tras LOCK_ESPERA s:
# `off` no hace nada (rc 1); `on` corta IGUALMENTE (el freno manda) pero sale PARCIAL.
LOCK_MIO=0
coge_cerrojo() {
  [ "$DRY" = "1" ] && return 0
  mkdir -p "$(dirname "$LOCK")" 2>/dev/null
  n=0; vacio=0
  while :; do
    if mkdir "$LOCK" 2>/dev/null; then
      if ! echo $$ > "$LOCK/pid" 2>/dev/null; then rmdir "$LOCK" 2>/dev/null; return 1; fi
      LOCK_MIO=1
      trap 'suelta_cerrojo' EXIT; trap 'suelta_cerrojo; exit 130' INT; trap 'suelta_cerrojo; exit 143' TERM
      return 0
    fi
    otro="$(cat "$LOCK/pid" 2>/dev/null)"
    case "$otro" in
      ''|*[!0-9]*)
        # Sin pid (o basura): o se está creando ahora mismo (ventana mkdir→pid) o su dueño murió en
        # ella. Dos comprobaciones seguidas con 1 s de pausa = huérfano (careo R8 r2, nº3).
        vacio=$((vacio+1))
        if [ "$vacio" -ge 2 ]; then rm -f "$LOCK/pid" 2>/dev/null; rmdir "$LOCK" 2>/dev/null; vacio=0; continue; fi ;;
      *)
        vacio=0
        if ! kill -0 "$otro" 2>/dev/null; then
          rm -f "$LOCK/pid" 2>/dev/null; rmdir "$LOCK" 2>/dev/null; continue   # huérfano
        fi ;;
    esac
    [ "$n" -ge "$LOCK_ESPERA" ] && return 1
    n=$((n+1)); sleep 1
  done
}
suelta_cerrojo() {
  [ "$LOCK_MIO" = "1" ] || return 0
  [ "$(cat "$LOCK/pid" 2>/dev/null)" = "$$" ] && { rm -f "$LOCK/pid"; rmdir "$LOCK"; } 2>/dev/null
  LOCK_MIO=0
}
run() { if [ "$DRY" = "1" ]; then echo "DRY: $*"; else "$@"; fi; }
# La simulación no escribe en el log: «ON — corte solicitado» es la prueba de un corte real (23/12).
log() { [ "$DRY" = "1" ] && return 0; echo "$(ts) $*" >> "$LOG" 2>/dev/null || true; }
# launchctl list capturado UNA vez: un fallo de la consulta NO debe contar como "ausente".
LCTL_OUT=""; LCTL_OK=1
snapshot_lctl() { LCTL_OUT="$("$LCTL" list 2>/dev/null)"; LCTL_OK=$?; }
gateway_cargado() { printf '%s\n' "$LCTL_OUT" | awk -v l="$LABEL" '$NF==l{f=1} END{exit f?0:1}'; }
# ¿Gateway habilitado? (print-disabled; ausente = habilitado). Imprime habilitado|deshabilitado|?
gateway_habilitado() {
  pd="$("$LCTL" print-disabled "$DOM" 2>/dev/null)" || { echo "?"; return; }
  printf '%s\n' "$pd" | awk -F'"' -v l="$LABEL" '
    $2==l { f=1; if ($0 ~ /=>[[:space:]]*(disabled|true)/) print "deshabilitado"; else print "habilitado" }
    END { if (!f) print "habilitado" }'
}

# Rechaza valores con metacaracteres (van a un shell remoto): evita inyección por variable.
valida_unidad() { case "$1" in ''|*[!A-Za-z0-9._@-]*) return 1;; esac; return 0; }
# Solo `nombre@*.service`: el patrón viaja entre comillas simples al shell remoto y lo expande systemctl.
valida_plantilla() {
  case "$1" in *'@*.service') ;; *) return 1 ;; esac
  case "${1%'@*.service'}" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  return 0
}
valida_vps() {
  [ "$VPS" = "1" ] || return 0
  case "$SSH_HOST" in *[!A-Za-z0-9._-]*) echo "error: KILL_SSH_HOST inválido ($SSH_HOST)" >&2; exit 2;; esac
  case "$VPS_CONTAINER" in *[!A-Za-z0-9._-]*) echo "error: KILL_VPS_CONTAINER inválido ($VPS_CONTAINER)" >&2; exit 2;; esac
  for t in $VPS_TIMERS; do
    valida_unidad "$t" || { echo "error: KILL_VPS_TIMERS inválido ($t)" >&2; exit 2; }
  done
  case "$VPS_TIMERS" in *[!A-Za-z0-9._@\ -]*) echo "error: KILL_VPS_TIMERS inválido ($VPS_TIMERS)" >&2; exit 2;; esac
  set -f   # los patrones llevan `*`: sin expansión contra el directorio local
  for p in $VPS_PLANTILLAS; do
    valida_plantilla "$p" || { echo "error: KILL_VPS_PLANTILLAS inválido ($p)" >&2; exit 2; }
  done
  set +f
  case "$VPS_FLAG" in /*) ;; *) echo "error: KILL_VPS_FLAG debe ser absoluto ($VPS_FLAG)" >&2; exit 2;; esac
  case "$VPS_FLAG" in *[!A-Za-z0-9._/-]*|*/|*..*) echo "error: KILL_VPS_FLAG inválido ($VPS_FLAG)" >&2; exit 2;; esac
}
en_lista_blanca() { for w in $VPS_TIMERS; do [ "$w" = "$1" ] && return 0; done; return 1; }
# El .service que dispara un timer (convención systemd: mismo nombre). Vacío si no es .timer, o si el timer
# dispara una instancia de plantilla (alma-labor-x.timer → alma-labor@x.service): esas van por patrón, y
# `alma-labor-x.service` no existe (is-active diría «inactive» y daría por parada una labor en marcha).
servicio_de() {
  case "$1" in *.timer) ;; *) return 0 ;; esac
  set -f
  for p in $VPS_PLANTILLAS; do case "$1" in "${p%'@*.service'}"-*) set +f; return 0 ;; esac; done
  set +f
  echo "${1%.timer}.service"
}

# Flag LOCAL: crea el directorio y comprueba el resultado. Sin flag, guard-hermes-crons no
# re-corta lo que reaparezca: un fallo aquí es un freno incompleto (rc!=0), nunca silencio.
FLAG_FAIL=0
pon_flag() {   # $1 = 1 para publicar el ámbito Mac+VPS (solo tras registrar el VPS), 0 = solo Mac
  if [ "${1:-0}" = "1" ]; then amb="ambito=mac+vps"
  elif [ -f "$FLAG" ] && [ "$(cat "$FLAG" 2>/dev/null)" != "ambito=mac" ]; then amb=""   # no rebajar el ámbito
  else amb="ambito=mac"; fi
  if [ "$DRY" = "1" ]; then echo "DRY: mkdir -p $(dirname "$FLAG") && escribe ${amb:-(sin cambios)} en $FLAG"; return 0; fi
  # Escritura ATÓMICA (careo R8 r1, nº2): temporal + mv. Truncar en sitio dejaría un instante el
  # flag vacío, que el guard lee como Mac+VPS y cortaría el VPS en un kill solo-Mac.
  ftmp="$FLAG.tmp.$$"
  if ! mkdir -p "$(dirname "$FLAG")" 2>/dev/null \
     || { if [ -n "$amb" ]; then ! { printf '%s\n' "$amb" > "$ftmp" && mv -f "$ftmp" "$FLAG"; }; else ! touch "$FLAG"; fi; } 2>/dev/null \
     || [ ! -f "$FLAG" ]; then
    rm -f "$ftmp" 2>/dev/null
    echo "⚠ Mac: NO pude crear el flag del kill-switch ($FLAG): el guard no podrá re-cortar" >&2
    FLAG_FAIL=1
  fi
}
# off: si el flag no se puede borrar, el guard volverá a cortar Hermes: restauración NO confirmada (nº7).
# Ausencia CONFIRMADA (careo infra r2, nº7): rm con rc 0, el directorio padre accesible (o
# inexistente) y el flag ya no está. Sin acceso al padre, `test -e` también «falla»: eso no prueba nada.
quita_flag() {
  if [ "$DRY" = "1" ]; then echo "DRY: rm -f $FLAG"; return 0; fi
  padre="$(dirname "$FLAG")"
  if ! rm -f "$FLAG" 2>/dev/null; then
    echo "⚠ Mac: NO pude borrar el flag del kill-switch ($FLAG): el guard volverá a cortar Hermes" >&2
    FLAG_FAIL=1
  elif [ -d "$padre" ] && ! [ -x "$padre" ]; then
    echo "⚠ Mac: sin acceso a $padre: NO puedo confirmar que el flag del kill-switch ya no está" >&2
    FLAG_FAIL=1
  elif [ -e "$FLAG" ] || [ -L "$FLAG" ]; then
    echo "⚠ Mac: el flag del kill-switch SIGUE ahí ($FLAG): el guard volverá a cortar Hermes" >&2
    FLAG_FAIL=1
  fi
}

# --- consultas al VPS: tri-estado 0 = sí, 1 = no, 2 = NO PUDE CONSULTAR (nunca «parado») ---
ssh_vps() { $SSH_CMD $SSH_OPTS "$SSH_HOST" "$@"; }
# ¿Se puede hablar con Docker en el VPS? (deploy está en el grupo docker → sin sudo).
vps_reachable() { ssh_vps "docker ps -q" >/dev/null 2>&1; }
vps_hermes_up() {
  ssh_vps "n=\$(docker ps --format '{{.Names}}') || exit 2; printf '%s\\n' \"\$n\" | grep -qx $VPS_CONTAINER" >/dev/null 2>&1
  case $? in 0) return 0;; 1) return 1;; *) return 2;; esac
}
# Estado de una unidad: activo|inactivo|? (activating/deactivating/reloading = sigue en marcha).
vps_unidad_estado() {
  e="$(ssh_vps "systemctl is-active $1 || true" 2>/dev/null)" || { echo "?"; return; }
  case "$e" in
    active|activating|deactivating|reloading|refreshing) echo activo ;;
    inactive|failed|dead) echo inactivo ;;
    *) echo "?" ;;
  esac
}
# Habilitada al arranque: habilitado|deshabilitado|? (salida vacía = no sé, nunca «no»).
vps_unidad_habilitada() {
  e="$(ssh_vps "systemctl is-enabled $1 || true" 2>/dev/null)" || { echo "?"; return; }
  case "$e" in
    enabled) echo habilitado ;;
    enabled-runtime) echo habilitado-runtime ;;   # solo hasta el reinicio: se restaura con --runtime
    "") echo "?" ;;
    *[!a-z-]*) echo "?" ;;
    *) echo deshabilitado ;;
  esac
}
# ¿Tiene próxima ejecución un timer activo? armado|agotado|?  (`running` = su .service está corriendo ahora).
vps_timer_armado() {
  e="$(ssh_vps "systemctl show -p SubState --value $1" 2>/dev/null)" || { echo "?"; return; }
  case "$e" in waiting|running) echo armado ;; elapsed) echo agotado ;; *) echo "?" ;; esac
}
# Rearma un timer agotado arrancando UNA vez su .service. --no-block: systemd recalcula el timer en cuanto
# el .service arranca, sin esperar a que acabe. rc 0 solo si se COMPRUEBA que queda armado.
rearma_timer() {
  a="$(vps_timer_armado "$1")"
  [ "$a" = "armado" ] && return 0
  if [ "$a" = "?" ]; then echo "⚠ VPS: no pude consultar si $1 tiene próxima ejecución (no verificado)" >&2; return 1; fi
  s="$(servicio_de "$1")"
  if [ -z "$s" ]; then   # labores: off no las arranca
    echo "⚠ VPS: $1 está activo pero SIN próxima ejecución, y off no arranca labores: revísalo a mano" >&2; return 1
  fi
  echo "(VPS: $1 sin próxima ejecución; arranco $s una vez para rearmarlo)"
  vps_systemctl "start --no-block" "$s"
  i=0
  while [ "$(vps_timer_armado "$1")" != "armado" ]; do
    if [ "$i" -ge "$REARME_ESPERA" ]; then
      echo "⚠ VPS: $1 sigue SIN próxima ejecución tras arrancar $s (no volverá a dispararse solo)" >&2; return 1
    fi
    i=$((i+1)); sleep 1
  done
}
# Instancias en marcha de una plantilla (un oneshot en marcha está `activating`): imprime sus nombres.
# rc 2 = no pude consultar o listado irreconocible (nunca «ninguna»).
vps_instancias() {
  l="$(ssh_vps "systemctl list-units --all --plain --no-legend '$1'" 2>/dev/null)" || return 2
  printf '%s\n' "$l" | awk 'NF == 0 { next }
    $1 !~ /@.*\.service$/ { mal = 1; next }
    $3 == "inactive" || $3 == "failed" { next }
    $3 ~ /^(active|activating|deactivating|reloading|refreshing)$/ { print $1; next }
    { mal = 1 }
    END { exit mal ? 2 : 0 }'
}
vps_flag_puesto() {
  ssh_vps "test -e $VPS_FLAG" >/dev/null 2>&1   # -e: como soho-sync y eco (careo r3)
  case $? in 0) return 0;; 1) return 1;; *) return 2;; esac
}
# Acciones en el VPS (sudo -n: sin prompt; si sudo pide clave, falla y la verificación lo caza).
vps_systemctl() {   # $1 = verbo (stop|start|enable|disable), resto = unidades
  verbo="$1"; shift
  [ -n "$(echo "$@")" ] || return 0
  if [ "$DRY" = "1" ]; then echo "DRY: $SSH_CMD $SSH_HOST sudo -n systemctl $verbo $(echo "$@")"; return 0; fi
  ssh_vps "sudo -n systemctl $verbo $(echo "$@")" >/dev/null 2>&1
}
# Flag del VPS: on = crearlo (dir incluido), off = quitarlo. Legible por los procesos del VPS.
vps_flag_do() {
  if [ "$1" = "on" ]; then c="sudo -n mkdir -p $(dirname "$VPS_FLAG") && sudo -n touch $VPS_FLAG"
  else c="sudo -n rm -f $VPS_FLAG"; fi
  if [ "$DRY" = "1" ]; then echo "DRY: $SSH_CMD $SSH_HOST $c"; return 0; fi
  ssh_vps "$c" >/dev/null 2>&1
}
# stop|start del contenedor; en dry solo lo enuncia (y devuelve 0).
vps_do() {
  if [ "$DRY" = "1" ]; then echo "DRY: $SSH_CMD $SSH_HOST docker $1 $VPS_CONTAINER"; return 0; fi
  ssh_vps "docker $1 $VPS_CONTAINER" >/dev/null 2>&1
}

# --- registro del estado previo (on) ---
REG_NUEVO=0; REG_TXT=""; REG_INVALIDO=""
reg_add() { REG_TXT="$REG_TXT$1
"; }
reg_invalido() { REG_INVALIDO="$REG_INVALIDO $1"; }
captura_mac() {
  [ -f "$VPS_STATE" ] && { echo "(registro previo conservado: $VPS_STATE)"; return 0; }
  if [ "$DRY" = "1" ]; then echo "DRY: registraría en $VPS_STATE el estado previo (gateway, contenedor, timers)"; return 0; fi
  REG_NUEVO=1
  snapshot_lctl
  if [ "$LCTL_OK" != "0" ]; then c="?"; reg_invalido "launchctl-list"
  elif gateway_cargado; then c=cargado; else c=descargado; fi
  h="$(gateway_habilitado)"; [ "$h" = "?" ] && reg_invalido "launchctl-print-disabled"
  reg_add "gateway $c $h"
  # Registro PROVISIONAL (sin `fin` = incompleto = inválido) ANTES de cortar el gateway: si algo
  # interrumpe el on, el reintento no registra como «descargado» un gateway que cortamos nosotros (r2 nº6).
  mkdir -p "$(dirname "$VPS_STATE")" 2>/dev/null
  # Careo r3 (6): sin registro provisional escrito no se corta nada (el reintento registraría el gateway ya apagado).
  if ! printf '%s' "$REG_TXT" > "$VPS_STATE" 2>/dev/null; then
    echo "✖ no pude escribir el registro provisional ($VPS_STATE): no corto nada" >&2
    exit 1
  fi
}
captura_vps() {
  [ "$REG_NUEVO" = "1" ] || return 0
  if ! vps_reachable; then
    echo "⚠ VPS: inaccesible — no pude registrar su estado previo (registro INVÁLIDO: off no arrancará nada)" >&2
    reg_invalido "vps-inaccesible"; return 0
  fi
  vps_hermes_up; case $? in 0) c=corriendo;; 1) c=parado;; *) c="?"; reg_invalido "contenedor";; esac
  reg_add "contenedor $c"
  for t in $VPS_TIMERS; do
    a="$(vps_unidad_estado "$t")"; h="$(vps_unidad_habilitada "$t")"
    { [ "$a" = "?" ] || [ "$h" = "?" ]; } && reg_invalido "timer:$t"
    reg_add "timer $t $a $h"
  done
}
# Registro EXISTENTE (on repetido): las unidades de este `on` que el registro aún no tiene (timers
# añadidos a KILL_VPS_TIMERS, o el contenedor si el ciclo empezó solo-Mac) se consultan ANTES de
# cortarlas y se añaden antes del `fin`. Un registro sin `fin` (provisional) ya es inválido: no se toca.
en_registro() { awk -v k="$1" -v u="${2:-}" '$1==k && (u=="" || $2==u) {f=1} END{exit f?0:1}' "$VPS_STATE" 2>/dev/null; }
completa_registro() {
  [ "$REG_NUEVO" = "0" ] && [ -f "$VPS_STATE" ] || return 0
  en_registro fin || return 0
  falta_ct=0; en_registro contenedor || falta_ct=1
  faltan=""; for t in $VPS_TIMERS; do en_registro timer "$t" || faltan="$faltan $t"; done
  [ "$falta_ct" = "0" ] && [ -z "$faltan" ] && return 0
  if [ "$DRY" = "1" ]; then echo "DRY: completaría $VPS_STATE con el estado previo de:${faltan}$( [ "$falta_ct" = 1 ] && echo ' contenedor')"; return 0; fi
  REG_TXT=""; REG_INVALIDO=""
  if ! vps_reachable; then
    echo "⚠ VPS: inaccesible — no pude registrar el estado previo de lo añadido (registro INVÁLIDO)" >&2
    reg_invalido "vps-inaccesible"
  else
    if [ "$falta_ct" = "1" ]; then
      vps_hermes_up; case $? in 0) c=corriendo;; 1) c=parado;; *) c="?"; reg_invalido "contenedor";; esac
      reg_add "contenedor $c"
    fi
    for t in $faltan; do
      a="$(vps_unidad_estado "$t")"; h="$(vps_unidad_habilitada "$t")"
      { [ "$a" = "?" ] || [ "$h" = "?" ]; } && reg_invalido "timer:$t"
      reg_add "timer $t $a $h"
    done
  fi
  for m in $REG_INVALIDO; do reg_add "invalido $m"; done
  [ -n "$REG_INVALIDO" ] && echo "⚠ registro del estado previo INVÁLIDO (falló:$REG_INVALIDO): off no arrancará nada" >&2
  previo="$(grep -vx 'fin' "$VPS_STATE" 2>/dev/null)"; grc=$?
  tmp="$VPS_STATE.tmp.$$"
  if [ "$grc" -le 1 ] && [ -n "$previo" ] && printf '%s\n%sfin\n' "$previo" "$REG_TXT" > "$tmp" 2>/dev/null \
     && mv -f "$tmp" "$VPS_STATE" 2>/dev/null; then
    echo "(registro completado con lo añadido:${faltan}$( [ "$falta_ct" = 1 ] && echo ' contenedor'))"
  else
    rm -f "$tmp" 2>/dev/null
    echo "⚠ no pude completar el registro ($VPS_STATE): lo añadido se corta SIN registro y off NO lo arrancará" >&2
    REG_ESCRITO_FAIL=1
    # Careo R8 r3, nº1: el registro viejo (quizá solo-Mac) no puede pasar por válido en el off.
    : > "$VPS_STATE.sin-captura" 2>/dev/null \
      || echo "✖ tampoco pude dejar la marca $VPS_STATE.sin-captura: NO hagas off sin revisar el VPS a mano" >&2
  fi
}
escribe_registro() {
  [ "$REG_NUEVO" = "1" ] || return 0
  for m in $REG_INVALIDO; do reg_add "invalido $m"; done
  [ -n "$REG_INVALIDO" ] && echo "⚠ registro del estado previo INVÁLIDO (falló:$REG_INVALIDO): off no arrancará nada" >&2
  reg_add "fin"
  mkdir -p "$(dirname "$VPS_STATE")" 2>/dev/null
  if ! printf '%s' "$REG_TXT" > "$VPS_STATE" 2>/dev/null; then
    echo "⚠ no pude escribir el registro del estado previo ($VPS_STATE)" >&2
    REG_ESCRITO_FAIL=1
  fi
}
REG_ESCRITO_FAIL=0

# --- lectura del registro (off) ---
# REG_OK=1 si hay registro válido y completo. GW_* / CT_RUN / T_HAB / T_ACT = lo que restaurar.
REG_OK=0; REG_MOTIVO=""; GW_CARGADO=""; GW_HAB=""; CT_RUN=""; T_HAB=""; T_HABRT=""; T_DESHAB=""; T_ACT=""
REG_AJENAS=""; REG_TIENE_VPS=0; T_VISTOS=""; T_FALTAN=
lee_registro() {
  [ -f "$VPS_STATE" ] || { REG_MOTIVO="sin registro ($VPS_STATE)"; return 0; }
  fin=0; inval=""; g=0
  while IFS=' ' read -r k a b c resto; do
    case "$k" in
      gateway) g=1; GW_CARGADO="$a"; GW_HAB="$b" ;;
      contenedor) CT_RUN="$a"; REG_TIENE_VPS=1 ;;
      timer)
        REG_TIENE_VPS=1
        valida_unidad "$a" || { inval="$inval timer-ilegible"; continue; }
        T_VISTOS="$T_VISTOS $a"
        if ! en_lista_blanca "$a"; then REG_AJENAS="$REG_AJENAS $a"; continue; fi
        case "$b" in activo) T_ACT="$T_ACT $a" ;; inactivo) ;; *) inval="$inval timer:$a" ;; esac
        case "$c" in
          habilitado) T_HAB="$T_HAB $a" ;;
          habilitado-runtime) T_HABRT="$T_HABRT $a" ;;
          deshabilitado) T_DESHAB="$T_DESHAB $a" ;;
          *) inval="$inval timer:$a" ;;
        esac ;;
      invalido) inval="$inval $a" ;;
      fin) fin=1 ;;
      "") ;;
      *) inval="$inval linea-desconocida" ;;
    esac
  done < "$VPS_STATE"
  [ "$fin" = "1" ] || inval="$inval incompleto"
  [ -e "$VPS_STATE.sin-captura" ] && inval="$inval sin-captura(corte-sin-cerrojo;-revisa-a-mano-y-borra-$VPS_STATE.sin-captura)"
  [ "$g" = "1" ] || inval="$inval sin-gateway"
  case "$GW_CARGADO" in cargado|descargado) ;; *) [ "$g" = "1" ] && inval="$inval gateway" ;; esac
  case "$GW_HAB" in habilitado|deshabilitado) ;; *) [ "$g" = "1" ] && inval="$inval gateway" ;; esac
  # Un ciclo solo-Mac (sin líneas del VPS) no exige contenedor: el VPS no se tocó.
  if [ "$VPS" = "1" ] && [ "$REG_TIENE_VPS" = "1" ]; then
    case "$CT_RUN" in corriendo|parado) ;; *) inval="$inval contenedor";; esac
    # Unidades de la lista que el registro no recoge: no se sabe su estado previo (no se arrancan).
    for t in $VPS_TIMERS; do
      v=0; for x in $T_VISTOS; do [ "$x" = "$t" ] && v=1; done
      [ "$v" = "1" ] || T_FALTAN="$T_FALTAN $t"
    done
  fi
  if [ -n "$inval" ]; then REG_MOTIVO="registro INVÁLIDO ($VPS_STATE:$inval)"; return 0; fi
  REG_OK=1
}

# Cierre del ciclo: el registro tiene que DESAPARECER de verdad. Si queda, el próximo `on` lo
# reutilizaría (captura vieja) y un `off` posterior restauraría un estado equivocado (careo r3).
borra_registro() {
  rm -f "$VPS_STATE" 2>/dev/null || return 1
  p="$(dirname "$VPS_STATE")"
  [ -d "$p" ] && ! [ -x "$p" ] && return 1
  { [ -e "$VPS_STATE" ] || [ -L "$VPS_STATE" ]; } && return 1
  return 0
}

case "${1:-status}" in
  on)
    valida_vps
    SIN_CERROJO=0
    if ! coge_cerrojo; then
      # El freno manda: se corta IGUALMENTE, pero sin tocar el registro compartido (careo R8 r2,
      # nº2). La marca .sin-captura invalida el registro hasta que el operador lo revise: off no
      # restaurará nada automáticamente (lo cortado ahora no tiene estado previo fiable).
      echo "⚠ otra operación del kill-switch en curso ($LOCK): corto IGUALMENTE, sin cerrojo y sin registro" >&2
      SIN_CERROJO=1
      : > "$VPS_STATE.sin-captura" 2>/dev/null \
        || echo "✖ tampoco pude dejar la marca $VPS_STATE.sin-captura: NO hagas off sin revisar el estado a mano" >&2
    fi
    [ "$SIN_CERROJO" = "1" ] || captura_mac
    # Ámbito en dos pasos (careo R8 r2, nº1): primero solo-Mac; Mac+VPS solo DESPUÉS de registrar el
    # VPS, para que el guard no corte el contenedor antes de que su estado previo quede anotado.
    pon_flag 0
    run "$LCTL" bootout "$DOM/$LABEL"
    run "$LCTL" disable "$DOM/$LABEL"
    if [ "$VPS" = "1" ]; then
      if [ "$SIN_CERROJO" = "0" ]; then
        captura_vps
        completa_registro
        escribe_registro
      fi
      pon_flag 1
      vps_flag_do on
      vps_do stop
      # disable + stop del timer (no vuelve tras reinicio) y stop del .service ya disparado (nº3).
      svcs=""; for t in $VPS_TIMERS; do s="$(servicio_de "$t")"; [ -n "$s" ] && svcs="$svcs $s"; done
      vps_systemctl disable $VPS_TIMERS
      vps_systemctl "disable --runtime" $VPS_TIMERS   # también la habilitación hasta-reinicio
      vps_systemctl stop $VPS_TIMERS $svcs
      # Labores ya en marcha, DESPUÉS de sus timers (si no, un timer podría disparar otra entre medias).
      set -f
      for p in $VPS_PLANTILLAS; do vps_systemctl stop "'$p'"; done
      set +f
    else
      [ "$SIN_CERROJO" = "1" ] || escribe_registro
    fi
    log "ON — corte solicitado ($AMBITO)"
    if [ "$DRY" = "1" ]; then echo "kill-switch ON (dry) — ordenado el corte ($AMBITO)"; exit 0; fi
    rc=0
    [ "$FLAG_FAIL" = "1" ] && rc=1
    [ "$REG_ESCRITO_FAIL" = "1" ] && rc=1
    [ "$SIN_CERROJO" = "1" ] && rc=1
    snapshot_lctl
    if [ "$LCTL_OK" != "0" ]; then echo "⚠ Mac: launchctl list falló — NO puedo confirmar el corte" >&2; rc=1
    elif gateway_cargado; then echo "⚠ Mac: el gateway SIGUE cargado tras el corte" >&2; rc=1; fi
    case "$(gateway_habilitado)" in
      deshabilitado) ;;
      habilitado) echo "⚠ Mac: el gateway SIGUE habilitado (el disable falló: volvería al iniciar sesión)" >&2; rc=1 ;;
      *) echo "⚠ Mac: launchctl print-disabled falló — NO puedo confirmar que el gateway esté deshabilitado" >&2; rc=1 ;;
    esac
    # Sin un registro válido el corte puede estar hecho, pero NO es reversible de forma automática (r2 nº6).
    lee_registro
    if [ "$REG_OK" != "1" ]; then
      echo "⚠ $REG_MOTIVO: el corte se ha intentado, pero off NO podrá restaurar automáticamente" >&2; rc=1
    elif [ -n "$T_FALTAN" ]; then
      echo "⚠ unidades cortadas sin estado previo en el registro:$T_FALTAN (off NO los arrancará)" >&2; rc=1
    fi
    if [ "$VPS" = "1" ]; then
      if ! vps_reachable; then echo "⚠ VPS: inaccesible — NO pude confirmar el corte de $VPS_CONTAINER" >&2; rc=1
      else
        vps_hermes_up; case $? in
          0) echo "⚠ VPS: el contenedor $VPS_CONTAINER SIGUE corriendo" >&2; rc=1 ;;
          1) ;;
          *) echo "⚠ VPS: no pude consultar el contenedor $VPS_CONTAINER (no verificado)" >&2; rc=1 ;;
        esac
        for t in $VPS_TIMERS; do
          s="$(servicio_de "$t")"
          for u in $t $s; do
            case "$(vps_unidad_estado "$u")" in
              activo) echo "⚠ VPS: $u SIGUE activo" >&2; rc=1 ;;
              inactivo) ;;
              *) echo "⚠ VPS: no pude consultar $u (no verificado)" >&2; rc=1 ;;
            esac
          done
          case "$(vps_unidad_habilitada "$t")" in
            habilitado|habilitado-runtime) echo "⚠ VPS: la unidad $t SIGUE habilitada (volvería tras un reinicio)" >&2; rc=1 ;;
            deshabilitado) ;;
            *) echo "⚠ VPS: no pude consultar si $t está habilitado (no verificado)" >&2; rc=1 ;;
          esac
        done
        set -f
        for p in $VPS_PLANTILLAS; do
          vivas="$(vps_instancias "$p")"; e=$?
          for u in $vivas; do echo "⚠ VPS: $u SIGUE activo" >&2; rc=1; done
          [ "$e" = "0" ] || { echo "⚠ VPS: no pude consultar las instancias de $p (no verificado)" >&2; rc=1; }
        done
        set +f
        vps_flag_puesto; case $? in
          0) ;;
          1) echo "⚠ VPS: NO está el flag $VPS_FLAG (los procesos no verán el kill)" >&2; rc=1 ;;
          *) echo "⚠ VPS: no pude consultar el flag $VPS_FLAG (no verificado)" >&2; rc=1 ;;
        esac
      fi
    fi
    if [ "$rc" = "0" ]; then echo "kill-switch ON — Hermes cortado y VERIFICADO ($AMBITO); reversible: kill-switch.sh off"
    else echo "✗ kill-switch ON PARCIAL — el freno NO quedó confirmado del todo; revisa los avisos ($AMBITO)"; fi
    log "ON — resultado rc=$rc"
    exit $rc
    ;;
  off)
    valida_vps
    if ! coge_cerrojo; then
      echo "✗ otra operación del kill-switch en curso ($LOCK): no restauro nada; repite cuando termine" >&2
      exit 1
    fi
    lee_registro
    if [ "$REG_OK" != "1" ]; then
      echo "⚠ $REG_MOTIVO: quito los flags pero NO arranco nada (ni gateway, ni contenedor, ni timers)." >&2
      echo "  Revisa a mano qué debe ir activo (kill-switch.sh status) y arráncalo; luego borra $VPS_STATE si existe." >&2
      GW_CARGADO=""; GW_HAB=""; CT_RUN=""; T_HAB=""; T_HABRT=""; T_DESHAB=""; T_ACT=""
    fi
    # off solo-Mac tras un on que también cortó el VPS (r2, alto 1): se restaura el Mac, pero el
    # registro (con las líneas del VPS) se conserva y no hay éxito total.
    SOLO_MAC_PENDIENTE=0
    [ "$VPS" != "1" ] && [ "$REG_OK" = "1" ] && [ "$REG_TIENE_VPS" = "1" ] && SOLO_MAC_PENDIENTE=1
    [ -n "$REG_AJENAS" ] && echo "⚠ registro con unidades fuera de KILL_VPS_TIMERS (ignoradas, no se arrancan):$REG_AJENAS" >&2
    quita_flag
    if [ "$GW_CARGADO" = "cargado" ] && [ "$GW_HAB" = "deshabilitado" ]; then
      # cargado pero deshabilitado: launchd no carga un job deshabilitado → enable, bootstrap, disable.
      run "$LCTL" enable "$DOM/$LABEL"; run "$LCTL" bootstrap "$DOM" "$PLIST"; run "$LCTL" disable "$DOM/$LABEL"
    else
      [ "$GW_HAB" = "habilitado" ] && run "$LCTL" enable "$DOM/$LABEL"
      [ "$GW_CARGADO" = "cargado" ] && run "$LCTL" bootstrap "$DOM" "$PLIST"
    fi
    if [ "$VPS" = "1" ]; then
      vps_flag_do off   # primero el flag: lo que arranque ya no se encuentra el kill
      [ "$CT_RUN" = "corriendo" ] && vps_do start
      vps_systemctl enable $T_HAB
      vps_systemctl "enable --runtime" $T_HABRT   # lo que era hasta-reinicio, sigue siéndolo
      vps_systemctl start $T_ACT
      [ "$DRY" = "1" ] && [ -n "$T_ACT" ] && echo "DRY: si un timer queda sin próxima ejecución, arrancaría su .service una vez"
    fi
    log "OFF — restauración solicitada ($AMBITO)"
    if [ "$DRY" = "1" ]; then echo "kill-switch OFF (dry) — ordenada la restauración ($AMBITO)"; exit 0; fi
    sleep 1   # dar margen a que launchctl/docker reflejen el estado
    rc=0
    [ "$REG_OK" = "1" ] || rc=1          # nada restaurado según un registro fiable: no es una restauración confirmada
    [ -n "$REG_AJENAS" ] && rc=1
    if [ "$VPS" = "1" ] && [ -n "$T_FALTAN" ]; then
      echo "⚠ unidades de KILL_VPS_TIMERS sin estado previo en el registro (NO los arranco; revísalos a mano):$T_FALTAN" >&2
      rc=1
    fi
    [ "$FLAG_FAIL" = "1" ] && rc=1
    if [ "$SOLO_MAC_PENDIENTE" = "1" ]; then
      echo "⚠ off solo del Mac (KILL_VPS=0): el VPS sigue cortado; registro conservado en $VPS_STATE — ejecuta off con el VPS para restaurarlo" >&2
      rc=1
    fi
    snapshot_lctl
    if [ "$LCTL_OK" != "0" ]; then echo "⚠ Mac: launchctl list falló — NO puedo confirmar la restauración" >&2; rc=1
    elif [ "$GW_CARGADO" = "cargado" ] && ! gateway_cargado; then echo "⚠ Mac: el gateway NO está cargado tras restaurar" >&2; rc=1; fi
    if [ -n "$GW_HAB" ]; then   # estado de habilitado EXACTO, en los dos sentidos (r2, alto 2)
      e="$(gateway_habilitado)"
      if [ "$e" = "?" ]; then echo "⚠ Mac: launchctl print-disabled falló — NO puedo confirmar el habilitado del gateway" >&2; rc=1
      elif [ "$e" != "$GW_HAB" ]; then echo "⚠ Mac: el gateway quedó $e y estaba $GW_HAB" >&2; rc=1; fi
    fi
    if [ "$VPS" = "1" ]; then
      if ! vps_reachable; then echo "⚠ VPS: inaccesible — NO pude confirmar la restauración" >&2; rc=1
      else
        if [ "$CT_RUN" = "corriendo" ]; then
          vps_hermes_up; case $? in
            0) ;;
            1) echo "⚠ VPS: el contenedor $VPS_CONTAINER NO está corriendo tras restaurar" >&2; rc=1 ;;
            *) echo "⚠ VPS: no pude consultar el contenedor $VPS_CONTAINER (no verificado)" >&2; rc=1 ;;
          esac
        fi
        for t in $T_ACT; do
          case "$(vps_unidad_estado "$t")" in
            activo) case "$t" in *.timer) rearma_timer "$t" || rc=1 ;; esac ;;
            inactivo) echo "⚠ VPS: la unidad $t NO está activa tras restaurar" >&2; rc=1 ;;
            *) echo "⚠ VPS: no pude consultar $t (no verificado)" >&2; rc=1 ;;
          esac
        done
        for par in $(for t in $T_HAB; do echo "$t=habilitado"; done; for t in $T_HABRT; do echo "$t=habilitado-runtime"; done
                     for t in $T_DESHAB; do echo "$t=deshabilitado"; done); do
          t="${par%%=*}"; quiero="${par#*=}"; e="$(vps_unidad_habilitada "$t")"
          if [ "$e" = "?" ]; then echo "⚠ VPS: no pude consultar si $t está habilitado (no verificado)" >&2; rc=1
          elif [ "$e" != "$quiero" ]; then echo "⚠ VPS: la unidad $t quedó $e y estaba $quiero" >&2; rc=1; fi
        done
        vps_flag_puesto; case $? in
          0) echo "⚠ VPS: el flag $VPS_FLAG SIGUE puesto" >&2; rc=1 ;;
          1) ;;
          *) echo "⚠ VPS: no pude consultar el flag $VPS_FLAG (no verificado)" >&2; rc=1 ;;
        esac
      fi
    fi
    if [ "$rc" = "0" ] && ! borra_registro; then   # ciclo cerrado: el próximo `on` registra de nuevo
      echo "⚠ no pude borrar el registro del estado previo ($VPS_STATE): bórralo a mano; si queda, el próximo on reutilizaría esta captura vieja" >&2
      rc=1
    fi
    if [ "$rc" = "0" ]; then echo "kill-switch OFF — Hermes restaurado y VERIFICADO ($AMBITO)"
    else echo "✗ kill-switch OFF PARCIAL — la restauración NO quedó confirmada; revisa los avisos ($AMBITO)"; fi
    log "OFF — resultado rc=$rc"
    exit $rc
    ;;
  status)
    # rc: 0 = estado confirmado; 1 = indeterminado (algo no se pudo consultar). Nunca "ok" a ciegas.
    rc=0
    if [ -f "$FLAG" ]; then echo "flag: ON ($FLAG, $(cat "$FLAG" 2>/dev/null | head -n 1 | tr -cd 'a-z=+'))"; else echo "flag: off"; fi
    snapshot_lctl
    if [ "$LCTL_OK" != "0" ]; then echo "gateway Mac: (launchctl list falló, no confirmado)"; rc=1
    elif gateway_cargado; then echo "gateway Mac: cargado"; else echo "gateway Mac: NO cargado"; fi
    [ -f "$VPS_STATE" ] && echo "registro del estado previo: $VPS_STATE (ciclo on/off abierto)"
    if [ "$VPS" = "1" ]; then
      valida_vps
      if [ "$DRY" = "1" ]; then echo "vps hermes: (dry, no comprobado)"
      elif ! vps_reachable; then echo "vps hermes ($SSH_HOST): INACCESIBLE (no confirmado)"; rc=1
      else
        vps_hermes_up; case $? in
          0) echo "vps hermes ($SSH_HOST): corriendo" ;;
          1) echo "vps hermes ($SSH_HOST): parado" ;;
          *) echo "vps hermes ($SSH_HOST): (no pude consultar)"; rc=1 ;;
        esac
        for t in $VPS_TIMERS; do
          a="$(vps_unidad_estado "$t")"; h="$(vps_unidad_habilitada "$t")"
          [ "$a" = "?" ] && { a="(no pude consultar)"; rc=1; }
          [ "$h" = "?" ] && { h="(no pude consultar)"; rc=1; }
          echo "vps $t: $a, $h"
        done
        set -f
        for p in $VPS_PLANTILLAS; do
          if vivas="$(vps_instancias "$p")"; then
            if [ -n "$vivas" ]; then echo "vps $p: activas: $(echo $vivas)"; else echo "vps $p: ninguna activa"; fi
          else echo "vps $p: (no pude consultar)"; rc=1; fi
        done
        set +f
        vps_flag_puesto; case $? in
          0) echo "vps flag: ON ($VPS_FLAG)" ;;
          1) echo "vps flag: off" ;;
          *) echo "vps flag: (no pude consultar)"; rc=1 ;;
        esac
      fi
    fi
    exit $rc
    ;;
  *)
    echo "uso: kill-switch.sh [on|off|status]  (KILL_DRY_RUN=1 para simular)" >&2
    exit 2
    ;;
esac
