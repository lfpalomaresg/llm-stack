#!/bin/sh
# Tests de cerebro-master-kill.sh — interruptor MAESTRO del centro (Alma).
# Sin tocar launchctl, Hermes ni el VPS: kill-switch y launchctl van FALSEADOS, y todo en
# DRY salvo los tests de verificación (que usan un launchctl falso con salida controlada).
# Rojo-verde del R1 (master-kill). Falla con exit !=0 al primer error.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
MK="$HERE/cerebro-master-kill.sh"
TMP="$(mktemp -d)" || { echo "FAIL: mktemp -d"; exit 1; }
case "$TMP" in /tmp/*|/var/folders/*|/private/var/folders/*|/private/tmp/*) [ -d "$TMP" ] || { echo "FAIL: mktemp -d no dejó un directorio"; exit 1; } ;; *) echo "FAIL: mktemp -d devolvió una ruta no temporal: [$TMP]"; exit 1 ;; esac
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $1"; exit 1; }

# --- dobles de prueba ---
cat > "$TMP/fake-ks" <<'EOF'
#!/bin/sh
echo "FAKE-KS $1 (dry=${KILL_DRY_RUN:-0})"
[ -n "${FAKE_KS_LOG:-}" ] && echo "$1" >> "$FAKE_KS_LOG"
exit ${FAKE_KS_RC:-0}
EOF
chmod +x "$TMP/fake-ks"

cat > "$TMP/fake-lctl" <<'EOF'
#!/bin/sh
case "$1" in
  list) [ "${FAKE_LIST_FAIL:-0}" = 1 ] && exit 1; cat "$FAKE_LCTL_LIST" 2>/dev/null || true ;;
  print-disabled) [ "${FAKE_PD_FAIL:-0}" = 1 ] && exit 1
        echo "disabled services = {"; cat "${FAKE_LCTL_DISABLED:-/dev/null}" 2>/dev/null; echo "}" ;;
  *) [ -n "${FAKE_LCTL_LOG:-}" ] && echo "$*" >> "$FAKE_LCTL_LOG" ;;   # bootout/disable/enable/bootstrap: solo se anotan
esac
exit 0
EOF
chmod +x "$TMP/fake-lctl"

: > "$TMP/list_empty"                                   # nada cargado
printf -- '-\t0\ttest.job.one\n-\t0\ttest.job.two\n' > "$TMP/list_full"  # ambos cargados

cat > "$TMP/manifest" <<'EOF'
# manifiesto de prueba
test.job.one
test.job.two   # con comentario al lado
EOF

export MK_KILLSWITCH="$TMP/fake-ks" MK_LAUNCHCTL="$TMP/fake-lctl"
export MK_MANIFEST="$TMP/manifest" MK_LOG="$TMP/log" MK_AGENTS_DIR="$TMP/agents"
export MK_STATE="$TMP/estado-cargados" FAKE_LCTL_LOG="$TMP/lctl.log" FAKE_KS_LOG="$TMP/ks.log"

# 1) status (dry): lista Hermes y los dos jobs del manifiesto
out=$(MK_DRY_RUN=1 sh "$MK" status)
echo "$out" | grep -q "test.job.one" || fail "status deberia listar test.job.one ($out)"
echo "$out" | grep -q "test.job.two" || fail "status deberia listar test.job.two ($out)"

# 2) on (dry): ordena el kill-switch de Hermes Y el bootout de cada job; sale 0
out=$(MK_DRY_RUN=1 sh "$MK" on)
echo "$out" | grep -q "FAKE-KS on (dry=1)" || fail "on deberia invocar el kill-switch de Hermes en dry ($out)"
echo "$out" | grep -q "DRY: .*bootout gui/.*/test.job.one" || fail "on deberia ordenar bootout de job.one ($out)"
echo "$out" | grep -q "DRY: .*bootout gui/.*/test.job.two" || fail "on deberia ordenar bootout de job.two ($out)"
echo "$out" | grep -q "master-kill ON (dry)" || fail "on deberia confirmar ON dry ($out)"
MK_DRY_RUN=1 sh "$MK" on >/dev/null 2>&1; [ "$?" -eq 0 ] || fail "on dry deberia salir 0"

