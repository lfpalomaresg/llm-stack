#!/bin/sh
# Tests de cerebro-master-kill.sh — interruptor MAESTRO del centro (Alma).
# Sin tocar launchctl, Hermes ni el VPS: kill-switch y launchctl van FALSEADOS, y todo en
# DRY salvo los tests de verificación (que usan un launchctl falso con salida controlada).
# Rojo-verde del R1 (master-kill). Falla con exit !=0 al primer error.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
MK="$HERE/cerebro-master-kill.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $1"; exit 1; }

# --- dobles de prueba ---
cat > "$TMP/fake-ks" <<'EOF'
#!/bin/sh
echo "FAKE-KS $1 (dry=${KILL_DRY_RUN:-0})"
exit ${FAKE_KS_RC:-0}
EOF
chmod +x "$TMP/fake-ks"

cat > "$TMP/fake-lctl" <<'EOF'
#!/bin/sh
case "$1" in
  list) cat "$FAKE_LCTL_LIST" 2>/dev/null || true ;;
  *) : ;;   # bootout/disable/enable/bootstrap: no-op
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

# 3) off (dry): ordena bootstrap de vuelta de cada job; sale 0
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

# 8) on REAL con todo abajo => VERIFICADO, exit 0
out=$(FAKE_LCTL_LIST="$TMP/list_empty" sh "$MK" on 2>&1); rc=$?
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

echo "OK — 12/12 master-kill"
