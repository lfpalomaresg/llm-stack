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

# Aviso al operador. El texto viaja como ARGUMENTO (argv) a osascript, nunca dentro del código
# AppleScript: un nombre de cron con comillas no puede inyectar órdenes (13/12).
avisa() {  # $1 = mensaje, $2 = título, $3 = subtítulo (opcional)
  osascript -e 'on run argv' \
    -e 'display notification (item 1 of argv) with title (item 2 of argv) subtitle (item 3 of argv) sound name "Basso"' \
    -e 'end run' "$1" "$2" "${3:-}" >/dev/null 2>&1
}

# Kill-switch duro (R1 cerebro, T2): si el flag esta puesto, el gateway NO debe vivir.
# Si algo lo reactivo, se vuelve a cortar aqui (ENFORCEMENT, no solo aviso). Lo pone/quita
# kill-switch.sh. Ver AI_OS/REFERENCES/cerebro-threat-model.md (T2).
KILL_FLAG="$HOME/.hermes/KILL_SWITCH"
if [ -f "$KILL_FLAG" ]; then
  # «No pude mirar» != «parado»: un fallo de la consulta da rc=1, log y aviso; nunca un verde.
  rc=0
  if ! lctl_out="$(launchctl list 2>/dev/null)"; then
    echo "$ts ⚠️ KILL activo: launchctl list falló — no pude comprobar el gateway del Mac" >> "$LOG"
    avisa "No pude comprobar el gateway de Hermes en el Mac (launchctl list falló)" "⚠️ Kill-switch Hermes"
    rc=1
  elif printf '%s\n' "$lctl_out" | grep -qE "[[:space:]]ai.hermes.gateway\$"; then
    # Re-corte VERIFICADO: bootout con rc 0 Y el gateway ya fuera de la lista (careo infra r1, nº8).
    if launchctl bootout "gui/$(id -u)/ai.hermes.gateway" 2>/dev/null \
       && lctl2="$(launchctl list 2>/dev/null)" \
       && ! printf '%s\n' "$lctl2" | grep -qE "[[:space:]]ai.hermes.gateway\$"; then
      echo "$ts 🔒 KILL activo: el gateway reaparecio y se volvio a cortar (verificado)" >> "$LOG"
      avisa "Gateway de Hermes reaparecio con el kill-switch puesto; cortado de nuevo" "🔒 Kill-switch Hermes"
    else
      echo "$ts ⚠️ KILL activo: el gateway reaparecio y NO pude cortarlo/verificarlo (revisar a mano)" >> "$LOG"
      avisa "Gateway de Hermes reaparecio con el kill-switch puesto y NO se pudo cortar; revísalo" "⚠️ Kill-switch Hermes"
      rc=1
    fi
  else
    echo "$ts 🔒 KILL activo y gateway abajo (correcto)" >> "$LOG"
  fi
  # Ámbito del kill (R8, 14/12): `KILL_VPS=0 kill-switch.sh on` deja «ambito=mac». Ese ciclo NO
  # registró el estado del VPS, así que parar aquí su Hermes lo dejaría parado sin forma de
  # restaurarlo. Solo «ambito=mac» exacto salta el VPS; vacío, antiguo o ilegible = Mac+VPS.
  if [ "$(cat "$KILL_FLAG" 2>/dev/null)" = "ambito=mac" ]; then
    echo "$ts 🔒 KILL solo del Mac (KILL_VPS=0): el VPS no se toca" >> "$LOG"
    exit $rc
  fi
  # Lado VPS (T2 completo): si el Hermes del contenedor reaparecio con el kill puesto, re-cortar y VERIFICAR.
  # docker sin sudo (deploy esta en el grupo docker). ServerAlive* evita que un SSH colgado bloquee el cron.
  SOPT="-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=2"
  # Consulta tri-estado del contenedor: 0 arriba, 1 parado, otro (SSH 255, docker caído) = NO PUDE
  # MIRAR, que nunca cuenta como «parado» (careo infra r1, nº2).
  hermes_vps() {
    ssh $SOPT oracle-staging "n=\$(docker ps --format '{{.Names}}') || exit 2; printf '%s\\n' \"\$n\" | grep -qx hermes" >/dev/null 2>&1
  }
  # Primero: ¿se puede mirar? Si el SSH/docker no responde, NO es «parado»: rc=1, log y aviso.
  if ! ssh $SOPT oracle-staging "docker ps -q" >/dev/null 2>&1; then
    echo "$ts ⚠️ KILL activo: no pude comprobar hermes del VPS (SSH/docker sin respuesta)" >> "$LOG"
    avisa "No pude comprobar Hermes del VPS (SSH sin respuesta); el kill no está verificado allí" "⚠️ Kill-switch VPS"
    rc=1
  else
    hermes_vps; q=$?
    if [ "$q" = 1 ]; then
      :   # parado: correcto
    elif [ "$q" != 0 ]; then
      echo "$ts ⚠️ KILL activo: no pude consultar el contenedor hermes del VPS (rc=$q)" >> "$LOG"
      avisa "No pude consultar Hermes del VPS; el kill no está verificado allí" "⚠️ Kill-switch VPS"
      rc=1
    else
      ssh $SOPT oracle-staging "docker stop hermes" >/dev/null 2>&1
      hermes_vps; q=$?
      if [ "$q" = 1 ]; then
        echo "$ts 🔒 KILL activo: hermes del VPS reaparecio y se volvio a cortar (verificado)" >> "$LOG"
        avisa "Hermes del VPS reaparecio con el kill puesto; cortado de nuevo" "🔒 Kill-switch VPS"
      elif [ "$q" = 0 ]; then
        echo "$ts ⚠️ KILL activo: hermes del VPS reaparecio y NO se pudo parar (revisar a mano)" >> "$LOG"
        avisa "Hermes del VPS reaparecio y NO se pudo cortar; revísalo" "⚠️ Kill-switch VPS"
        rc=1
      else
        echo "$ts ⚠️ KILL activo: hermes del VPS reaparecio; ordené pararlo pero no pude comprobarlo (rc=$q)" >> "$LOG"
        avisa "Hermes del VPS reaparecio; ordené cortarlo pero no pude verificarlo" "⚠️ Kill-switch VPS"
        rc=1
      fi
    fi
  fi
  exit $rc
