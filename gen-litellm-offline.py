#!/Users/pifanmac/llm-stack/.venv/bin/python
"""Genera litellm.offline.yaml a partir de litellm.config.yaml (15/11/2026).

Modo OFFLINE (sin internet ni nube): solo los alias que sirve LM Studio en :1234. Así LiteLLM
no intenta salir a ningún proveedor y cualquier cliente que pida un alias cloud recibe un
error inmediato y visible (modelo inexistente), no un cuelgue esperando a la red.
Se regenera en cada `stack.sh offline`: la fuente de verdad sigue siendo litellm.config.yaml.
Uso: gen-litellm-offline.py <config online> <salida offline>
"""
import os
import pathlib
import sys
import tempfile
from urllib.parse import urlsplit

import yaml


HOSTS_LOCALES = {"localhost", "127.0.0.1", "::1"}


def es_local(entrada):
    """Solo LM Studio de ESTE Mac: host de loopback y puerto exacto 1234 (careo Codex 15/11:
    antes valía cualquier api_base que contuviera ':1234', p. ej. remoto:1234 o :12345)."""
    base = str(entrada.get("litellm_params", {}).get("api_base", ""))
    try:
        url = urlsplit(base)
        return url.scheme in ("http", "https") and url.hostname in HOSTS_LOCALES and url.port == 1234
    except ValueError:
        return False


def main():
    if len(sys.argv) != 3:
        print(__doc__, file=sys.stderr)
        return 2
    origen, destino = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
    try:
        cfg = yaml.safe_load(origen.read_text())
    except (OSError, yaml.YAMLError) as e:
        print(f"ERROR: no puedo leer {origen}: {e}", file=sys.stderr)
        return 1
    locales = [m for m in (cfg or {}).get("model_list", []) if es_local(m)]
    if not locales:
        print(f"ERROR: {origen} no tiene ningún alias local (:1234); no genero nada", file=sys.stderr)
        return 1
    salida = {"model_list": locales}
    if "litellm_settings" in cfg:
        salida["litellm_settings"] = cfg["litellm_settings"]
    texto = ("# GENERADO por gen-litellm-offline.py desde litellm.config.yaml — no editar a mano.\n"
             "# Modo OFFLINE: solo alias de LM Studio (:1234). Activar: stack.sh offline · salir: stack.sh online\n"
             + yaml.safe_dump(salida, sort_keys=False, allow_unicode=True))
    # Escritura atómica: nunca dejar una config a medias donde LiteLLM pueda leerla.
    fd, tmp = tempfile.mkstemp(dir=destino.parent, prefix=".offline-", suffix=".yaml")
    with os.fdopen(fd, "w") as f:
        f.write(texto)
    os.replace(tmp, destino)
    print(f"{destino}: {len(locales)} alias locales")
    return 0


if __name__ == "__main__":
    sys.exit(main())