# 3) off (dry): ordena bootstrap de vuelta de cada job REGISTRADO; sale 0
printf 'test.job.one cargado habilitado\ntest.job.two cargado habilitado\n@fin\n' > "$MK_STATE"
out=$(MK_DRY_RUN=1 sh "$MK" off)
echo "$out" | grep -q "FAKE-KS off (dry=1)" || fail "off deberia invocar el kill-switch de Hermes en dry ($out)"
echo "$out" | grep -q "DRY: .*bootstrap gui/.*test.job.one.plist" || fail "off deberia ordenar bootstrap de job.one ($out)"
echo "$out" | grep -q "master-kill OFF (dry)" || fail "off deberia confirmar OFF dry ($out)"

# 4) argumento invalido => exit 2
sh "$MK" patata >/dev/null 2>&1; [ "$?" -eq 2 ] || fail "argumento invalido deberia dar exit 2"

# 5) manifiesto con label inyectado => exit 2, ANTES de tocar nada (anti-inyeccion)
printf 'buen.label\nmalo; rm -rf x\n' > "$TMP/manifest_bad"
MK_MANIFEST="$TMP/manifest_bad" MK_DRY_RUN=1 sh "$MK" on >/dev/null 2>&1
[ "$?" -eq 2 ] || fail "label con metacaracteres deberia dar exit 2"

# 6) manifiesto ausente => exit 2
MK_MANIFEST="$TMP/no_existe" sh "$MK" on >/dev/null 2>&1; [ "$?" -eq 2 ] || fail "manifiesto ausente deberia dar exit 2"

# 7) on REAL con jobs que SIGUEN cargados => PARCIAL, exit 1 (la verificacion lo caza)
out=$(FAKE_LCTL_LIST="$TMP/list_full" sh "$MK" on 2>&1); rc=$?
echo "$out" | grep -q "PARCIAL" || fail "on con jobs vivos deberia avisar PARCIAL ($out)"
[ "$rc" -eq 1 ] || fail "on con jobs vivos deberia salir 1 (rc=$rc)"

# 8) on REAL con todo abajo (y deshabilitado) => VERIFICADO, exit 0
printf '\t"test.job.one" => disabled\n\t"test.job.two" => disabled\n' > "$TMP/dis_ambos"
rm -f "$MK_STATE"
out=$(FAKE_LCTL_DISABLED="$TMP/dis_ambos" FAKE_LCTL_LIST="$TMP/list_empty" sh "$MK" on 2>&1); rc=$?
echo "$out" | grep -q "VERIFICADO" || fail "on con todo abajo deberia confirmar VERIFICADO ($out)"
[ "$rc" -eq 0 ] || fail "on con todo abajo deberia salir 0 (rc=$rc)"

# 9) on REAL con Hermes fallando (kill-switch rc!=0) => PARCIAL, exit 1 (honesto)
out=$(FAKE_LCTL_LIST="$TMP/list_empty" FAKE_KS_RC=1 sh "$MK" on 2>&1); rc=$?
echo "$out" | grep -q "PARCIAL" || fail "on con Hermes fallando deberia avisar PARCIAL ($out)"
[ "$rc" -eq 1 ] || fail "on con Hermes fallando deberia salir 1 (rc=$rc)"

# 10) on REAL con launchctl que FALLA la consulta => PARCIAL, exit 1 (no cuenta un fallo como "abajo")
out=$(MK_LAUNCHCTL=/usr/bin/false sh "$MK" on 2>&1); rc=$?
echo "$out" | grep -q "PARCIAL" || fail "on con launchctl que falla deberia avisar PARCIAL ($out)"
[ "$rc" -eq 1 ] || fail "on con launchctl que falla deberia salir 1 (rc=$rc)"

