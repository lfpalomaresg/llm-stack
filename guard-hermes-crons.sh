#!/bin/sh
# guard-hermes-crons.sh — avisa si algún cron de hermes está ACTIVO contra la orden
# de pausa (baseline = 0 activos, decisión operador 2026-09-08). Los crons de radar
# Soho pueden reactivarse solos y disparar el 35B a tus espaldas; este guard lo caza.
# Lo dispara un LaunchAgent a diario (~09:30, tras la ventana de las 09:00) + al arrancar.
# Ver [[feedback-hermes-actua-solo-pese-a-pausa]].
set -u
HERMES_PY="$HOME/.hermes/hermes-agent/venv/bin/python"
LOG="$HOME/.hermes/cron-guard.log"
ts=$(date "+%Y-%m-%d %H:%M:%S")

# Kill-switch duro (R1 cerebro, T2): si el flag esta puesto, el gateway NO debe vivir.
# Si algo lo reactivo, se vuelve a cortar aqui (ENFORCEMENT, no solo aviso). Lo pone/quita
# kill-switch.sh. Ver AI_OS/REFERENCES/cerebro-threat-model.md (T2).
KILL_FLAG="$HOME/.hermes/KILL_SWITCH"
if [ -f "$KILL_FLAG" ]; then
  if launchctl list 2>/dev/null | grep -qE "[[:space:]]ai.hermes.gateway\$"; then
    launchctl bootout "gui/$(id -u)/ai.hermes.gateway" 2>/dev/null || true
    echo "$ts 🔒 KILL activo: el gateway reaparecio y se volvio a cortar" >> "$LOG"
    osascript -e 'display notification "Gateway de Hermes reaparecio con el kill-switch puesto; cortado de nuevo" with title "🔒 Kill-switch Hermes" sound name "Basso"' 2>/dev/null
  else
    echo "$ts 🔒 KILL activo y gateway abajo (correcto)" >> "$LOG"
  fi
  # Lado VPS (T2 completo): si el Hermes del contenedor reaparecio con el kill puesto, re-cortar y VERIFICAR.
  # docker sin sudo (deploy esta en el grupo docker). ServerAlive* evita que un SSH colgado bloquee el cron.
  SOPT="-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=2"
  if ssh $SOPT oracle-staging "docker ps --format '{{.Names}}' | grep -qx hermes" >/dev/null 2>&1; then
    ssh $SOPT oracle-staging "docker stop hermes" >/dev/null 2>&1
    if ssh $SOPT oracle-staging "docker ps --format '{{.Names}}' | grep -qx hermes" >/dev/null 2>&1; then
      echo "$ts ⚠️ KILL activo: hermes del VPS reaparecio y NO se pudo parar (revisar a mano)" >> "$LOG"
      osascript -e 'display notification "Hermes del VPS reaparecio y NO se pudo cortar; revísalo" with title "⚠️ Kill-switch VPS" sound name "Basso"' 2>/dev/null
    else
      echo "$ts 🔒 KILL activo: hermes del VPS reaparecio y se volvio a cortar (verificado)" >> "$LOG"
      osascript -e 'display notification "Hermes del VPS reaparecio con el kill puesto; cortado de nuevo" with title "🔒 Kill-switch VPS" sound name "Basso"' 2>/dev/null
    fi
  fi
  exit 0
fi

if [ ! -x "$HERMES_PY" ]; then
  echo "$ts SKIP — venv de hermes no encontrado ($HERMES_PY)" >> "$LOG"
  exit 0
fi

# Contamos jobs [active]; si `cron list` falla, no cantamos falso verde (salida vacía != 0).
listado=$("$HERMES_PY" -m hermes_cli.main cron list 2>/dev/null)
if [ -z "$listado" ]; then
  echo "$ts WARN — 'cron list' no devolvió nada (¿gateway/venv?); no se pudo comprobar" >> "$LOG"
  exit 0
fi
activos=$(printf '%s\n' "$listado" | grep -c "\[active\]")

if [ "${activos:-0}" -gt 0 ]; then
  nombres=$(printf '%s\n' "$listado" | grep -A1 "\[active\]" | grep "Name:" | sed 's/.*Name: *//' | paste -sd '; ' -)
  msg="$activos cron(s) hermes ACTIVOS contra la pausa: $nombres"
  echo "$ts ⚠️  $msg" >> "$LOG"
  osascript -e "display notification \"$msg\" with title \"⚠️ Guard crons hermes\" subtitle \"Revisa: hermes cron list\" sound name \"Basso\"" 2>/dev/null
else
  echo "$ts OK — 0 crons activos" >> "$LOG"
fi
