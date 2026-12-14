#!/bin/sh
# cerebro-master-kill.sh — interruptor MAESTRO del centro (Alma, R1).
# Colapsa de golpe TODA la superficie autónoma declarada y lo VERIFICA:
#   1) Hermes (Mac + VPS) delegando en kill-switch.sh (que ya lo corta y lo comprueba).
#   2) Los jobs launchd del MANIFIESTO (cerebro-centro.manifest): los actores autónomos.
# Tras actuar comprueba el ESTADO REAL (dos tomas con pausa, por si un KeepAlive relanza) y
# sale !=0 con mensaje honesto si algo sigue vivo O si no se pudo confirmar (launchctl falla =
# NO confirmado, nunca "ok"). NO toca infraestructura (servidor LLM, backups) salvo que esté en
# el manifiesto. `on` REGISTRA, antes de colapsar y una sola vez por ciclo, el estado de cada job
# del manifiesto (MK_STATE): `<label> <cargado|descargado> <habilitado|deshabilitado>` y `@fin`.
# `off` restaura EXACTAMENTE eso: vuelve a habilitar solo los que estaban habilitados y a cargar
# solo los que estaban cargados; lo que el operador tenía apagado a propósito sigue apagado (13/12).
# Si la captura falla (launchctl list/print-disabled), el registro queda marcado `@invalido`: un
# segundo `on` no lo pisa y `off` no arranca ningún job. Sin registro, igual (rc!=0 y aviso).
# Reintento de `off` (careo infra r1, nº11): si Hermes ya se restauró y verificó en un intento
# anterior (`@hermes-restaurado` en el registro), no se vuelve a llamar al kill-switch, cuyo
# propio registro ya se cerró.
# Reversible. El manifiesto lo ratifica el operador. Ver AI_OS cerebro-modelo-estelar.
#
# Uso:  cerebro-master-kill.sh [on|off|status]    MK_DRY_RUN=1 simula sin tocar nada.
# Overrides (tests): MK_KILLSWITCH, MK_MANIFEST, MK_LAUNCHCTL, MK_DRY_RUN, MK_LOG, MK_AGENTS_DIR, MK_STATE.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
KS="${MK_KILLSWITCH:-$HERE/kill-switch.sh}"
MANIFEST="${MK_MANIFEST:-$HERE/cerebro-centro.manifest}"
LCTL="${MK_LAUNCHCTL:-launchctl}"
DRY="${MK_DRY_RUN:-0}"
LOG="${MK_LOG:-$HOME/.hermes/master-kill.log}"
AGENTS_DIR="${MK_AGENTS_DIR:-$HOME/Library/LaunchAgents}"
STATE="${MK_STATE:-$HOME/.hermes/master-kill.cargados}"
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
# ¿Está deshabilitada la label $1 en la foto de print-disabled? (ausente = habilitada)
PD_OUT=""; PD_OK=1
snapshot_pd() { PD_OUT="$("$LCTL" print-disabled "$DOM" 2>/dev/null)"; PD_OK=$?; }
deshabilitado() { printf '%s\n' "$PD_OUT" | awk -F'"' -v l="$1" '$2==l && $0 ~ /=>[[:space:]]*(disabled|true)/ {f=1} END{exit f?0:1}'; }
# Registra el estado de cada label del manifiesto ANTES del colapso. Un registro previo NO se
# pisa (un `on` repetido con todo ya abajo borraría lo que hay que restaurar). Si launchctl
# falla, se escribe un registro INVÁLIDO (que tampoco se pisa): off no arrancará nada.
registra_cargados() {
  if [ -f "$STATE" ]; then
    echo "(registro previo conservado: $STATE)"
    # Hermes se vuelve a cortar: la marca de «ya restaurado» de un off parcial deja de valer.
    if [ "$DRY" != "1" ] && grep -q '^@hermes-restaurado' "$STATE" 2>/dev/null; then
      # Si no se puede retirar, se ABORTA antes de cortar nada (r2, alto 3): con la marca obsoleta el
      # siguiente off se saltaría a Hermes y daría el centro por restaurado con Hermes cortado.
      if ! { grep -v '^@hermes-restaurado' "$STATE" > "$STATE.tmp.$$" 2>/dev/null && mv -f "$STATE.tmp.$$" "$STATE"; } \
         || grep -q '^@hermes-restaurado' "$STATE" 2>/dev/null; then
        rm -f "$STATE.tmp.$$" 2>/dev/null
        echo "✗ no pude retirar la marca @hermes-restaurado de $STATE: NO corto nada (arregla el registro y repite)" >&2
        log "ON — abortado: marca @hermes-restaurado no retirable"
        exit 1
      fi
    fi
    return 0
  fi
  if [ "$DRY" = "1" ]; then echo "DRY: registraría en $STATE el estado (cargado/habilitado) de los jobs del manifiesto"; return 0; fi
  mkdir -p "$(dirname "$STATE")" 2>/dev/null
  snapshot_lctl; snapshot_pd
  if [ "$LCTL_OK" != "0" ] || [ "$PD_OK" != "0" ]; then
    echo "⚠ launchctl falló al registrar el estado previo — registro INVÁLIDO: off no arrancará ningún job" >&2
    { [ "$LCTL_OK" = "0" ] || echo "@invalido launchctl-list"; [ "$PD_OK" = "0" ] || echo "@invalido launchctl-print-disabled"; echo "@fin"; } \
      > "$STATE" 2>/dev/null || echo "⚠ no pude escribir el registro ($STATE)" >&2
    return 0
  fi
  { for l in $LABELS; do
      if cargado "$l"; then c=cargado; else c=descargado; fi
      if deshabilitado "$l"; then h=deshabilitado; else h=habilitado; fi
      echo "$l $c $h"
    done; echo "@fin"; } > "$STATE" 2>/dev/null \
    || echo "⚠ no pude escribir el registro de jobs ($STATE)" >&2
}
# Lee el registro: solo labels que SIGUEN en el manifiesto (una línea ajena se ignora).
# REG_OK=1 si es válido y completo; HABILITAR / CARGAR / CARGADO_DESHAB = qué restaurar.
REG_OK=0; REG_MOTIVO=""; HABILITAR=""; CARGAR=""; CARGADO_DESHAB=""; DESHAB=""; HERMES_YA=0
lee_restaurar() {
  [ -f "$STATE" ] || { REG_MOTIVO="sin registro de jobs ($STATE)"; return 0; }
  fin=0; inval=""
  while read -r r c h resto; do
    case "$r" in
      @fin) fin=1; continue ;;
      @invalido) inval="$inval $c"; continue ;;
      @hermes-restaurado) HERMES_YA=1; continue ;;
      "") continue ;;
    esac
    for l in $LABELS; do
      [ "$r" = "$l" ] || continue
      case "$c $h" in
        "cargado habilitado") HABILITAR="$HABILITAR $l"; CARGAR="$CARGAR $l" ;;
        "descargado habilitado") HABILITAR="$HABILITAR $l" ;;
        "cargado deshabilitado") CARGAR="$CARGAR $l"; CARGADO_DESHAB="$CARGADO_DESHAB $l"; DESHAB="$DESHAB $l" ;;
        "descargado deshabilitado") DESHAB="$DESHAB $l" ;;
        *) inval="$inval $l" ;;
      esac
    done
  done < "$STATE"
  [ "$fin" = "1" ] || inval="$inval incompleto"
  if [ -n "$inval" ]; then REG_MOTIVO="registro INVÁLIDO ($STATE:$inval)"; return 0; fi
  REG_OK=1
}
en_lista() { for x in $2; do [ "$x" = "$1" ] && return 0; done; return 1; }