# 11) manifiesto con SOLO comentarios (cero labels) => exit 2 (no da 'colapsado' en vacío)
printf '# todo comentarios\n#   nada\n' > "$TMP/manifest_empty"
MK_MANIFEST="$TMP/manifest_empty" MK_DRY_RUN=1 sh "$MK" on >/dev/null 2>&1
[ "$?" -eq 2 ] || fail "manifiesto sin labels deberia dar exit 2"

# 12) label con whitespace INTERNO (typo) => exit 2 (no se fusiona en otra label)
printf 'buena.label\nmala label\n' > "$TMP/manifest_ws"
MK_MANIFEST="$TMP/manifest_ws" MK_DRY_RUN=1 sh "$MK" on >/dev/null 2>&1
[ "$?" -eq 2 ] || fail "label con whitespace interno deberia dar exit 2"

# --- 13/12: off restaura SOLO lo que estaba cargado antes del on ---
# 13) on REAL con solo job.one cargado: registra job.one (no job.two)
rm -f "$MK_STATE"; printf -- '-\t0\ttest.job.one\n' > "$TMP/list_one"
FAKE_LCTL_LIST="$TMP/list_one" sh "$MK" on >/dev/null 2>&1
grep -qx "test.job.one cargado habilitado" "$MK_STATE" || fail "on deberia registrar job.one como cargado ($(cat "$MK_STATE" 2>/dev/null))"
grep -qx "test.job.two descargado habilitado" "$MK_STATE" || fail "on deberia registrar job.two como descargado ($(cat "$MK_STATE" 2>/dev/null))"
cp "$MK_STATE" "$TMP/reg1"
# 14) un on repetido (todo ya abajo) NO pisa el registro
FAKE_LCTL_LIST="$TMP/list_empty" sh "$MK" on >/dev/null 2>&1
cmp -s "$MK_STATE" "$TMP/reg1" || fail "un on repetido no debe pisar el registro ($(cat "$MK_STATE" 2>/dev/null))"
# 15) off REAL: bootstrap SOLO de job.one; job.two (apagado a proposito) no se toca; verificado => rc 0 y registro borrado
: > "$FAKE_LCTL_LOG"
out=$(FAKE_LCTL_LIST="$TMP/list_one" sh "$MK" off 2>&1); rc=$?
grep -q "bootstrap .*test.job.one.plist" "$FAKE_LCTL_LOG" || fail "off deberia restaurar job.one ($(cat "$FAKE_LCTL_LOG"))"
grep -q "bootstrap .*test.job.two" "$FAKE_LCTL_LOG" && fail "off NO debe arrancar job.two, que estaba apagado ($(cat "$FAKE_LCTL_LOG"))"
[ "$rc" -eq 0 ] || fail "off con lo registrado cargado deberia salir 0 (rc=$rc, $out)"
[ -f "$MK_STATE" ] && fail "off verificado deberia borrar el registro"
# 16) off sin registro: no arranca nada, avisa y sale !=0 (no confirmado)
: > "$FAKE_LCTL_LOG"
out=$(FAKE_LCTL_LIST="$TMP/list_full" sh "$MK" off 2>&1); rc=$?
grep -q "bootstrap" "$FAKE_LCTL_LOG" && fail "off sin registro NO debe arrancar jobs ($(cat "$FAKE_LCTL_LOG"))"
echo "$out" | grep -q "sin registro" || fail "off sin registro deberia avisar ($out)"
[ "$rc" -ne 0 ] || fail "off sin registro deberia salir !=0"
# 17) registro manipulado con una label fuera del manifiesto => se ignora (no se arranca)
printf 'test.job.one cargado habilitado\nevil.job cargado habilitado\n@fin\n' > "$MK_STATE"; : > "$FAKE_LCTL_LOG"
FAKE_LCTL_LIST="$TMP/list_one" sh "$MK" off >/dev/null 2>&1
grep -q "evil.job" "$FAKE_LCTL_LOG" && fail "off no debe arrancar labels ajenas al manifiesto"
rm -f "$MK_STATE"

