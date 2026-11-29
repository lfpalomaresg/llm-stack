#!/bin/sh
# kill-switch.sh — interruptor DURO de la superficie autónoma de Hermes (R1 cerebro, T2).
# A diferencia de guard-hermes-crons.sh (que solo AVISA), este CORTA y lo VERIFICA:
#   - Mac: baja el gateway por launchctl.
#   - VPS: para el contenedor `hermes` por SSH (el Hermes always-on vive ahí, no solo en el Mac).
# Tras actuar, comprueba el ESTADO REAL y sale !=0 con mensaje honesto si el freno no quedó aplicado.
# Best-effort en el orden: el corte LOCAL se hace ANTES del SSH, así un VPS caído no deja el Mac sin cortar.
# Reversible con `off`. Ver AI_OS/REFERENCES/cerebro-threat-model.md (T2) y [[feedback-hermes-actua-solo-pese-a-pausa]].
#
# Uso:  kill-switch.sh [on|off|status]   KILL_DRY_RUN=1 simula sin tocar nada.
# Overrides (tests): KILL_LABEL, KILL_FLAG, KILL_LOG, KILL_VPS(0/1), KILL_SSH_HOST, KILL_VPS_CONTAINER, KILL_SSH_CMD.
set -u
LABEL="${KILL_LABEL:-ai.hermes.gateway}"
PLIST="$HOME/Library/LaunchAgents/${LABEL}.plist"
FLAG="${KILL_FLAG:-$HOME/.hermes/KILL_SWITCH}"
LOG="${KILL_LOG:-$HOME/.hermes/kill-switch.log}"
DOM="gui/$(id -u)"
DRY="${KILL_DRY_RUN:-0}"
VPS="${KILL_VPS:-1}"
SSH_CMD="${KILL_SSH_CMD:-ssh}"
SSH_HOST="${KILL_SSH_HOST:-oracle-staging}"
VPS_CONTAINER="${KILL_VPS_CONTAINER:-hermes}"
# ConnectTimeout limita el establecer la conexión; ServerAlive* corta una conexión colgada (~10s).
SSH_OPTS="-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=2"
if [ "$VPS" = "1" ]; then AMBITO="Mac + VPS"; else AMBITO="Mac"; fi

ts() { date "+%Y-%m-%d %H:%M:%S"; }
run() { if [ "$DRY" = "1" ]; then echo "DRY: $*"; else "$@"; fi; }
log() { echo "$(ts) $*" >> "$LOG" 2>/dev/null || true; }
# launchctl list capturado UNA vez: un fallo de la consulta NO debe contar como "ausente".
LCTL_OUT=""; LCTL_OK=1
snapshot_lctl() { LCTL_OUT="$(launchctl list 2>/dev/null)"; LCTL_OK=$?; }
gateway_cargado() { printf '%s\n' "$LCTL_OUT" | awk -v l="$LABEL" '$NF==l{f=1} END{exit f?0:1}'; }

# Rechaza valores con metacaracteres (van a un shell remoto): evita inyección por variable.
valida_vps() {
  [ "$VPS" = "1" ] || return 0
  case "$SSH_HOST" in *[!A-Za-z0-9._-]*) echo "error: KILL_SSH_HOST inválido ($SSH_HOST)" >&2; exit 2;; esac
  case "$VPS_CONTAINER" in *[!A-Za-z0-9._-]*) echo "error: KILL_VPS_CONTAINER inválido ($VPS_CONTAINER)" >&2; exit 2;; esac
}
# ¿Se puede hablar con Docker en el VPS? (deploy está en el grupo docker → sin sudo).
vps_reachable() { $SSH_CMD $SSH_OPTS "$SSH_HOST" "docker ps -q" >/dev/null 2>&1; }
vps_hermes_up() { $SSH_CMD $SSH_OPTS "$SSH_HOST" "docker ps --format '{{.Names}}' | grep -qx $VPS_CONTAINER" >/dev/null 2>&1; }
# stop|start del contenedor; en dry solo lo enuncia (y devuelve 0).
vps_do() {
  if [ "$DRY" = "1" ]; then echo "DRY: $SSH_CMD $SSH_HOST docker $1 $VPS_CONTAINER"; return 0; fi
  $SSH_CMD $SSH_OPTS "$SSH_HOST" "docker $1 $VPS_CONTAINER" >/dev/null 2>&1
}

