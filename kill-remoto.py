#!/usr/bin/env python3
"""kill-remoto.py — disparo del kill-switch de Alma DESDE EL MÓVIL (R8, 14/12; TOP-5 punto 2).

Una pasada por ejecución (launchd la lanza cada minuto, ver com.luisfran.alma-kill-remoto.plist.example):
consulta un topic PRIVADO de ntfy (su nombre es el secreto y vive en un fichero 600 fuera del repo) y, si
llegó la orden fija `ALMA KILL ON` (mayúsculas/espacios indiferentes, nada más en el mensaje), ejecuta
`kill-switch.sh on` UNA vez y responde al mismo topic con el resultado.

Reglas:
- Solo ENCIENDE. `ALMA KILL OFF` se anota y se ignora: apagar el freno exige estar en el Mac.
- Si el `on` sale PARCIAL, no termina o no arranca, se REINTENTA solo (1, 2, 5, 10 min…, máximo
  MAX_INTENTOS, también con la red caída) y se avisa al móvil del primer fallo y del resultado final.
- Idempotente: cada mensaje se procesa una vez (estado = último `time` + ids de ese segundo); varias
  órdenes en la misma pasada = un solo `on`. Un `on` repetido es inocuo (kill-switch conserva su registro).
- Tolera la red caída: sin respuesta de ntfy no toca el estado ni dispara nada (rc 3) y lo anota UNA vez
  hasta que vuelve. Órdenes de más de KILL_REMOTO_MAX_EDAD_MIN (12 h, la caché de ntfy.sh) se ignoran.
- Fail-closed en la configuración: topic que no sea fichero normal propio en modo 600/400 (sin seguir
  enlaces), con formato [A-Za-z0-9_-]{24,64}; servidor solo https y sin seguir redirecciones; kill-switch
  inexistente → rc 2 sin consultar nada.
- Privacidad: ni el log ni el estado guardan el topic ni el texto de los mensajes; de los errores solo
  se anota la clase (un mensaje de excepción puede citar la URL con el topic).
- Quien conozca el topic puede PAUSAR Alma (nunca reanudarla): trátalo como una contraseña. Para
  cambiarlo basta con reescribir el fichero y suscribirse al nuevo en la app.

Uso: kill-remoto.py [--simular]   (--simular: consulta y dice qué haría, sin ejecutar ni guardar estado)
Variables: KILL_REMOTO_TOPIC_FILE, KILL_REMOTO_ESTADO, KILL_REMOTO_LOG, KILL_REMOTO_SERVIDOR,
           KILL_REMOTO_KS, KILL_REMOTO_MAX_EDAD_MIN.
Códigos: 0 sin orden u orden cumplida · 1 kill-switch PARCIAL o sin terminar · 2 configuración · 3 red.
"""
import fcntl
import json
import os
import re
import signal
import stat
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import NamedTuple

ORDEN_ON = "ALMA KILL ON"
ORDEN_OFF = "ALMA KILL OFF"
KS_TIMEOUT_S = 600
# Reintentos de un `on` PARCIAL o sin terminar (careo R8 r1, nº3): espera creciente y tope.
ESPERAS_S = (60, 120, 300, 600, 1800)
MAX_INTENTOS = 5
_TOPIC_OK = re.compile(r"[A-Za-z0-9_-]{24,64}")
_ID_OK = re.compile(r"[A-Za-z0-9]{1,64}")
_SERVIDOR_OK = re.compile(r"https://[A-Za-z0-9.-]+(:[0-9]{1,5})?")
MAX_RESPUESTA = 1 << 20


class Config(NamedTuple):
    topic_file: Path
    estado: Path
    log: Path
    servidor: str
    ks: Path
    max_edad_s: int
    simular: bool = False


def clasifica(texto) -> str:
    """'on' | 'off' | 'otro'. Formato fijo: solo las tres palabras, sin nada más."""
    if not isinstance(texto, str):
        return "otro"
    norm = " ".join(texto.split()).upper()
    if norm == ORDEN_ON:
        return "on"
    if norm == ORDEN_OFF:
        return "off"
    return "otro"