# --- careo infra r1 (13/12) ---
# 18) (nº12) off restaura el estado de HABILITADO exacto: job.two habilitado pero descargado antes
#     del on vuelve a quedar habilitado (sin arrancarlo); un job deshabilitado antes sigue igual.
rm -f "$MK_STATE"; printf '\t"test.job.two" => disabled\n' > "$TMP/dis_two"
FAKE_LCTL_LIST="$TMP/list_one" sh "$MK" on >/dev/null 2>&1          # job.two descargado y habilitado
: > "$FAKE_LCTL_LOG"
FAKE_LCTL_LIST="$TMP/list_one" sh "$MK" off >/dev/null 2>&1
grep -q "^enable gui/.*/test.job.two$" "$FAKE_LCTL_LOG" || fail "off deberia volver a habilitar job.two ($(cat "$FAKE_LCTL_LOG"))"
grep -q "bootstrap .*test.job.two" "$FAKE_LCTL_LOG" && fail "off no debe cargar job.two, que estaba descargado ($(cat "$FAKE_LCTL_LOG"))"
rm -f "$MK_STATE"
FAKE_LCTL_DISABLED="$TMP/dis_two" FAKE_LCTL_LIST="$TMP/list_one" sh "$MK" on >/dev/null 2>&1   # job.two deshabilitado
grep -qx "test.job.two descargado deshabilitado" "$MK_STATE" || fail "on deberia registrar job.two deshabilitado ($(cat "$MK_STATE"))"
: > "$FAKE_LCTL_LOG"
FAKE_LCTL_LIST="$TMP/list_one" sh "$MK" off >/dev/null 2>&1
grep -q "test.job.two" "$FAKE_LCTL_LOG" && fail "off no debe habilitar job.two, que estaba deshabilitado ($(cat "$FAKE_LCTL_LOG"))"
rm -f "$MK_STATE"
# 19) (nº6) si falla la captura (launchctl list o print-disabled), el registro queda INVÁLIDO:
#     un 2º on no lo pisa con el estado ya colapsado y off no arranca nada.
for modo in FAKE_LIST_FAIL FAKE_PD_FAIL; do
  rm -f "$MK_STATE"
  env "$modo=1" FAKE_LCTL_LIST="$TMP/list_full" sh "$MK" on >/dev/null 2>&1
  grep -q "^@invalido" "$MK_STATE" 2>/dev/null || fail "$modo en la captura deberia dejar registro inválido ($(cat "$MK_STATE" 2>/dev/null))"
  cp "$MK_STATE" "$TMP/reg-inv"
  FAKE_LCTL_LIST="$TMP/list_empty" sh "$MK" on >/dev/null 2>&1
  cmp -s "$MK_STATE" "$TMP/reg-inv" || fail "un 2º on no debe pisar un registro inválido con el estado colapsado ($(cat "$MK_STATE"))"
  : > "$FAKE_LCTL_LOG"
  out=$(FAKE_LCTL_LIST="$TMP/list_full" sh "$MK" off 2>&1); rc=$?
  grep -qE "bootstrap|^enable" "$FAKE_LCTL_LOG" && fail "off con registro inválido no debe arrancar jobs ($(cat "$FAKE_LCTL_LOG"))"
  echo "$out" | grep -q "INVÁLIDO" || fail "off con registro inválido deberia avisar ($out)"
  [ "$rc" -ne 0 ] || fail "off con registro inválido no puede salir 0"