case "${1:-status}" in
  on)
    valida_vps
    run touch "$FLAG"
    run launchctl bootout "$DOM/$LABEL"
    run launchctl disable "$DOM/$LABEL"
    [ "$VPS" = "1" ] && vps_do stop
    log "ON — corte solicitado ($AMBITO)"
    if [ "$DRY" = "1" ]; then echo "kill-switch ON (dry) — ordenado el corte ($AMBITO)"; exit 0; fi
    rc=0
    snapshot_lctl
    if [ "$LCTL_OK" != "0" ]; then echo "⚠ Mac: launchctl list falló — NO puedo confirmar el corte" >&2; rc=1
    elif gateway_cargado; then echo "⚠ Mac: el gateway SIGUE cargado tras el corte" >&2; rc=1; fi
    if [ "$VPS" = "1" ]; then
      if ! vps_reachable; then echo "⚠ VPS: inaccesible — NO pude confirmar el corte de $VPS_CONTAINER" >&2; rc=1
      elif vps_hermes_up; then echo "⚠ VPS: el contenedor $VPS_CONTAINER SIGUE corriendo" >&2; rc=1; fi
    fi
    if [ "$rc" = "0" ]; then echo "kill-switch ON — Hermes cortado y VERIFICADO ($AMBITO); reversible: kill-switch.sh off"
    else echo "✗ kill-switch ON PARCIAL — el freno NO quedó confirmado del todo; revisa los avisos ($AMBITO)"; fi
    log "ON — resultado rc=$rc"
    exit $rc
    ;;
  off)
    valida_vps
    run rm -f "$FLAG"
    run launchctl enable "$DOM/$LABEL"
    run launchctl bootstrap "$DOM" "$PLIST"
    [ "$VPS" = "1" ] && vps_do start
    log "OFF — restauración solicitada ($AMBITO)"
    if [ "$DRY" = "1" ]; then echo "kill-switch OFF (dry) — ordenada la restauración ($AMBITO)"; exit 0; fi
    [ "$DRY" = "1" ] || sleep 1   # dar margen a que launchctl/docker reflejen el estado
    rc=0
    snapshot_lctl
    if [ "$LCTL_OK" != "0" ]; then echo "⚠ Mac: launchctl list falló — NO puedo confirmar la restauración" >&2; rc=1
    elif ! gateway_cargado; then echo "⚠ Mac: el gateway NO está cargado tras restaurar" >&2; rc=1; fi
    if [ "$VPS" = "1" ]; then
      if ! vps_reachable; then echo "⚠ VPS: inaccesible — NO pude confirmar la restauración de $VPS_CONTAINER" >&2; rc=1
      elif ! vps_hermes_up; then echo "⚠ VPS: el contenedor $VPS_CONTAINER NO está corriendo tras restaurar" >&2; rc=1; fi
    fi
    if [ "$rc" = "0" ]; then echo "kill-switch OFF — Hermes restaurado y VERIFICADO ($AMBITO)"
    else echo "✗ kill-switch OFF PARCIAL — la restauración NO quedó confirmada; revisa los avisos ($AMBITO)"; fi
    log "OFF — resultado rc=$rc"
    exit $rc
    ;;
  status)
    if [ -f "$FLAG" ]; then echo "flag: ON ($FLAG)"; else echo "flag: off"; fi
    snapshot_lctl
    if [ "$LCTL_OK" != "0" ]; then echo "gateway Mac: (launchctl list falló, no confirmado)"
    elif gateway_cargado; then echo "gateway Mac: cargado"; else echo "gateway Mac: NO cargado"; fi
    if [ "$VPS" = "1" ]; then
      valida_vps
      if [ "$DRY" = "1" ]; then echo "vps hermes: (dry, no comprobado)"
      elif ! vps_reachable; then echo "vps hermes ($SSH_HOST): INACCESIBLE (no confirmado)"
      elif vps_hermes_up; then echo "vps hermes ($SSH_HOST): corriendo"
      else echo "vps hermes ($SSH_HOST): parado"; fi
    fi
    ;;
  *)
    echo "uso: kill-switch.sh [on|off|status]  (KILL_DRY_RUN=1 para simular)" >&2
    exit 2
    ;;
esac
