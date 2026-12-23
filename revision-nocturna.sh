#!/bin/bash
# revision-nocturna.sh — revisión diaria del sistema con modelos LOCALES (coste 0).
#
# Lanzado por LaunchAgent com.luisfran.revision-nocturna (04:15, diario).
# Filosofía:
#   1. Recogida DETERMINISTA y barata (sin LLM): stack-doctor, RAM, logs, git, drift,
#      LaunchAgents, disco. Si esto ya dice mucho, el modelo solo tiene que priorizar.
#   2. Análisis con un AGENTE LOCAL de opencode (agent `revision-nocturna`, solo lectura,
#      sin MCP), en este orden según RAM libre: local-general → local-worker → local-fast.
#      Nunca nube, nunca coste, nunca descarga de modelos.
#   3. Informe en ~/llm-stack/informes/nocturno/AAAA-MM-DD.md + ULTIMO.md (symlink).
#
# Guardarraíles (lecciones del stack):
#   · Si LM Studio o LiteLLM no responden → se registra y se sale (NO se arranca nada).
#   · Lock propio (no el global /tmp/llm-stack.lock: no bloqueamos a stack.sh/enrutar).
#   · Si la RAM está ocupada por otro modelo (típico Muse con ttl 600 s) se reintenta
#     con espera, nunca se descarga a la fuerza ni se "arregla" nada.
#   · El agente corre con shell/edit/subagent DENEGADOS: solo lee. No toca el sistema.
#
# Uso manual:  ~/llm-stack/revision-nocturna.sh            (run completo)
#              SOLO_RECOGIDA=1 ~/llm-stack/revision-nocturna.sh   (solo digest, sin LLM)
set -u

STACK="$HOME/llm-stack"
STATE="$HOME/.local/state/revision-nocturna"
OUTDIR="$STACK/informes/nocturno"
LOCKDIR="$HOME/.cache/llm-stack/revision-nocturna.lock"
FECHA="$(date +%Y-%m-%d)"
SELLO="$(date +%Y%m%d-%H%M)"
DIGEST="$STATE/digest-$SELLO.md"
LOG="$STATE/revision-nocturna.log"

export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export LANG=es_ES.UTF-8

# OJO: ~/.local/bin/opencode es la CLI ANTIGUA (1.18.30) y no entiende --archived.
# La que usa el harness es ~/.opencode/bin/opencode (v2.5.x). Se elige explícitamente.
OPENCODE_BIN="$HOME/.opencode/bin/opencode"
[ -x "$OPENCODE_BIN" ] || OPENCODE_BIN="$(command -v opencode)"

mkdir -p "$STATE" "$OUTDIR" "$(dirname "$LOCKDIR")"

# shellcheck source=/dev/null
source "$STACK/lock.sh"
if ! llm_lock_adquirir "$LOCKDIR" 5; then
  echo "[$SELLO] SKIP: otra revisión en curso (lock ocupado)" >>"$LOG"
  exit 0
fi
trap 'llm_lock_soltar "$LOCKDIR"' EXIT INT TERM

log() { printf '%s\n' "$*" | tee -a "$LOG"; }

# Mantener el Mac despierto mientras dure la revisión (máx. 40 min).
caffeinate -i -t 2400 >/dev/null 2>&1 &
CAFFEINATE_PID=$!
trap 'kill "$CAFFEINATE_PID" 2>/dev/null; llm_lock_soltar "$LOCKDIR"' EXIT INT TERM

log "=== $SELLO arranque ==="

