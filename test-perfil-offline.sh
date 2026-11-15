#!/bin/zsh
# Test del modo OFFLINE (15/11/2026): sin internet ni nube. Nex residente a 32k sin TTL, LiteLLM
# con litellm.offline.yaml (solo alias de LM Studio) elegido por el marcador ~/llm-stack/.modo-offline,
# reinicio de LiteLLM vía launchctl kickstart (KeepAlive) y `agente` no toca la RAM mientras dure.
# Uso: zsh ~/llm-stack/test-perfil-offline.sh   (lms y launchctl FALSOS en PATH, no toca la RAM real)
set -u
TMP=$(mktemp -d) || { print "ROJO: mktemp falló, el test no puede montarse"; exit 99; }
[[ -n "$TMP" && -d "$TMP" ]] || { print "ROJO: sin directorio temporal"; exit 99; }   # careo 17/10
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" || exit 99
cat > "$TMP/bin/lms" <<'EOF'
#!/usr/bin/env python3
import json, os, sys
st, log = os.environ["FAKE_LMS_STATE"], os.environ["FAKE_LMS_LOG"]
models = json.load(open(st)) if os.path.exists(st) else []
a = sys.argv[1:]
open(log, "a").write(" ".join(a) + "\n")
GB = 1024**3
SIZES = {"nex-n2-mini-local": 20.42*GB, "mimo-v2.6-distill-qwen-9b-optiq": 7.12*GB, "deepseek/deepseek-r1-0528-qwen3-8b": 4.62*GB}
def save(): json.dump(models, open(st, "w"))
if a[:2] == ["ps", "--json"]:
    print(json.dumps(models))
elif a[:1] == ["unload"]:
    models = [m for m in models if m["identifier"] != a[1]]; save()
elif a[:1] == ["load"]:
    name = a[1]
    ctx = int(a[a.index("--context-length") + 1])
    ttl = int(a[a.index("--ttl") + 1]) * 1000 if "--ttl" in a else None   # sin --ttl = sin caducidad
    size = SIZES.get(name, 6*GB)
    if sum(m["sizeBytes"] for m in models) + size > 34*GB:   # guardarraíl simulado
        print("Error: insufficient system resources", file=sys.stderr); sys.exit(1)
    models.append({"type": "llm", "identifier": name, "modelKey": name,
                   "sizeBytes": size, "contextLength": ctx, "ttlMs": ttl}); save()
EOF
chmod +x "$TMP/bin/lms"

# Modelos del stack leídos del propio stack.sh (FAST puede depender de WORKER)
eval "$(grep -E '^(WORKER|GENERAL|FAST)=' ~/llm-stack/stack.sh)"
# ── Falsos: launchctl reinicia el "LiteLLM" con el modo que marque el marcador (como el daemon),
# curl responde /v1/models según ese modo y litellm solo registra con qué config arrancó.
cat > "$TMP/bin/launchctl" <<'EOS'
#!/bin/sh
echo "$*" >> "$FAKE_LAUNCHCTL_LOG"
[ -n "${FAKE_KICKSTART_FALLA:-}" ] && exit 1
# FAKE_KICKSTART_FALLA_DESDE=n: las llamadas n, n+1… fallan (la 1ª puede ir bien)
if [ -n "${FAKE_KICKSTART_FALLA_DESDE:-}" ] && [ "$(grep -c '^kickstart' "$FAKE_LAUNCHCTL_LOG")" -ge "$FAKE_KICKSTART_FALLA_DESDE" ]; then exit 1; fi
[ -n "${FAKE_LITELLM_ATASCADO:-}" ] && exit 0
# FAKE_LITELLM_ATASCADO_EN: el LiteLLM arranca pero no responde (verificación expira);
# con FAKE_ATASCO_UNA_VEZ solo le pasa en el primer reinicio
if [ -n "${FAKE_LITELLM_ATASCADO_EN:-}" ]; then
  if [ -z "${FAKE_ATASCO_UNA_VEZ:-}" ] || [ "$(grep -c '^kickstart' "$FAKE_LAUNCHCTL_LOG")" -le 1 ]; then
    echo colgado > "$FAKE_LITELLM_MODO"; exit 0
  fi
fi
if [ -f "$LLM_STACK_OFFLINE_FLAG" ]; then echo offline > "$FAKE_LITELLM_MODO"; else echo online > "$FAKE_LITELLM_MODO"; fi
EOS
cat > "$TMP/bin/curl" <<'EOS'
#!/bin/sh
[ -f "$FAKE_LITELLM_MODO" ] || exit 7
case "$(cat "$FAKE_LITELLM_MODO")" in
  colgado) exit 7 ;;
  offline) echo '{"data":[{"id":"local-general"},{"id":"local-fast"}]}' ;;
  *)       echo '{"data":[{"id":"local-general"},{"id":"cloud-agentic"}]}' ;;
