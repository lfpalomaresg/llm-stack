#!/bin/sh
# cerebro-master-kill.sh — interruptor MAESTRO del centro (Alma, R1).
# Colapsa de golpe TODA la superficie autónoma declarada y lo VERIFICA:
#   1) Hermes (Mac + VPS) delegando en kill-switch.sh (que ya lo corta y lo comprueba).
#   2) Los jobs launchd del MANIFIESTO (cerebro-centro.manifest): los actores autónomos.
# Tras actuar comprueba el ESTADO REAL (dos tomas con pausa, por si un KeepAlive relanza) y
# sale !=0 con mensaje honesto si algo sigue vivo O si no se pudo confirmar (launchctl falla =
# NO confirmado, nunca "ok"). NO toca infraestructura (servidor LLM, backups) salvo que esté en
# el manifiesto. `off` ARRANCA todo lo del manifiesto (no recuerda qué estaba antes apagado).
# Reversible. El manifiesto lo ratifica el operador. Ver AI_OS cerebro-modelo-estelar.
#
# Uso:  cerebro-master-kill.sh [on|off|status]    MK_DRY_RUN=1 simula sin tocar nada.
# Overrides (tests): MK_KILLSWITCH, MK_MANIFEST, MK_LAUNCHCTL, MK_DRY_RUN, MK_LOG, MK_AGENTS_DIR.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
KS="${MK_KILLSWITCH:-$HERE/kill-switch.sh}"
MANIFEST="${MK_MANIFEST:-$HERE/cerebro-centro.manifest}"
LCTL="${MK_LAUNCHCTL:-launchctl}"
DRY="${MK_DRY_RUN:-0}"
LOG="${MK_LOG:-$HOME/.hermes/master-kill.log}"
AGENTS_DIR="${MK_AGENTS_DIR:-$HOME/Library/LaunchAgents}"
DOM="gui/$(id -u)"

ts() { date "+%Y-%m-%d %H:%M:%S"; }
run() { if [ "$DRY" = "1" ]; then echo "DRY: $*"; else "$@"; fi; }
log() { echo "$(ts) $*" >> "$LOG" 2>/dev/null || true; }
# labels del manifiesto: quita comentarios (#...) y recorta extremos; NO toca el whitespace
# interno (así un "mala label" con espacio lo rechaza valida_label, no se fusiona en "malalabel").
labels() { sed -e 's/#.*//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' "$MANIFEST" 2>/dev/null | grep -v '^$'; }
# Rechaza labels vacíos o con cualquier carácter fuera de [A-Za-z0-9._-] (incl. whitespace interno).
valida_label() { case "$1" in ''|*[!A-Za-z0-9._-]*) echo "error: label inválido en manifiesto ($1)" >&2; exit 2;; esac; }

# Carga LABELS una vez: exige manifiesto existente, >=1 label y todas válidas (si no, exit 2).
LABELS=""
cargar_labels() {
  [ -f "$MANIFEST" ] || { echo "error: manifiesto no encontrado ($MANIFEST)" >&2; exit 2; }
  LABELS="$(labels)"
  [ -n "$LABELS" ] || { echo "error: el manifiesto no declara ninguna label (¿truncado?)" >&2; exit 2; }
  # Validar CADA LÍNEA entera (preservando whitespace interno) ANTES del word-splitting de $LABELS;
  # así "mala label" se rechaza en vez de partirse en dos tokens válidos. El subshell del pipe
  # propaga el exit 2 de valida_label al proceso principal con `|| exit $?`.
  printf '%s\n' "$LABELS" | while IFS= read -r l; do valida_label "$l"; done || exit $?
}

# Toma una foto de `launchctl list`. LCTL_OUT = salida; LCTL_OK=0 si el comando fue bien.
LCTL_OUT=""; LCTL_OK=1
snapshot_lctl() { LCTL_OUT="$("$LCTL" list 2>/dev/null)"; LCTL_OK=$?; }
# ¿La label $1 está en la foto? Igualdad LITERAL por la última columna (no regex).
cargado() { printf '%s\n' "$LCTL_OUT" | awk -v l="$1" '$NF==l{f=1} END{exit f?0:1}'; }
# Invoca el kill-switch de Hermes propagando el modo dry; devuelve su rc.
hermes() { if [ "$DRY" = "1" ]; then KILL_DRY_RUN=1 "$KS" "$1"; else "$KS" "$1"; fi; }