case "${1:-status}" in
  on)
    cargar_labels
    registra_cargados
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
    # Deshabilitados de verdad (r2, alto 2): un disable fallido dejaría el job volver al iniciar sesión.
    snapshot_pd
    if [ "$PD_OK" != "0" ]; then echo "⚠ launchctl print-disabled falló — NO puedo confirmar que estén deshabilitados" >&2; rc=1
    else
      hab=""; for l in $LABELS; do deshabilitado "$l" || hab="$hab $l"; done
      [ -n "$hab" ] && { echo "⚠ siguen habilitados (volverían al iniciar sesión):$hab" >&2; rc=1; }
    fi
    # Sin un registro válido el colapso puede estar hecho, pero NO es reversible de forma automática (r2 nº6).
    lee_restaurar
    [ "$REG_OK" = "1" ] || { echo "⚠ $REG_MOTIVO: off NO podrá restaurar automáticamente" >&2; rc=1; }
    if [ "$rc" = "0" ]; then echo "master-kill ON — centro colapsado y VERIFICADO; reversible: cerebro-master-kill.sh off"
    else echo "✗ master-kill ON PARCIAL — el colapso NO quedó confirmado; revisa los avisos"; fi
    log "ON — rc=$rc"
    exit "$rc"
    ;;
  off)
    cargar_labels
    lee_restaurar
    ks_rc=0
    if [ "$HERMES_YA" = "1" ]; then
      echo "(Hermes ya restaurado y verificado en un intento anterior: no se vuelve a llamar al kill-switch)"
    else
      hermes off || ks_rc=$?
    fi
    if [ "$REG_OK" != "1" ]; then
      echo "⚠ $REG_MOTIVO: NO arranco ningún job; revisa a mano cuáles deben ir" >&2
      HABILITAR=""; CARGAR=""; CARGADO_DESHAB=""; DESHAB=""
    fi
    for l in $LABELS; do
      en_lista "$l" "$HABILITAR" && run "$LCTL" enable "$DOM/$l"
      if en_lista "$l" "$CARGAR"; then
        # Cargado pero deshabilitado antes del on: launchd no carga un job deshabilitado; se
        # habilita para cargarlo y se vuelve a deshabilitar (estado exacto).
        en_lista "$l" "$CARGADO_DESHAB" && run "$LCTL" enable "$DOM/$l"
        run "$LCTL" bootstrap "$DOM" "$AGENTS_DIR/$l.plist"
        en_lista "$l" "$CARGADO_DESHAB" && run "$LCTL" disable "$DOM/$l"
      fi
    done
    log "OFF — restauración solicitada"
    if [ "$DRY" = "1" ]; then echo "master-kill OFF (dry) — ordenada la restauración del centro"; exit 0; fi
    sleep 1   # dar margen a que launchctl refleje el estado
    rc="$ks_rc"
    [ "$REG_OK" = "1" ] || rc=1
    [ "$ks_rc" = "0" ] || echo "⚠ Hermes: el kill-switch NO confirmó la restauración (rc=$ks_rc)" >&2
    snapshot_lctl; snapshot_pd
    if [ "$LCTL_OK" != "0" ] || [ "$PD_OK" != "0" ]; then echo "⚠ launchctl falló — NO puedo confirmar la restauración" >&2; rc=1
    else
      missing=""; nohab=""
      for l in $CARGAR; do cargado "$l" || missing="$missing $l"; done
      for l in $HABILITAR; do deshabilitado "$l" && nohab="$nohab $l"; done
      sihab=""; for l in $DESHAB; do deshabilitado "$l" || sihab="$sihab $l"; done
      [ -n "$missing" ] && { echo "⚠ NO cargados tras restaurar:$missing" >&2; rc=1; }
      [ -n "$nohab" ] && { echo "⚠ siguen deshabilitados tras restaurar:$nohab" >&2; rc=1; }
      [ -n "$sihab" ] && { echo "⚠ quedaron habilitados y estaban deshabilitados:$sihab" >&2; rc=1; }
    fi
    # Ciclo cerrado: el registro tiene que desaparecer DE VERDAD (careo r3, alto). Si queda, el
    # próximo `on` lo conservaría (captura vieja) y un `off` posterior restauraría un estado equivocado.
    if [ "$rc" = "0" ]; then
      p="$(dirname "$STATE")"
      if ! rm -f "$STATE" 2>/dev/null || { [ -d "$p" ] && ! [ -x "$p" ]; } || [ -e "$STATE" ] || [ -L "$STATE" ]; then
        echo "⚠ no pude borrar el registro de jobs ($STATE): bórralo a mano; si queda, el próximo on reutilizaría esta captura vieja" >&2
        rc=1
      fi
    fi
    if [ "$rc" != "0" ] && [ "$ks_rc" = "0" ] && [ "$HERMES_YA" = "0" ] && [ -f "$STATE" ]; then
      echo "@hermes-restaurado" >> "$STATE"   # el reintento no vuelve a llamar al kill-switch (nº11)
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