esac
EOS
cat > "$TMP/bin/fakegen" <<'EOS'
#!/bin/sh
# $1 = config online · $2 = salida offline (válida, como la del generador real)
[ -n "${FAKEGEN_FALLA:-}" ] && exit 3
printf 'model_list:\n- model_name: local-general\n' > "$2"
EOS
cat > "$TMP/bin/fakelitellm" <<'EOS'
#!/bin/sh
echo "$*" >> "$FAKE_LITELLM_ARGS"
EOS
chmod +x "$TMP/bin/launchctl" "$TMP/bin/curl" "$TMP/bin/fakegen" "$TMP/bin/fakelitellm"

fallos=0
_m() {  # $1 id · $2 GB · $3 ctx · $4 ttlMs (o null) · $5 status
  print -r -- "{\"type\":\"llm\",\"identifier\":\"$1\",\"modelKey\":\"$1\",\"sizeBytes\":$(( $2 * 1073741824 )),\"contextLength\":$3,\"ttlMs\":$4,\"status\":\"${5:-idle}\"}"
}
EXP=$(_m "$FAST" 6 32768 null)
WRK=$(_m "$WORKER" 7 32768 1800000)
NEX_RES=$(_m "$GENERAL" 20 32768 null)
NEX_OCUPADO=$(_m "$GENERAL" 20 32768 1800000 processing)
mkdir -p "$TMP/flagdir"
FLAG="$TMP/flagdir/.modo-offline"; OFFCFG="$TMP/litellm.offline.yaml"
_estado() {  # $1 = RAM · $2 = modo actual del LiteLLM falso (def. online)
  print -r -- "$1" > "$TMP/state.json"; : > "$TMP/lms.log"; : > "$TMP/launchctl.log"; : > "$TMP/litellm.args"
  print -r -- "${2:-online}" > "$TMP/litellm.modo"
}
_ids() { python3 -c 'import json,sys; print(" ".join(sorted(m["identifier"] for m in json.load(open(sys.argv[1])))))' "$TMP/state.json"; }
_campo() { python3 -c 'import json,sys; m=[m for m in json.load(open(sys.argv[1])) if m["identifier"]==sys.argv[2]]; print(m[0].get(sys.argv[3]) if m else "AUSENTE")' "$TMP/state.json" "$1" "$2"; }
_hay() { [[ -f "$1" ]] && print si || print no; }
_run() {  # $1 = subcomando · resto = asignaciones de entorno extra
  local sub="$1"; shift
  env PATH="$TMP/bin:$PATH" FAKE_LMS_STATE="$TMP/state.json" FAKE_LMS_LOG="$TMP/lms.log" \
      FAKE_LAUNCHCTL_LOG="$TMP/launchctl.log" FAKE_LITELLM_MODO="$TMP/litellm.modo" FAKE_LITELLM_ARGS="$TMP/litellm.args" \
      LLM_STACK_LOCKDIR="$TMP/lock" VOICEBOX_PIDFILE="$TMP/sin-voz.pid" \
      LLM_STACK_OFFLINE_FLAG="$FLAG" LLM_STACK_CFG_OFFLINE="$OFFCFG" LLM_STACK_GEN_OFFLINE="$TMP/bin/fakegen" \
      LLM_STACK_ESPERA_LITELLM=2 LLM_STACK_LITELLM_URL="http://falso" LLM_STACK_LITELLM="$TMP/bin/fakelitellm" \
      LLM_STACK_PIDFILE="$TMP/litellm.pid" LLM_STACK_LOG="$TMP/litellm.log" \
      "$@" zsh ~/llm-stack/stack.sh "$sub" > "$TMP/out" 2>&1
  print $?
}
_check() {  # $1 descripción · $2 obtenido · $3 esperado
  if [[ "$2" == "$3" ]]; then print "  ✅ $1"
  else print "  ❌ $1 — esperado [$3], obtenido [$2]"; fallos=$((fallos + 1)); fi
}

print "1) Sin marcador: modo online con la config de siempre"
rm -f "$FLAG" "$OFFCFG"; _estado "[]"; rc=$(_run modo)
_check "exit 0" "$rc" "0"
_check "dice online" "$(head -1 "$TMP/out")" "online $HOME/llm-stack/litellm.config.yaml"

