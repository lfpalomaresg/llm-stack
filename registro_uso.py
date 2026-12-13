"""Registro de uso de LiteLLM — una línea JSON por petición, SOLO metadatos (2026-10-21).

Por qué: el registro del enrutador (`~/.local/state/enrutador-ia/registro.jsonl`) solo se
alimenta cuando alguien usa `enrutar.sh`, y desde octubre el tráfico real (opencode,
hermes, laboratorio) va directo a LiteLLM: el registro llevaba muerto desde el 04/10.
Este callback anota cada petición del proxy y `aprender.sh` lo agrega.

Frontera de datos: NUNCA se escribe el contenido (ni prompts, ni respuestas, ni el
mensaje de error, que puede citar el prompt). Solo alias, modelo, éxito, clase de error,
latencia, tokens y coste. Cualquier fallo del callback se contiene: el proxy no puede caer
por culpa del registro. Pero no en silencio (13/12): cada fallo suma en un contador por tipo,
el primero de cada tipo deja UNA línea en stderr, y el último error (solo su clase, nunca el
mensaje) con su hora queda en `uso.error.json` junto a la traza (REGISTRO_USO_ESTADO) para que
un chequeo externo lo vea.

Se carga desde `litellm.config.yaml` → `litellm_settings.callbacks: registro_uso.registro`.
Tests: `test-registro-uso.py`.
"""
import json
import os
import re
import sys
import tempfile
import time

from litellm.integrations.custom_logger import CustomLogger

RUTA = os.environ.get(
    "REGISTRO_USO_PATH", os.path.expanduser("~/.local/state/litellm/uso.jsonl")
)
ESTADO = os.environ.get(
    "REGISTRO_USO_ESTADO", os.path.join(os.path.dirname(RUTA), "uso.error.json")
)
_FALLOS = {}  # clase de error -> veces (vida del proceso)


def _fallo(error, donde):
    """Deja constancia de un fallo del registro sin propagarlo. Solo la CLASE del error:
    el mensaje puede citar el prompt o una ruta con datos."""
    try:
        tipo = type(error).__name__
        _FALLOS[tipo] = _FALLOS.get(tipo, 0) + 1
        if _FALLOS[tipo] == 1:
            try:
                sys.stderr.write(
                    f"registro_uso: no pude anotar la traza ({donde}: {tipo}); "
                    f"el proxy sigue. Estado en {ESTADO}\n"
                )
            except Exception:
                pass
        estado = {
            "ultimo_error": tipo,
            "donde": donde,
            "ts": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
            "contador": dict(_FALLOS),
        }
        carpeta = os.path.dirname(ESTADO) or "."
        os.makedirs(carpeta, exist_ok=True)
        # Temporal ÚNICO por escritura (mkstemp, 0600, mismo directorio → replace atómico):
        # dos procesos que fallan a la vez no se truncan ni se renombran el temporal (careo nº13).
        fd, tmp = tempfile.mkstemp(prefix=os.path.basename(ESTADO) + ".", suffix=".tmp", dir=carpeta)
        try:
            with os.fdopen(fd, "w") as f:
                f.write(json.dumps(estado, ensure_ascii=False) + "\n")
            os.chmod(tmp, 0o600)
            os.replace(tmp, ESTADO)
        except BaseException:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise
    except Exception:
        pass  # ni el aviso puede tumbar el proxy; el stderr del primer fallo ya salió


def _get(d, *claves):
    for c in claves:
        if not isinstance(d, dict):
            return None
        d = d.get(c)
    return d


# Vocabulario de ámbitos de Alma (AI_OS/tools/ambitos.py). Lo que no encaje queda como
# "invalido": se ve en la traza que alguien declaró algo raro, sin copiar su texto.
AMBITOS = ("soho", "blindbeds", "sistema", "personal")
_ORIGEN = re.compile(r"[a-z0-9-]{1,20}")