# ── 0. Guardarraíles de servicio ─────────────────────────────────────────────
lms_vivo() { curl -sf --max-time 5 http://127.0.0.1:1234/api/v0/models >/dev/null 2>&1; }
litellm_vivo() { curl -sf --max-time 5 http://127.0.0.1:4000/v1/models >/dev/null 2>&1; }

if ! lms_vivo; then
  log "SKIP: LM Studio no responde en :1234 (no se arranca nada por diseño)"
  exit 0
fi
if ! litellm_vivo; then
  log "SKIP: LiteLLM no responde en :4000"
  exit 0
fi

# ── 1. Recogida determinista ────────────────────────────────────────────────
seccion() { printf '\n## %s\n' "$1" >>"$DIGEST"; }

{
  echo "# Digest del sistema — $FECHA $(date +%H:%M)"
  echo
  echo "Mac M4 Max 36 GB · uptime: $(uptime | sed 's/.*up //;s/,.*//')"
} >"$DIGEST"

seccion "stack-doctor"
"$STACK/bin/timeout" 150 python3 "$STACK/stack-doctor.py" 2>&1 | tail -20 >>"$DIGEST"

seccion "RAM y modelos cargados"
echo '```' >>"$DIGEST"
echo "swap: $(sysctl -n vm.swapusage)" >>"$DIGEST"
python3 - <<'PY' >>"$DIGEST" 2>&1
import subprocess, re
vm = subprocess.run(["vm_stat"], capture_output=True, text=True).stdout
m = dict(re.findall(r"^([^:]+):\s+(\d+)", vm, re.M))
pages = {k.strip(): int(v) for k, v in m.items()}
free = (pages.get("Pages free", 0) + pages.get("Pages inactive", 0)) * 16384 / 1e9
print(f"RAM disponible aprox (free+inactive): {free:.1f} GB de 36 GB")
PY
curl -s --max-time 5 http://127.0.0.1:1234/api/v0/models | python3 -c '
import sys, json
d = json.load(sys.stdin)
for m in d.get("data", []):
    if m.get("state") == "loaded":
        print("cargado:", m.get("id"), "|", m.get("type"))
' >>"$DIGEST" 2>&1
echo '```' >>"$DIGEST"

seccion "Copias de seguridad (restic → Oracle SFTP + B2)"
python3 - <<'PY' >>"$DIGEST" 2>&1
import datetime, os, pathlib, subprocess
estado = pathlib.Path.home() / ".local/state/oracle-staging"
hoy = datetime.date.today()
for nombre, etiqueta in [("restic.last-ok", "Oracle drive"),
                         ("restic-personal.last-ok", "Oracle personal"),
                         ("restic-b2.last-ok", "B2 (copia)")]:
    f = estado / nombre
    if not f.exists():
        print(f"{etiqueta:<18} SIN MARCA ({nombre} no existe)")
        continue
    txt = f.read_text().strip()
    try:
        dias = (hoy - datetime.date.fromisoformat(txt)).days
    except ValueError:
        print(f"{etiqueta:<18} marca ilegible: {txt!r}")
        continue
    aviso = " ← ANTIGUA (>1 día)" if dias > 1 else ""
    print(f"{etiqueta:<18} última OK: {txt} ({dias} d){aviso}")
aviso = estado / "aviso-restic.txt"
if aviso.exists():
    print("AVISO ACTIVO:", aviso.read_text().strip()[:300])
try:
    r = subprocess.run(["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=6", "oracle-staging", "true"],
                       timeout=15, capture_output=True)
    print("servidor oracle-staging: alcanzable" if r.returncode == 0 else "servidor oracle-staging: NO responde (Tailscale/red)")
except Exception:
    print("servidor oracle-staging: NO responde (timeout)")
PY

seccion "Disco"
df -h / /System/Volumes/Data 2>/dev/null | awk 'NR==1 || /\//' | tail -2 >>"$DIGEST"

seccion "LaunchAgents propios con salida != 0 (última ejecución)"
echo '```' >>"$DIGEST"
launchctl list 2>/dev/null | awk 'NR>1 && $2 != 0 && $2 != "-" && $2 != -15 && $3 ~ /^(com\.luisfran|com\.luispalomares|com\.blindbeds|ai\.hermes)\./ {printf "%-45s estado=%-7s ultimo_pid=%s\n", $3, $2, $1}' | head -20 >>"$DIGEST"
[ "$(launchctl list 2>/dev/null | awk 'NR>1 && $2 != 0 && $2 != "-" && $3 ~ /^(com\.luisfran|com\.luispalomares|com\.blindbeds|ai\.hermes)\./' | wc -l | tr -d ' ')" = "0" ] && echo "(ninguno)" >>"$DIGEST"
echo '```' >>"$DIGEST"

seccion "Errores en logs (últimas ~36 h, 40 líneas máx.)"
AYER="$(date -v-1d +%Y-%m-%d)"
HOY="$(date +%Y-%m-%d)"
{
  echo '```'
  find "$HOME/.local/state" "$HOME/Library/Logs" -maxdepth 3 -type f \
    \( -name "*.log" -o -name "*.err" \) -mtime -2 -size -20M 2>/dev/null \
    | xargs -I{} stat -f "%m %N" {} 2>/dev/null | sort -rn | head -20 | cut -d' ' -f2- | while read -r f; do
    hits=$(tail -c 400000 "$f" 2>/dev/null | grep -E "$AYER|$HOY" \
      | grep -iE "error|traceback|fallo|failed|fatal|exception|unable to" \
      | grep -viE "\[info\]|0 error|no error|errors?:? *0" \
      | awk 'length($0) < 600' | tail -3)
    [ -n "$hits" ] && printf '%s:\n%s\n' "${f/#$HOME/~}" "$hits"
  done
  echo '```'
} >>"$DIGEST" 2>&1

seccion "Repos (sucio / sin subir)"
echo '```' >>"$DIGEST"
python3 - <<'PY' >>"$DIGEST" 2>&1
import os, subprocess
from pathlib import Path
home = Path.home()
repos = [home/"llm-stack", home/"sistema", home/"iamasters-os", home/"claude_workspace/AI_OS"]
def g(repo, *args, t=12):
    try:
        out = subprocess.run(["git", "-C", str(repo), "-c", "core.fsmonitor=false", *args],
                             capture_output=True, text=True, timeout=t)
        return out.stdout
    except Exception:
        return None
for r in repos:
    if not (r/".git").exists():
        continue
    etiqueta = str(r).replace(str(home), "~")
    status = g(r, "status", "--porcelain", "--untracked-files=normal")
    ahead = g(r, "log", "--oneline", "@{u}..")
    rama = g(r, "rev-parse", "--abbrev-ref", "HEAD", t=8)
    if status is None or rama is None:
        print(f"{etiqueta:<40} TIMEOUT (git lento: ¿Drive/symlink?)")
        continue
    sucio = len([l for l in status.splitlines() if l.strip()])
    sin_subir = "?" if ahead is None else len([l for l in ahead.splitlines() if l.strip()])
    print(f"{etiqueta:<40} rama={rama.strip():<26} cambios={sucio:<3} sin_subir={sin_subir}")
PY
echo '```' >>"$DIGEST"

seccion "Higiene del stack"
{
  echo '```'
  echo "alias en LiteLLM: $(grep -c 'model_name:' "$STACK/litellm.config.yaml")"
  "$STACK/.venv/bin/python" "$STACK/gen-opencode-models.py" --check 2>&1 | tail -2
  echo ".bak en ~/.config/opencode: $(find "$HOME/.config/opencode" -maxdepth 1 -name '*.bak*' 2>/dev/null | wc -l | tr -d ' ')"
  echo "ficheros >200 MB en state/logs (modelos y venvs excluidos):"
  find "$HOME/.local/state" "$HOME/Library/Logs" -maxdepth 3 -type f -size +200M 2>/dev/null | head -10 | sed "s|$HOME|~|"
  echo '```'
} >>"$DIGEST" 2>&1

seccion "Pendientes (AI_OS, si Drive montado)"
if [ -f "$HOME/claude_workspace/AI_OS/PENDING_MAC.md" ]; then
  echo "PENDING_MAC.md: $(grep -cE '^[-*] ' "$HOME/claude_workspace/AI_OS/PENDING_MAC.md" 2>/dev/null) viñetas · modificado $(stat -f '%Sm' -t '%Y-%m-%d' "$HOME/claude_workspace/AI_OS/PENDING_MAC.md")" >>"$DIGEST"
else
  echo "Drive no montado o sin PENDING_MAC.md" >>"$DIGEST"
fi

seccion "Informes recientes"
recientes=()
for f in "$OUTDIR"/[0-9][0-9][0-9][0-9]-*.md; do
  [ -e "$f" ] && recientes+=("$(basename "$f")")
done
if [ "${#recientes[@]}" -gt 0 ]; then
  printf '%s\n' "${recientes[@]}" | sort -r | head -5 >>"$DIGEST"
else
  echo "(ninguno)" >>"$DIGEST"
fi

log "digest: $DIGEST ($(wc -l <"$DIGEST" | tr -d ' ') líneas)"

if [ "${SOLO_RECOGIDA:-0}" = "1" ]; then
  log "SOLO_RECOGIDA=1 → fin sin LLM"
  exit 0
fi

# ── 2. Elección de modelo local según RAM disponible ────────────────────────
ram_libre_gb() {
  python3 - <<'PY'
import subprocess, re
vm = subprocess.run(["vm_stat"], capture_output=True, text=True).stdout
m = dict(re.findall(r"^([^:]+):\s+(\d+)", vm, re.M))
p = {k.strip(): int(v) for k, v in m.items()}
print(int((p.get("Pages free", 0) + p.get("Pages inactive", 0)) * 16384 / 1e9))
PY
}

cargado() {
  curl -s --max-time 5 http://127.0.0.1:1234/api/v0/models | python3 -c '
import sys, json
d = json.load(sys.stdin)
print(" ".join(m.get("id","") for m in d.get("data", []) if m.get("state") == "loaded"))
' 2>/dev/null
}

elegir_modelo() {
  # $1 = permitir degradar al residente (solo en el último intento)
  local permite_fast="${1:-0}" libre; libre=$(ram_libre_gb)
  if [ "$libre" -ge 14 ]; then echo "local-general"; return 0; fi   # gpt-oss-20b (~11 GB)
  if [ "$libre" -ge 9 ];  then echo "local-worker";  return 0; fi   # MiMo 9B (~7 GB)
  if [ "$permite_fast" = "1" ]; then
    case " $(cargado) " in
      *" qwen3.5-9b-mlx "*) echo "local-fast"; return 0 ;;
    esac
  fi
  return 1
}

INFORME="$OUTDIR/$FECHA.md"
MODELO=""
if [ -n "${MODELO_FORZADO:-}" ]; then
  MODELO="$MODELO_FORZADO"   # uso manual/testing: salta la selección por RAM
else
  for intento in 1 2 3; do
    permite_fast=0; [ "$intento" -eq 3 ] && permite_fast=1
    if MODELO=$(elegir_modelo "$permite_fast"); then break; fi
    MODELO=""
    if [ "$intento" -lt 3 ]; then
      log "RAM insuficiente para un modelo con criterio (libre $(ram_libre_gb) GB) — espera 600 s (ttl de modelos JIT) [intento $intento/3]"
      sleep 600
    fi
  done
fi
if [ -z "$MODELO" ]; then
  log "SKIP: sin RAM para ningún modelo local tras 3 intentos. Digest guardado en $DIGEST"
  exit 0
fi
[ -n "${MODELO_FORZADO:-}" ] && MODELO="$MODELO_FORZADO"   # uso manual/testing
[ -n "${MODELO_FORZADO:-}" ] && MODELO="$MODELO_FORZADO"   # uso manual/testing
log "modelo elegido: $MODELO (RAM libre $(ram_libre_gb) GB)"

# El servidor de opencode no es un servidor de modelos: si está caído, se levanta.
if ! "$OPENCODE_BIN" service status >/dev/null 2>&1; then
  "$OPENCODE_BIN" service start >/dev/null 2>&1 || true
  sleep 5
fi

PROMPT="Eres el revisor nocturno del sistema del operador (Mac, stack LLM local).
Lee el digest de esta noche: $DIGEST

Produce un informe en MARKDOWN, en español, con EXACTAMENTE estas secciones:

## TL;DR
3 líneas máximo con lo que de verdad importa esta noche.

## Hallazgos
Tabla: | # | Severidad (CRÍTICO/IMPORTANTE/MENOR) | Qué | Evidencia del digest |
Solo lo que se sostenga con datos del digest. Si algo es sospecha, dilo como sospecha.

## Mejoras propuestas
3-6 propuestas concretas, ordenadas por (impacto / esfuerzo). Cada una con:
qué se hace, por qué, riesgo, y cómo se verifica. Si hay alternativas, a/b/c con recomendación.

## Requiere OK del operador
Lista corta de lo que NO debe hacerse sin permiso (coste, producción, borrados, datos de clientes).

## Ruido descartado
Qué avisos del digest son falsos positivos o no merecen acción (y por qué).

Reglas:
- Eres de SOLO LECTURA: no modifiques ficheros ni ejecutes comandos que cambien el sistema.
- No propongas descargar modelos, arrancar servidores ni gastar dinero.
- Si el digest no trae un dato que necesitas, escribe 'no consta' en vez de inventarlo.
- Sé breve: el operador lee esto por la mañana en 2 minutos."

log "lanzando agente local ($MODELO)…"
SALIDA_JSON="$STATE/salida-$SELLO.json"
SALIDA="$STATE/salida-$SELLO.md"
if "$STACK/bin/timeout" 1500 "$OPENCODE_BIN" run --archived --format json --agent revision-nocturna \
     -m "llm-stack/$MODELO" --title "revisión nocturna $FECHA" "$PROMPT" >"$SALIDA_JSON" 2>"$STATE/err-$SELLO.log"; then
  RC=0
else
  RC=$?
fi

# Extraer el texto del asistente (eventos JSON: nos quedamos con part.type == "text").
python3 - "$SALIDA_JSON" "$SALIDA" <<'PY'
import json, sys
entrada, salida = sys.argv[1], sys.argv[2]
textos, coste, tokens = [], 0.0, 0
for linea in open(entrada, encoding="utf-8", errors="replace"):
    linea = linea.strip()
    if not linea:
        continue
    try:
        ev = json.loads(linea)
    except json.JSONDecodeError:
        continue
    parte = ev.get("part") or {}
    if ev.get("type") == "text" and parte.get("type") == "text":
        textos.append(parte.get("text", ""))
    if ev.get("type") == "step_finish":
        coste += float(parte.get("cost") or 0)
        tokens += int((parte.get("tokens") or {}).get("input") or 0)
texto = "\n\n".join(t for t in textos if t.strip()).strip()
open(salida, "w", encoding="utf-8").write(texto + ("\n" if texto else ""))
print(f"texto={len(texto)} chars · coste={coste:.4f} · tokens_entrada={tokens}")
PY
log "agente rc=$RC ($(wc -l <"$SALIDA" | tr -d ' ') líneas de informe · $(tail -1 "$STATE"/err-"$SELLO".log 2>/dev/null | head -c 120))"

# ── 3. Publicación del informe ──────────────────────────────────────────────
{
  echo "# Revisión nocturna — $FECHA"
  echo
  echo "_Modelo local: \`$MODELO\` · digest: $(basename "$DIGEST") · generado $(date '+%Y-%m-%d %H:%M') · coste 0_"
  echo
  if [ "$RC" -ne 0 ] || [ ! -s "$SALIDA" ]; then
    echo "> [!warning] El agente local falló (rc=$RC). Abajo queda el digest en crudo."
    echo
    echo '```'
    cat "$DIGEST"
    echo '```'
    cp "$DIGEST" "$STATE/fallo-$SELLO.digest.md"
  else
    cat "$SALIDA"
    echo
    echo "---"
    echo
    echo "<details><summary>Digest completo (determinista)</summary>"
    echo
    cat "$DIGEST"
    echo
    echo "</details>"
  fi
} >"$INFORME"

ln -sfn "$INFORME" "$OUTDIR/ULTIMO.md"
# Retención: 30 días (informes y artefactos de estado)
find "$OUTDIR" -maxdepth 1 -name '20*.md' -mtime +30 -delete 2>/dev/null
find "$STATE" -maxdepth 1 \( -name 'digest-*.md' -o -name 'salida-*' -o -name 'err-*.log' -o -name 'fallo-*' \) -mtime +30 -delete 2>/dev/null

# Resumen de una línea para la rutina de la mañana
{
  echo "$FECHA $(date +%H:%M) · $MODELO · rc=$RC · $INFORME"
  awk '/^## TL;DR/{f=1;next} f&&/^## /{exit} f&&NF' "$INFORME" | head -4
} >"$STATE/ultimo.txt"

# Si hay algo CRÍTICO, avisar en INBOX de AI_OS (solo si Drive está montado)
if grep -q "CRÍTICO" "$INFORME" 2>/dev/null && [ -d "$HOME/claude_workspace/AI_OS/INBOX" ]; then
  cp "$INFORME" "$HOME/claude_workspace/AI_OS/INBOX/revision-nocturna-$FECHA.md"
  log "CRÍTICO detectado → copiado a AI_OS/INBOX"
fi

log "informe: $INFORME"
log "=== fin ==="