print "2) offline con el explorador residente: Nex residente, marcador, config generada, LiteLLM verificado"
_estado "[$EXP]"; rc=$(_run offline)
_check "exit 0" "$rc" "0"
_check "solo Nex en RAM" "$(_ids)" "$GENERAL"
_check "Nex a 32k" "$(_campo "$GENERAL" contextLength)" "32768"
_check "Nex sin caducidad" "$(_campo "$GENERAL" ttlMs)" "None"
_check "marcador creado" "$(_hay "$FLAG")" "si"
_check "config offline generada" "$([[ -s "$OFFCFG" ]] && print si || print no)" "si"
_check "reinicia LiteLLM vía launchd" "$(grep -c "^kickstart -k gui/$(id -u)/com.luisfran.llm-stack$" "$TMP/launchctl.log")" "1"
_check "LiteLLM sirve offline" "$(cat "$TMP/litellm.modo")" "offline"

print "3) Con marcador: modo offline con la config offline"
_estado "[$NEX_RES]" offline; rc=$(_run modo)
_check "dice offline" "$(head -1 "$TMP/out")" "offline $OFFCFG"

print "4) agente/general/ligero en modo offline: no tocan la RAM"
for p in agente general ligero; do
  _estado "[$NEX_RES]" offline; rc=$(_run $p)
  _check "$p: exit 0" "$rc" "0"
  _check "$p: 0 cargas y 0 descargas" "$(grep -cE '^(load|unload) ' "$TMP/lms.log")" "0"
  _check "$p: avisa del modo offline" "$(grep -c 'offline' "$TMP/out")" "1"
done

print "5) online: quita el marcador, LiteLLM verificado online y vuelve a AGENTE (Nex ocioso fuera)"
_estado "[$NEX_RES]" offline; rc=$(_run online)
_check "exit 0" "$rc" "0"
_check "marcador borrado" "$(_hay "$FLAG")" "no"
_check "LiteLLM sirve online" "$(cat "$TMP/litellm.modo")" "online"
_check "explorador residente, Nex fuera" "$(_ids)" "$FAST"

print "6) offline con Voicebox vivo: se niega (nunca 2 grandes)"
rm -f "$FLAG"; _estado "[$EXP]"; sleep 300 & VPID=$!; print $VPID > "$TMP/voz.pid"
rc=$(_run offline VOICEBOX_PIDFILE="$TMP/voz.pid" VOICEBOX_PATRON="sleep")
kill $VPID 2>/dev/null
_check "exit 6" "$rc" "6"
_check "sin marcador" "$(_hay "$FLAG")" "no"
_check "RAM intacta" "$(_ids)" "$FAST"

print "7) offline si falla el generador: no conmuta"
rm -f "$FLAG" "$OFFCFG"; _estado "[$EXP]"; rc=$(_run offline FAKEGEN_FALLA=1)
_check "exit distinto de 0" "$([[ "$rc" != 0 ]] && print fallo || print ok)" "fallo"
_check "sin marcador" "$(_hay "$FLAG")" "no"
_check "sin kickstart" "$(grep -c kickstart "$TMP/launchctl.log")" "0"
_check "RAM intacta" "$(_ids)" "$FAST"

print "8) offline si falla el kickstart: marcador retirado, exit 1 (careo: no anunciar un modo falso)"
rm -f "$FLAG"; _estado "[$EXP]"; rc=$(_run offline FAKE_KICKSTART_FALLA=1)
_check "exit 1" "$rc" "1"
_check "marcador retirado" "$(_hay "$FLAG")" "no"
_check "no anuncia OFFLINE activo" "$(grep -c 'Modo OFFLINE activo' "$TMP/out")" "0"

print "9) offline si LiteLLM no cambia de modo (atascado): marcador retirado, exit 1"
rm -f "$FLAG"; _estado "[$EXP]"; rc=$(_run offline FAKE_LITELLM_ATASCADO=1)
_check "exit 1" "$rc" "1"
_check "marcador retirado" "$(_hay "$FLAG")" "no"

print "9b) LiteLLM atascado en offline y el reinicio de vuelta FALLA: no afirma estar online"
rm -f "$FLAG"; _estado "[$EXP]"; rc=$(_run offline FAKE_LITELLM_ATASCADO_EN=offline FAKE_KICKSTART_FALLA_DESDE=2)
_check "exit 1" "$rc" "1"
_check "marcador retirado" "$(_hay "$FLAG")" "no"
_check "no afirma modo online" "$(grep -c 'modo online' "$TMP/out")" "0"
_check "avisa de estado incierto" "$(grep -c 'ESTADO INCIERTO' "$TMP/out")" "1"