def _cabecera(meta, nombre):
    """Cabeceras que LiteLLM deja en metadata["headers"]; nombre sin distinguir mayúsculas.
    Solo se leen las x-alma-*; nunca se vuelcan las demás (pueden llevar credenciales)."""
    hs = meta.get("headers") if isinstance(meta, dict) else None
    if not isinstance(hs, dict):
        return None
    for k, v in hs.items():
        if isinstance(k, str) and k.lower() == nombre:
            return v
    return None


def _declarado(meta, clave):
    """Metadata del cuerpo manda; si no, la cabecera x-alma-<clave> (opencode, hermes)."""
    v = meta.get(clave) if isinstance(meta, dict) else None
    if v is None or v == "":
        v = _cabecera(meta, "x-alma-" + clave)
    return None if v is None or v == "" else v


def _dominio(meta):
    v = _declarado(meta, "dominio")
    if v is None:
        return None
    return v.strip().lower() if isinstance(v, str) and v.strip().lower() in AMBITOS else "invalido"


def _origen(meta):
    v = _declarado(meta, "origen")
    if v is None:
        return None
    return v.strip().lower() if isinstance(v, str) and _ORIGEN.fullmatch(v.strip().lower()) else "invalido"


def _sensible(meta):
    v = _declarado(meta, "sensible")
    if isinstance(v, bool):
        return v
    if isinstance(v, str):
        return {"1": True, "true": True, "si": True, "0": False, "false": False, "no": False}.get(v.strip().lower())
    return None


def _num(v):
    return v if isinstance(v, (int, float)) and not isinstance(v, bool) else None


def _fila(kwargs, respuesta, inicio, fin, ok):
    kwargs = kwargs if isinstance(kwargs, dict) else {}
    uso = getattr(respuesta, "usage", None)
    try:
        latencia = round((fin - inicio).total_seconds(), 3)
    except Exception:
        latencia = None
    error = kwargs.get("exception")
    return {
        "ts": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
        "alias": _get(kwargs, "litellm_params", "metadata", "model_group"),
        "modelo": kwargs.get("model"),
        "ok": ok,
        "error": type(error).__name__ if (not ok and error is not None) else None,
        "latencia_s": latencia,
        "tokens_in": _num(getattr(uso, "prompt_tokens", None)),
        "tokens_out": _num(getattr(uso, "completion_tokens", None)),
        "coste_usd": _num(kwargs.get("response_cost")),
        "stream": bool(kwargs.get("stream")),
        # T5 (traza del cerebro): dominio del dato declarado por el llamante en
        # metadata (soho/personal/blindbeds/...) y si es sensible. None si no se declara.
        # Nunca contenido: solo la etiqueta que el cliente pone, para probar qué dato
        # fue a qué modelo. Ver AI_OS/REFERENCES/cerebro-threat-model.md (T4, T5).
        # R1 completo (08/12): también por cabecera x-alma-dominio/-sensible/-origen, para
        # llamantes que no tocan el cuerpo (opencode y hermes ponen cabeceras fijas).
        "dominio": _dominio(_get(kwargs, "litellm_params", "metadata")),
        "sensible": _sensible(_get(kwargs, "litellm_params", "metadata")),
        "origen": _origen(_get(kwargs, "litellm_params", "metadata")),
    }


def _anotar(fila):
    try:
        os.makedirs(os.path.dirname(RUTA), exist_ok=True)
        fd = os.open(RUTA, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        with os.fdopen(fd, "a") as f:
            f.write(json.dumps(fila, ensure_ascii=False) + "\n")
    except Exception as e:
        _fallo(e, "escribir")


class RegistroUso(CustomLogger):
    async def async_log_success_event(self, kwargs, response_obj, start_time, end_time):
        try:
            _anotar(_fila(kwargs, response_obj, start_time, end_time, True))
        except Exception as e:
            _fallo(e, "fila")

    async def async_log_failure_event(self, kwargs, response_obj, start_time, end_time):
        try:
            _anotar(_fila(kwargs, response_obj, start_time, end_time, False))
        except Exception as e:
            _fallo(e, "fila")


registro = RegistroUso()