done
rm -f "$MK_STATE"
# 20) (nº11) reintento coherente: Hermes se restaura (y su hijo cierra su ciclo) pero un job falla;
#     al reintentar, el hijo ya no tiene registro (rc!=0): el maestro NO lo vuelve a llamar porque
#     ya consta restaurado y verificado, y el reintento, con el job ya arriba, sale 0.
printf 'test.job.one cargado habilitado\n@fin\n' > "$MK_STATE"; : > "$FAKE_KS_LOG"
out=$(FAKE_LCTL_LIST="$TMP/list_empty" sh "$MK" off 2>&1); rc=$?
[ "$rc" -ne 0 ] || fail "off con job sin cargar deberia salir !=0 ($out)"
[ -f "$MK_STATE" ] || fail "off PARCIAL debe conservar el registro"
: > "$FAKE_KS_LOG"
out=$(FAKE_KS_RC=1 FAKE_LCTL_LIST="$TMP/list_one" sh "$MK" off 2>&1); rc=$?
[ "$rc" -eq 0 ] || fail "reintento de off con Hermes ya restaurado y el job arriba deberia salir 0 (rc=$rc, $out)"
grep -q "off" "$FAKE_KS_LOG" && fail "el reintento no debe volver a llamar al kill-switch ya restaurado ($(cat "$FAKE_KS_LOG"))"
[ -f "$MK_STATE" ] && fail "off verificado deberia borrar el registro"
# 20a) un nuevo `on` tras un off PARCIAL vuelve a cortar Hermes: la marca de «ya restaurado» se retira
printf 'test.job.one cargado habilitado\n@fin\n@hermes-restaurado\n' > "$MK_STATE"
FAKE_LCTL_LIST="$TMP/list_empty" sh "$MK" on >/dev/null 2>&1
grep -q "@hermes-restaurado" "$MK_STATE" && fail "on debe retirar la marca de Hermes restaurado ($(cat "$MK_STATE"))"
grep -qx "test.job.one cargado habilitado" "$MK_STATE" || fail "on debe conservar el registro original ($(cat "$MK_STATE"))"
: > "$FAKE_KS_LOG"; FAKE_LCTL_LIST="$TMP/list_one" sh "$MK" off >/dev/null 2>&1
grep -q "off" "$FAKE_KS_LOG" || fail "tras un nuevo on, off debe volver a llamar al kill-switch"
# 20b) si Hermes NO se restauró en el 1er intento, el reintento SÍ vuelve a llamarlo
printf 'test.job.one cargado habilitado\n@fin\n' > "$MK_STATE"
FAKE_KS_RC=1 FAKE_LCTL_LIST="$TMP/list_one" sh "$MK" off >/dev/null 2>&1
: > "$FAKE_KS_LOG"
FAKE_LCTL_LIST="$TMP/list_one" sh "$MK" off >/dev/null 2>&1
grep -q "off" "$FAKE_KS_LOG" || fail "si Hermes no se restauró, el reintento debe volver a llamar al kill-switch"
rm -f "$MK_STATE"

# --- careo infra r2 ---
# 21) (nº6) captura inválida: on colapsa, pero NO dice VERIFICADO y sale !=0
rm -f "$MK_STATE"
out=$(FAKE_PD_FAIL=1 FAKE_LCTL_LIST="$TMP/list_empty" sh "$MK" on 2>&1); rc=$?
grep -q "^@invalido" "$MK_STATE" || fail "captura fallida deberia dejar registro inválido"
[ "$rc" -ne 0 ] || fail "on con captura inválida no puede salir 0 ($out)"
echo "$out" | grep -qE "VERIFICADO|reversible" && fail "on con captura inválida no puede decir VERIFICADO/reversible ($out)"
# 21b) registro inválido conservado + todo abajo y deshabilitado: tampoco es VERIFICADO
out=$(FAKE_LCTL_DISABLED="$TMP/dis_ambos" FAKE_LCTL_LIST="$TMP/list_empty" sh "$MK" on 2>&1); rc=$?
[ "$rc" -ne 0 ] || fail "on con registro inválido conservado no puede salir 0 ($out)"
rm -f "$MK_STATE"
# 22) (alto 2) on: un job que sigue HABILITADO tras el disable => PARCIAL
out=$(FAKE_LCTL_LIST="$TMP/list_empty" sh "$MK" on 2>&1); rc=$?
[ "$rc" -ne 0 ] || fail "on con jobs aún habilitados no puede salir 0 ($out)"
echo "$out" | grep -q "habilitado" || fail "on deberia decir qué sigue habilitado ($out)"
rm -f "$MK_STATE"
# 22b) (alto 2) off: un job que debía quedar deshabilitado y quedó habilitado => PARCIAL
printf 'test.job.one cargado habilitado\ntest.job.two descargado deshabilitado\n@fin\n' > "$MK_STATE"
out=$(FAKE_LCTL_LIST="$TMP/list_one" sh "$MK" off 2>&1); rc=$?     # print-disabled vacío: job.two habilitado
[ "$rc" -ne 0 ] || fail "off con job.two habilitado (debía quedar deshabilitado) no puede salir 0 ($out)"
[ -f "$MK_STATE" ] || fail "off PARCIAL debe conservar el registro"
out=$(FAKE_LCTL_DISABLED="$TMP/dis_two" FAKE_LCTL_LIST="$TMP/list_one" sh "$MK" off 2>&1); rc=$?
[ "$rc" -eq 0 ] || fail "off con el habilitado exacto deberia salir 0 (rc=$rc, $out)"
# 23) (alto 3) si un on nuevo no puede retirar @hermes-restaurado, aborta ANTES de cortar nada
mkdir -p "$TMP/stdir"; printf 'test.job.one cargado habilitado\n@fin\n@hermes-restaurado\n' > "$TMP/stdir/estado"
chmod 500 "$TMP/stdir"; : > "$FAKE_KS_LOG"; : > "$FAKE_LCTL_LOG"
out=$(MK_STATE="$TMP/stdir/estado" FAKE_LCTL_LIST="$TMP/list_one" sh "$MK" on 2>&1); rc=$?
chmod 700 "$TMP/stdir"
[ "$rc" -ne 0 ] || fail "on sin poder retirar la marca deberia salir !=0 ($out)"
grep -q "on" "$FAKE_KS_LOG" && fail "on sin poder retirar la marca no debe cortar Hermes ($(cat "$FAKE_KS_LOG"))"
grep -q "bootout" "$FAKE_LCTL_LOG" && fail "on sin poder retirar la marca no debe cortar jobs ($(cat "$FAKE_LCTL_LOG"))"