print "9c) LiteLLM atascado en offline y la vuelta SÍ funciona: lo dice"
rm -f "$FLAG"; _estado "[$EXP]"; rc=$(_run offline FAKE_LITELLM_ATASCADO_EN=offline FAKE_ATASCO_UNA_VEZ=1)
_check "exit 1" "$rc" "1"
_check "LiteLLM de vuelta online" "$(cat "$TMP/litellm.modo")" "online"
_check "confirma vuelta a online" "$(grep -c 'LiteLLM de vuelta en modo online' "$TMP/out")" "1"

print "10) offline con Nex respondiendo: se niega, no lo corta"
rm -f "$FLAG"; _estado "[$NEX_OCUPADO]"; rc=$(_run offline)
_check "exit 5" "$rc" "5"
_check "0 descargas" "$(grep -c '^unload ' "$TMP/lms.log")" "0"
_check "sin marcador" "$(_hay "$FLAG")" "no"

print "11) offline con el worker cargado (JIT): también lo descarga"
rm -f "$FLAG"; _estado "[$EXP,$WRK]"; rc=$(_run offline)
_check "exit 0" "$rc" "0"
_check "solo Nex en RAM" "$(_ids)" "$GENERAL"

print "12) offline si no se puede crear el marcador: exit 1 sin reiniciar LiteLLM"
rm -f "$FLAG"; _estado "[$EXP]"; chmod 555 "$TMP/flagdir"; rc=$(_run offline); chmod 755 "$TMP/flagdir"
_check "exit 1" "$rc" "1"
_check "sin kickstart" "$(grep -c kickstart "$TMP/launchctl.log")" "0"

print "13) online si falla el kickstart: exit 1 y no toca la RAM"
touch "$FLAG"; _estado "[$NEX_RES]" offline; rc=$(_run online FAKE_KICKSTART_FALLA=1)
_check "exit 1" "$rc" "1"
_check "Nex intacto" "$(_ids)" "$GENERAL"
_check "0 cargas y 0 descargas" "$(grep -cE '^(load|unload) ' "$TMP/lms.log")" "0"

print "14) daemon con marcador y RAM vacía (reinicio del Mac): Nex residente y LiteLLM con la config offline"
touch "$FLAG"; printf 'model_list:\n- model_name: local-general\n' > "$OFFCFG"; _estado "[]"
rc=$(_run daemon EXPLORADOR_EN_FRIO=0)
_check "exit 0" "$rc" "0"
_check "Nex cargado" "$(_ids)" "$GENERAL"
_check "Nex sin caducidad" "$(_campo "$GENERAL" ttlMs)" "None"
_check "LiteLLM con la config offline" "$(grep -c -- "--config $OFFCFG " "$TMP/litellm.args")" "1"

print "15) daemon con marcador, sin config y generador roto: FALLO CERRADO (no arranca online)"
touch "$FLAG"; rm -f "$OFFCFG"; _estado "[]"
rc=$(_run daemon EXPLORADOR_EN_FRIO=0 FAKEGEN_FALLA=1)
_check "exit distinto de 0" "$([[ "$rc" != 0 ]] && print fallo || print ok)" "fallo"
_check "LiteLLM NO arrancado" "$(wc -l < "$TMP/litellm.args" | tr -d ' ')" "0"

print "16) daemon con marcador y sin config: la regenera y arranca offline"
touch "$FLAG"; rm -f "$OFFCFG"; _estado "[]"
rc=$(_run daemon EXPLORADOR_EN_FRIO=0)
_check "exit 0" "$rc" "0"
_check "config regenerada" "$([[ -s "$OFFCFG" ]] && print si || print no)" "si"
_check "LiteLLM con la config offline" "$(grep -c -- "--config $OFFCFG " "$TMP/litellm.args")" "1"

print "17) daemon sin marcador: config online, como siempre"
rm -f "$FLAG"; _estado "[]"
rc=$(_run daemon EXPLORADOR_EN_FRIO=0)
_check "LiteLLM con la config online" "$(grep -c -- "--config $HOME/llm-stack/litellm.config.yaml " "$TMP/litellm.args")" "1"
_check "RAM sin tocar (EXPLORADOR_EN_FRIO=0)" "$(_ids)" ""

(( fallos == 0 )) && print "\nVERDE: 0 fallos" || print "\nROJO: $fallos fallo(s)"
exit $fallos