case "${1:-status}" in
  on)
    cargar_labels
    ks_rc=0; hermes on || ks_rc=$?
    dis_fail=""
    for l in $LABELS; do
      run "$LCTL" bootout "$DOM/$l"
      run "$LCTL" disable "$DOM/$l" || dis_fail="$dis_fail $l"
    done
    log "ON — colapso solicitado (Hermes + $(printf '%s\n' "$LABELS" | awk 'END{print NR}') jobs)"
    if [ "$DRY" = "1" ]; then echo "master-kill ON (dry) — ordenado el colapso del centro"; exit 0; fi
    rc="$ks_rc"
    [ "$ks_rc" = "0" ] || echo "⚠ Hermes: el kill-switch NO confirmó el corte (rc=$ks_rc)" >&2
    # Un 'disable' fallido deja la puerta abierta a que un KeepAlive relance: cuéntalo como no-confirmado.
    [ -n "$dis_fail" ] && { echo "⚠ 'disable' falló (podría relanzarse):$dis_fail" >&2; rc=1; }
    # Verificación: dos tomas con pausa. Un launchctl que falla = NO confirmado (rc=1), nunca "ok".
    still=""
    for intento in 1 2; do
      [ "$intento" = "2" ] && sleep 1
      snapshot_lctl
      if [ "$LCTL_OK" != "0" ]; then echo "⚠ launchctl list falló — NO puedo confirmar el estado" >&2; rc=1; break; fi
      s=""
      for l in $LABELS; do cargado "$l" && s="$s $l"; done
      if [ -n "$s" ]; then still="$s"; rc=1; break; fi
    done
    [ -n "$still" ] && echo "⚠ siguen cargados:$still" >&2
    if [ "$rc" = "0" ]; then echo "master-kill ON — centro colapsado y VERIFICADO; reversible: cerebro-master-kill.sh off"
    else echo "✗ master-kill ON PARCIAL — el colapso NO quedó confirmado; revisa los avisos"; fi
    log "ON — rc=$rc"
    exit "$rc"
    ;;
  off)
    cargar_labels
    ks_rc=0; hermes off || ks_rc=$?
    for l in $LABELS; do
      run "$LCTL" enable "$DOM/$l"
      run "$LCTL" bootstrap "$DOM" "$AGENTS_DIR/$l.plist"
    done
    log "OFF — restauración solicitada"
    if [ "$DRY" = "1" ]; then echo "master-kill OFF (dry) — ordenada la restauración del centro"; exit 0; fi
    sleep 1   # dar margen a que launchctl refleje el estado
    rc="$ks_rc"
    [ "$ks_rc" = "0" ] || echo "⚠ Hermes: el kill-switch NO confirmó la restauración (rc=$ks_rc)" >&2
    snapshot_lctl
    if [ "$LCTL_OK" != "0" ]; then echo "⚠ launchctl list falló — NO puedo confirmar la restauración" >&2; rc=1
    else
      missing=""
      for l in $LABELS; do cargado "$l" || missing="$missing $l"; done
      [ -n "$missing" ] && { echo "⚠ NO cargados tras restaurar:$missing" >&2; rc=1; }
    fi
    if [ "$rc" = "0" ]; then echo "master-kill OFF — centro restaurado y VERIFICADO"
    else echo "✗ master-kill OFF PARCIAL — la restauración NO quedó confirmada; revisa los avisos"; fi
    log "OFF — rc=$rc"
    exit "$rc"
    ;;
  status)
    cargar_labels
    echo "== Hermes =="
    if [ "$DRY" = "1" ]; then echo "(dry, no comprobado)"; else hermes status; fi
    echo "== Jobs del centro (manifiesto) =="
    if [ "$DRY" = "1" ]; then
      for l in $LABELS; do echo "$l: (dry)"; done
    else
      snapshot_lctl
      if [ "$LCTL_OK" != "0" ]; then echo "(launchctl list falló — estado no confirmado)" >&2; exit 1; fi
      for l in $LABELS; do if cargado "$l"; then echo "$l: cargado"; else echo "$l: NO cargado"; fi; done
    fi
    ;;
  *)
    echo "uso: cerebro-master-kill.sh [on|off|status]  (MK_DRY_RUN=1 para simular)" >&2
    exit 2
    ;;
esac
