#!/usr/bin/env bash
# Tests de vision-local.py — guardan contra la rotura del 09/09 (default apuntando a un
# modelo ciego) y contra un alias de visión que salga del Mac.
# 1) ESTÁTICO (siempre corre): el default del script es local-vision, y ese alias apunta
#    en litellm.config.yaml a un backend LOCAL (localhost:1234), acotado a SU bloque.
# 2) VIVO (si LiteLLM sirve local-vision): imagen generada con un '7' → la respuesta debe
#    contener 7. Stack caído → exit 3 (estático OK, vivo SALTADO: no es un verde completo).
# Códigos: 0 todo verde · 1 fallos · 3 estático verde con el vivo saltado.
set -euo pipefail
LL="$(cd "$(dirname "$0")" && pwd)"   # el checkout del propio test, no la instalación del usuario
fallos=0
ok(){ echo "✅ $1"; }; ko(){ echo "❌ $1"; fallos=$((fallos+1)); }

# ── 1a: default del script = local-vision ──
DEF=$(grep -o 'os.environ.get("MODEL", "[^"]*")' "$LL/vision-local.py" | sed 's/.*", "\(.*\)")/\1/')
[ "$DEF" = "local-vision" ] && ok "default del script es local-vision" \
  || ko "default del script es '$DEF' (esperado local-vision — ¿regresión del 09/09?)"

# ── 1b: api_base de local-vision, acotado a SU bloque (hasta el siguiente model_name) ──
BASE=$(python3 - "$LL/litellm.config.yaml" <<'EOF'
import sys, re
txt = open(sys.argv[1]).read()
m = re.search(r'model_name:\s*local-vision\n(.*?)(?=\n\s*-\s*model_name:|\Z)', txt, re.S)
if not m:
    print("AUSENTE"); raise SystemExit
b = re.search(r'api_base:\s*(\S+)', m.group(1))
print(b.group(1) if b else "SIN_API_BASE")
EOF
)
case "$BASE" in
  http://localhost:*|http://127.0.0.1:*) ok "alias local-vision apunta a backend local ($BASE)";;
  AUSENTE) ko "alias local-vision NO está en litellm.config.yaml";;
  SIN_API_BASE) ko "el bloque local-vision no declara api_base";;
  *) ko "alias local-vision apunta FUERA del Mac: $BASE";;
esac

# ── 2: llamada viva — la respuesta debe contener el 7 de la imagen ──
if curl -sf -m 3 http://localhost:4000/v1/models -H 'Authorization: Bearer x' 2>/dev/null | grep -q local-vision; then
  IMG=$(mktemp -d)/t.png
  "$LL/.venv/bin/python3" -c "
from PIL import Image, ImageDraw
im = Image.new('RGB',(200,100),'white'); ImageDraw.Draw(im).text((90,40),'7',fill='black')
im.save('$IMG')"
  SALIDA=$("$LL/.venv/bin/python3" "$LL/vision-local.py" "¿Qué número ves? Responde solo el número." "$IMG" 2>/dev/null || true)
  if printf '%s' "$SALIDA" | grep -q "7"; then
    ok "llamada viva: local-vision LEYÓ la imagen (respondió el 7)"
  else
    ko "llamada viva: la respuesta no contiene el 7 esperado ('$(printf '%s' "$SALIDA" | grep -v '^$' | head -1 | cut -c1-60)')"
  fi
  echo "fallos=$fallos"; [ $fallos -eq 0 ]
else
  echo "⚠️  stack sin local-vision servido: pata viva SALTADA"
  echo "fallos=$fallos"
  [ $fallos -eq 0 ] && exit 3 || exit 1
fi