def leer_topic(path: Path) -> str:
    """Una apertura sin seguir enlaces y permisos comprobados sobre el mismo descriptor."""
    fd = os.open(str(path), os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.geteuid() \
                or stat.S_IMODE(st.st_mode) not in (0o600, 0o400):
            raise ValueError("fichero del topic no privado (chmod 600)")
        topic = os.read(fd, 256).decode("utf-8").strip()
    finally:
        os.close(fd)
    if not _TOPIC_OK.fullmatch(topic):
        raise ValueError("topic con formato no válido")
    return topic


def _log(cfg: Config, texto: str) -> None:
    try:
        cfg.log.parent.mkdir(parents=True, exist_ok=True)
        fd = os.open(str(cfg.log), os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
        with os.fdopen(fd, "a", encoding="utf-8") as f:
            f.write(time.strftime("%Y-%m-%d %H:%M:%S") + " " + texto + "\n")
    except OSError:
        pass


def _lee_estado(cfg: Config) -> dict:
    try:
        doc = json.loads(cfg.estado.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    if not isinstance(doc, dict):
        return {}
    ts = doc.get("ts")
    ids = doc.get("ids")
    limpio = {"red": doc.get("red") if doc.get("red") in ("ok", "caida") else "ok"}
    pend = doc.get("pendiente")
    if isinstance(pend, dict) and all(isinstance(pend.get(k), int) and not isinstance(pend.get(k), bool)
                                      for k in ("intentos", "proximo")):
        limpio["pendiente"] = {"intentos": pend["intentos"], "proximo": pend["proximo"]}
    av = doc.get("aviso")
    if isinstance(av, str) and av.startswith("Alma: ") and len(av) <= 300:
        limpio["aviso"] = av   # texto generado por este script: nunca topic ni mensajes recibidos
    if isinstance(ts, int) and not isinstance(ts, bool) and isinstance(ids, list) \
            and all(isinstance(i, str) for i in ids):
        limpio.update(ts=ts, ids=ids)
    return limpio


def _guarda_estado(cfg: Config, doc: dict) -> None:
    cfg.estado.parent.mkdir(parents=True, exist_ok=True)
    tmp = cfg.estado.with_name(cfg.estado.name + ".tmp")
    fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(doc, f)
    os.chmod(str(tmp), 0o600)
    os.replace(str(tmp), str(cfg.estado))


def _texto_resultado(rc, intentos=1) -> str:
    # Nunca la orden literal: el propio vigilante lee estas respuestas en la siguiente pasada.
    if rc == 0:
        return "Alma: kill-switch ON verificado (Mac + VPS). Para reanudar, en el Mac: kill-switch.sh off"
    if rc is None:
        return "Alma: kill-switch ON no terminó o no pudo ejecutarse. Revisa el Mac."
    return "Alma: kill-switch ON PARCIAL (rc=%d): el freno no quedó confirmado del todo. Revisa el Mac." % rc


def _texto_abandono() -> str:
    return "Alma: kill-switch ON sin confirmar tras %d intentos; abandono los reintentos. Revisa el Mac." % MAX_INTENTOS


def procesar(cfg: Config, *, ahora: int, fetch, ejecutar, publicar) -> int:
    # 1) configuración (fail-closed, sin red)
    try:
        topic = leer_topic(cfg.topic_file)
    except (OSError, ValueError, UnicodeDecodeError) as e:
        _log(cfg, "configuración: topic no utilizable (%s); no consulto nada" % type(e).__name__)
        return 2
    if not _SERVIDOR_OK.fullmatch(cfg.servidor or ""):
        _log(cfg, "configuración: servidor de ntfy no válido (solo https://host[:puerto]); no consulto nada")
        return 2
    if not cfg.ks.is_file():
        _log(cfg, "configuración: no encuentro kill-switch.sh; no consulto nada")
        return 2

    # 2) una sola pasada a la vez
    try:
        cfg.estado.parent.mkdir(parents=True, exist_ok=True)
        lock = open(str(cfg.estado) + ".lock", "a")
    except OSError as e:
        _log(cfg, "no pude abrir el cerrojo (%s)" % type(e).__name__)
        return 2
    try:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            return 0   # otra pasada en curso: ella procesa los mensajes
        return _pasada(cfg, topic, ahora, fetch, ejecutar, publicar)
    finally:
        lock.close()


def _pasada(cfg, topic, ahora, fetch, ejecutar, publicar) -> int:
    estado = _lee_estado(cfg)
    minimo = ahora - cfg.max_edad_s
    ts_prev = estado.get("ts")
    ids_prev = set(estado.get("ids", []))
    since = max(ts_prev, minimo) if ts_prev is not None else minimo
    base = cfg.servidor.rstrip("/") + "/" + topic

    # 3) consulta. Red caída: el cursor no se mueve y ninguna orden NUEVA se procesa, pero un
    #    reintento pendiente sí corre (el corte local no necesita red).
    red_ok = True
    try:
        status, cuerpo = fetch(base + "/json?poll=1&since=%d" % since, 20)
        if status != 200:
            raise ConnectionError("HTTP %s" % status)
    except Exception as e:  # noqa: BLE001 — solo la clase: el mensaje puede citar la URL con el topic
        red_ok, cuerpo = False, b""
        if estado.get("red") != "caida":
            _log(cfg, "red caída o ntfy sin respuesta (%s); reintento en la siguiente pasada" % type(e).__name__)
    if red_ok and estado.get("red") == "caida":
        _log(cfg, "red de nuevo disponible")

    # 4) mensajes nuevos. Si la respuesta excede el tope, se procesa hasta la última línea COMPLETA:
    #    ntfy la sirve en orden cronológico, así que el cursor no salta lo que no cupo (careo R8 r1, nº6).
    if len(cuerpo) > MAX_RESPUESTA:
        cuerpo = cuerpo[:MAX_RESPUESTA]
        cuerpo = cuerpo[:cuerpo.rfind(b"\n") + 1]
        _log(cfg, "respuesta de ntfy mayor que el tope: proceso lo completo y sigo en la siguiente pasada")
    nuevo_ts, nuevo_ids = ts_prev, set(ids_prev)
    ordenes = 0
    for linea in cuerpo.decode("utf-8", "replace").splitlines():
        try:
            m = json.loads(linea)
        except ValueError:
            continue
        if not isinstance(m, dict) or m.get("event") != "message":
            continue
        id_, t = m.get("id"), m.get("time")
        if not isinstance(id_, str) or not _ID_OK.fullmatch(id_) or not isinstance(t, int) or isinstance(t, bool):
            continue
        if ts_prev is not None and (t < ts_prev or (t == ts_prev and id_ in ids_prev)):
            continue   # ya procesado
        clase = clasifica(m.get("message"))
        if t < minimo:
            if clase == "on":
                _log(cfg, "orden de encender caducada (más de %d min): ignorada" % (cfg.max_edad_s // 60))
            continue
        if nuevo_ts is None or t > nuevo_ts:
            nuevo_ts, nuevo_ids = t, {id_}
        elif t == nuevo_ts:
            nuevo_ids.add(id_)
        if clase == "on":
            ordenes += 1
        elif clase == "off":
            _log(cfg, "orden de apagar recibida: apagar NO se admite en remoto (ignorada; hazlo en el Mac)")

    pend = estado.get("pendiente")
    reintento = bool(pend) and not ordenes and ahora >= pend["proximo"]

    if cfg.simular:
        if ordenes:
            txt = "SIMULADO: %d orden(es) de encender; ejecutaría kill-switch on" % ordenes
        elif reintento:
            txt = "SIMULADO: reintentaría kill-switch on (intento %d)" % (pend["intentos"] + 1)
        else:
            txt = "SIMULADO: ninguna orden nueva"
        print(txt)
        _log(cfg, txt)
        return 0 if red_ok else 3

    # 5) disparo (una vez por pasada) y estado.
    rc_ks = 0
    aviso = None
    nuevo = {"red": "ok" if red_ok else "caida"}
    if ordenes or reintento:
        intentos = 1 if ordenes else pend["intentos"] + 1
        if ordenes:
            _log(cfg, "orden remota recibida (%d mensaje(s)): ejecuto kill-switch on" % ordenes)
        else:
            _log(cfg, "reintento %d/%d de kill-switch on" % (intentos, MAX_INTENTOS))
        try:
            rc_ks = ejecutar(["/bin/sh", str(cfg.ks), "on"], KS_TIMEOUT_S)
            _log(cfg, "kill-switch on terminó con rc=%s" % rc_ks)
        except subprocess.TimeoutExpired:
            rc_ks = None
            _log(cfg, "kill-switch on no terminó en %d s (cortado)" % KS_TIMEOUT_S)
        except OSError as e:
            rc_ks = None
            _log(cfg, "kill-switch on no pudo ejecutarse (%s)" % type(e).__name__)
        if rc_ks == 0:
            aviso = _texto_resultado(0)
        elif intentos >= MAX_INTENTOS:
            _log(cfg, "kill-switch on sin confirmar tras %d intentos: abandono los reintentos" % intentos)
            aviso = _texto_abandono()
        else:
            nuevo["pendiente"] = {"intentos": intentos,
                                  "proximo": ahora + ESPERAS_S[min(intentos, len(ESPERAS_S)) - 1]}
            if intentos == 1:
                aviso = _texto_resultado(rc_ks)
    elif pend:
        nuevo["pendiente"] = pend
    # Un aviso que no se pudo entregar (red caída) se guarda y sale en la primera pasada con red
    # (careo R8 r2, nº4). El más reciente sustituye al anterior.
    if aviso is None:
        aviso = estado.get("aviso")
    if red_ok and nuevo_ts is not None:
        nuevo.update(ts=nuevo_ts, ids=sorted(nuevo_ids))
    elif "ts" in estado:
        nuevo.update(ts=estado["ts"], ids=estado["ids"])
    if aviso and red_ok:
        try:
            publicar(base, aviso)
            aviso = None
        except Exception as e:  # noqa: BLE001
            _log(cfg, "no pude responder al móvil (%s); lo intento en la siguiente pasada" % type(e).__name__)
    if aviso:
        nuevo["aviso"] = aviso
    try:
        _guarda_estado(cfg, nuevo)
    except OSError as e:
        _log(cfg, "no pude guardar el estado (%s): una orden podría repetirse (inocuo)" % type(e).__name__)
    if not red_ok:
        return 3
    return 0 if rc_ks == 0 else 1


# --- E/S reales ---
class _SinRedirecciones(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):   # una redirección podría llevar el topic a otro host
        return None


_OPENER = urllib.request.build_opener(_SinRedirecciones)


def _fetch(url: str, timeout: int):
    try:
        with _OPENER.open(urllib.request.Request(url, method="GET"), timeout=timeout) as r:
            return r.status, r.read(MAX_RESPUESTA + 1)
    except urllib.error.HTTPError as e:
        return e.code, b""


def _publicar(url: str, texto: str) -> None:
    req = urllib.request.Request(url, data=texto.encode("utf-8"), method="POST",
                                 headers={"Title": "Alma kill-switch", "Tags": "rotating_light"})
    with _OPENER.open(req, timeout=10) as r:
        r.read(4096)


def _ejecutar(cmd, timeout: int) -> int:
    p = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, start_new_session=True)
    try:
        return p.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(p.pid, signal.SIGTERM)
            p.wait(timeout=10)
        except (OSError, subprocess.TimeoutExpired):
            try:
                os.killpg(p.pid, signal.SIGKILL)
            except OSError:
                pass
        raise


def config_desde_entorno(env=os.environ, simular=False) -> Config:
    home = Path.home()
    aqui = Path(__file__).resolve().parent
    edad = env.get("KILL_REMOTO_MAX_EDAD_MIN", "720")
    if not edad.isdigit() or not 1 <= int(edad) <= 1440:
        raise ValueError("KILL_REMOTO_MAX_EDAD_MIN fuera de 1..1440")
    return Config(
        topic_file=Path(env.get("KILL_REMOTO_TOPIC_FILE", str(home / ".config/alma-kill/ntfy-topic"))),
        estado=Path(env.get("KILL_REMOTO_ESTADO", str(home / ".hermes/kill-remoto.estado"))),
        log=Path(env.get("KILL_REMOTO_LOG", str(home / ".hermes/kill-remoto.log"))),
        servidor=env.get("KILL_REMOTO_SERVIDOR", "https://ntfy.sh"),
        ks=Path(env.get("KILL_REMOTO_KS", str(aqui / "kill-switch.sh"))),
        max_edad_s=int(edad) * 60,
        simular=simular,
    )


def main(argv) -> int:
    if argv not in ([], ["--simular"]):
        print("uso: kill-remoto.py [--simular]", file=sys.stderr)
        return 2
    try:
        cfg = config_desde_entorno(simular=bool(argv))
    except ValueError as e:
        print("kill-remoto: %s" % e, file=sys.stderr)
        return 2
    return procesar(cfg, ahora=int(time.time()), fetch=_fetch, ejecutar=_ejecutar, publicar=_publicar)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
