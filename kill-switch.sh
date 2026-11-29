#!/bin/sh
# kill-switch.sh — interruptor DURO de la superficie autónoma de Hermes (R1 cerebro, T2).
# A diferencia de guard-hermes-crons.sh (que solo AVISA), este CORTA: baja el gateway de
# Hermes por launchctl, así ningún cron/bot/KeepAlive puede dispararse. Reversible con `off`.
# Ver AI_OS/REFERENCES/cerebro-threat-model.md (T2) y [[feedback-hermes-actua-solo-pese-a-pausa]].
#
# Uso:  kill-switch.sh [on|off|status]        KILL_DRY_RUN=1 simula sin tocar launchctl.
# Overrides para tests: KILL_LABEL, KILL_FLAG, KILL_LOG.
set -u
LABEL="${KILL_LABEL:-ai.hermes.gateway}"
PLIST="$HOME/Library/LaunchAgents/${LABEL}.plist"
FLAG="${KILL_FLAG:-$HOME/.hermes/KILL_SWITCH}"
LOG="${KILL_LOG:-$HOME/.hermes/kill-switch.log}"
DOM="gui/$(id -u)"
DRY="${KILL_DRY_RUN:-0}"

ts() { date "+%Y-%m-%d %H:%M:%S"; }
run() { if [ "$DRY" = "1" ]; then echo "DRY: $*"; else "$@"; fi; }
log() { echo "$(ts) $*" >> "$LOG" 2>/dev/null || true; }
gateway_cargado() { launchctl list 2>/dev/null | grep -qE "[[:space:]]${LABEL}\$"; }

case "${1:-status}" in
  on)
    run touch "$FLAG"
    run launchctl bootout "$DOM/$LABEL"
    run launchctl disable "$DOM/$LABEL"
    log "ON — kill-switch activado (gateway abajo)"
    echo "kill-switch ON — Hermes cortado (reversible: kill-switch.sh off)"
    ;;
  off)
    run rm -f "$FLAG"
    run launchctl enable "$DOM/$LABEL"
    run launchctl bootstrap "$DOM" "$PLIST"
    log "OFF — kill-switch desactivado (gateway restaurado)"
    echo "kill-switch OFF — Hermes restaurado"
    ;;
  status)
    if [ -f "$FLAG" ]; then echo "flag: ON ($FLAG)"; else echo "flag: off"; fi
    if gateway_cargado; then echo "gateway: cargado"; else echo "gateway: NO cargado"; fi
    ;;
  *)
    echo "uso: kill-switch.sh [on|off|status]  (KILL_DRY_RUN=1 para simular)" >&2
    exit 2
    ;;
esac
