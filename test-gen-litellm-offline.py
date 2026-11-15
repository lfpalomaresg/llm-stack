#!/usr/bin/env python3
"""Test de gen-litellm-offline.py (15/11/2026).

La config offline debe contener SOLO los alias servidos por LM Studio (:1234), conservar
litellm_settings (callbacks de registro de uso incluidos) y no mencionar ninguna clave ni
proveedor de nube. Si la entrada no tiene ningún alias local, falla sin escribir nada.
Uso: ~/llm-stack/.venv/bin/python ~/llm-stack/test-gen-litellm-offline.py
"""
import pathlib
import subprocess
import sys
import tempfile

import yaml

AQUI = pathlib.Path(__file__).resolve().parent
GEN = AQUI / "gen-litellm-offline.py"
REAL = AQUI / "litellm.config.yaml"
fallos = 0


def check(desc, obtenido, esperado):
    global fallos
    if obtenido == esperado:
        print(f"  ✅ {desc}")
    else:
        print(f"  ❌ {desc} — esperado [{esperado}], obtenido [{obtenido}]")
        fallos += 1


def gen(entrada, salida):
    return subprocess.run([sys.executable, str(GEN), str(entrada), str(salida)],
                          capture_output=True, text=True)


with tempfile.TemporaryDirectory() as tmp:
    tmp = pathlib.Path(tmp)
    real = yaml.safe_load(REAL.read_text())
    locales = sorted(m["model_name"] for m in real["model_list"]
                     if ":1234" in str(m["litellm_params"].get("api_base", "")))

    print("1) Sobre la config real")
    out = tmp / "offline.yaml"
    r = gen(REAL, out)
    check("exit 0", r.returncode, 0)
    off = yaml.safe_load(out.read_text()) if out.exists() else {}
    check("solo los alias locales", sorted(m["model_name"] for m in off.get("model_list", [])), locales)
    check("hay al menos el orquestador local", "local-general" in locales, True)
    texto = out.read_text() if out.exists() else ""
    check("sin claves ni proveedores de nube",
          [p for p in ("OPENROUTER", "OPENAI_API_KEY", "openrouter/", ":4010") if p in texto], [])
    check("litellm_settings intacto", off.get("litellm_settings"), real.get("litellm_settings"))
    check("cabecera de fichero generado", texto.startswith("# GENERADO"), True)

    print("2) Entrada sin ningún alias local: falla y no escribe")
    solo_nube = tmp / "nube.yaml"
    solo_nube.write_text(yaml.safe_dump({"model_list": [
        {"model_name": "cloud-x", "litellm_params": {"model": "openrouter/x", "api_key": "os.environ/OPENROUTER_API_KEY"}}]}))
    out2 = tmp / "no.yaml"
    r = gen(solo_nube, out2)
    check("exit distinto de 0", r.returncode != 0, True)
    check("no crea la salida", out2.exists(), False)

    print("3) Una salida previa válida no se corrompe si la entrada es inválida")
    out.write_text("# anterior\n")
    r = gen(tmp / "no-existe.yaml", out)
    check("exit distinto de 0", r.returncode != 0, True)
    check("salida previa intacta", out.read_text(), "# anterior\n")

    print("4) Solo loopback y puerto exacto 1234 (careo Codex 15/11)")
    mezcla = tmp / "mezcla.yaml"
    def e(nombre, base):
        return {"model_name": nombre, "litellm_params": {"model": "openai/x", "api_base": base}}
    mezcla.write_text(yaml.safe_dump({"model_list": [
        e("ok-localhost", "http://localhost:1234/v1"), e("ok-127", "http://127.0.0.1:1234/v1"),
        e("remoto-1234", "https://servidor-remoto:1234/v1"), e("puerto-12345", "http://localhost:12345/v1"),
        e("puerto-21234", "http://localhost:21234/v1"), e("sin-puerto", "http://localhost/v1")]}))
    out4 = tmp / "mezcla-off.yaml"
    r = gen(mezcla, out4)
    check("exit 0", r.returncode, 0)
    check("solo los dos de loopback:1234",
          sorted(m["model_name"] for m in yaml.safe_load(out4.read_text())["model_list"]),
          ["ok-127", "ok-localhost"])

print("\nVERDE: 0 fallos" if fallos == 0 else f"\nROJO: {fallos} fallo(s)")
sys.exit(fallos)