fi

if [ ! -x "$HERMES_PY" ]; then
  echo "$ts SKIP — venv de hermes no encontrado ($HERMES_PY)" >> "$LOG"
  exit 0
fi

# Contamos jobs [active]. Si `cron list` falla (rc!=0) o no devuelve nada, NO es «0 activos»:
# aviso y rc!=0 (careo infra r1, nº8).
listado=$("$HERMES_PY" -m hermes_cli.main cron list 2>/dev/null); crc=$?
if [ "$crc" != 0 ] || [ -z "$listado" ]; then
  echo "$ts WARN — 'cron list' falló (rc=$crc) o no devolvió nada (¿gateway/venv?); no se pudo comprobar" >> "$LOG"
  avisa "No pude comprobar los crons de Hermes (cron list rc=$crc)" "⚠️ Guard crons hermes"
  exit 1
fi
activos=$(printf '%s\n' "$listado" | grep -c "\[active\]")

if [ "${activos:-0}" -gt 0 ]; then
  nombres=$(printf '%s\n' "$listado" | grep -A1 "\[active\]" | grep "Name:" | sed 's/.*Name: *//' | paste -sd '; ' -)
  msg="$activos cron(s) hermes ACTIVOS contra la pausa: $nombres"
  echo "$ts ⚠️  $msg" >> "$LOG"
  avisa "$msg" "⚠️ Guard crons hermes" "Revisa: hermes cron list"
else
  echo "$ts OK — 0 crons activos" >> "$LOG"
fi