# --- R8 (14/12): careo r3, alto ---
# 24) off con todo restaurado pero SIN poder borrar el registro: no anuncia éxito (el próximo on
#     reutilizaría la captura vieja), lo dice, y el reintento no vuelve a llamar al kill-switch.
mkdir -p "$TMP/stdir2"; printf 'test.job.one cargado habilitado\n@fin\n' > "$TMP/stdir2/estado"
chmod 500 "$TMP/stdir2"; : > "$FAKE_KS_LOG"
out=$(MK_STATE="$TMP/stdir2/estado" FAKE_LCTL_LIST="$TMP/list_one" sh "$MK" off 2>&1); rc=$?
chmod 700 "$TMP/stdir2"
[ -f "$TMP/stdir2/estado" ] || fail "precondición: el registro debía seguir ahí"
[ "$rc" -ne 0 ] || fail "off sin poder borrar el registro no puede salir 0 ($out)"
echo "$out" | grep -q "VERIFICADO" && fail "off sin borrar el registro no puede decir VERIFICADO ($out)"
echo "$out" | grep -q "registro" || fail "off deberia decir que no pudo borrar el registro ($out)"
grep -q "^@hermes-restaurado" "$TMP/stdir2/estado" || fail "con Hermes ya restaurado, el registro deberia marcarlo para el reintento ($(cat "$TMP/stdir2/estado"))"
: > "$FAKE_KS_LOG"
out=$(MK_STATE="$TMP/stdir2/estado" FAKE_LCTL_LIST="$TMP/list_one" sh "$MK" off 2>&1); rc=$?
[ "$rc" -eq 0 ] || fail "reintento de off con el registro ya borrable deberia salir 0 (rc=$rc, $out)"
grep -q "off" "$FAKE_KS_LOG" && fail "el reintento no debe volver a llamar al kill-switch ya restaurado"
[ -f "$TMP/stdir2/estado" ] && fail "el reintento verificado deberia borrar el registro"

# 30) (19/12) el despertar por voz de Mía abre el micro: el pánico general también lo baja
grep -q '^com\.luisfran\.mia-despertar\b' "$(dirname "$0")/cerebro-centro.manifest" \
  || fail "com.luisfran.mia-despertar deberia estar en cerebro-centro.manifest"

echo "OK — 30/30 master-kill"
