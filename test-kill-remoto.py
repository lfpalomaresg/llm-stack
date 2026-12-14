#!/usr/bin/env python3
"""Tests de kill-remoto.py (Alma R8, 14/12). Sin red, sin ntfy y sin el kill-switch real:
fetch, publicar y ejecutar son dobles; topic, estado y log viven en un temporal."""
import importlib.util, json, os, stat, sys, tempfile, threading, unittest
from pathlib import Path

AQUI = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("kill_remoto", AQUI / "kill-remoto.py")
kr = importlib.util.module_from_spec(spec)
spec.loader.exec_module(kr)

TOPIC = "alma-kill-PRUEBA_topic-secreto-1234567890"
AHORA = 1_765_700_000


def msg(id_, texto, t=AHORA - 30, event="message"):
    return json.dumps({"id": id_, "time": t, "event": event, "topic": TOPIC, "message": texto})


class Base(unittest.TestCase):
    def setUp(self):
        self.d = Path(tempfile.mkdtemp())
        self.topic = self.d / "ntfy-topic"
        self.topic.write_text(TOPIC + "\n", encoding="utf-8")
        os.chmod(self.topic, 0o600)
        self.ks = self.d / "kill-switch.sh"
        self.ks.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        self.cfg = kr.Config(topic_file=self.topic, estado=self.d / "estado.json", log=self.d / "log",
                             servidor="https://ntfy.example", ks=self.ks, max_edad_s=12 * 3600)
        self.lineas = []          # lo que devuelve el servidor falso
        self.status = 200
        self.urls = []
        self.ejecuciones = []
        self.rc_ks = 0
        self.publicados = []

    def tearDown(self):
        import shutil
        shutil.rmtree(self.d, ignore_errors=True)

    # --- dobles ---
    def fetch(self, url, timeout):
        self.urls.append(url)
        if isinstance(self.status, Exception):
            raise self.status
        return self.status, ("\n".join(self.lineas) + "\n").encode("utf-8")

    def ejecutar(self, cmd, timeout):
        self.ejecuciones.append(cmd)
        if isinstance(self.rc_ks, Exception):
            raise self.rc_ks
        return self.rc_ks

    def publicar(self, url, texto):
        self.publicados.append((url, texto))

    def corre(self, simular=False, ahora=AHORA):
        cfg = self.cfg._replace(simular=simular)
        return kr.procesar(cfg, ahora=ahora, fetch=self.fetch, ejecutar=self.ejecutar, publicar=self.publicar)

    def log(self):
        return self.cfg.log.read_text(encoding="utf-8") if self.cfg.log.exists() else ""


class Clasifica(unittest.TestCase):
    def test_orden_fija(self):
        for t in ("ALMA KILL ON", " alma  kill on\n", "Alma Kill On"):
            self.assertEqual(kr.clasifica(t), "on", t)
        for t in ("ALMA KILL OFF", "alma kill off"):
            self.assertEqual(kr.clasifica(t), "off", t)
        for t in ("ALMA KILL ON YA", "kill on", "", "ALMA-KILL-ON", None, 3, "ALMA KILL ÖN"):
            self.assertEqual(kr.clasifica(t), "otro", repr(t))


class Topic(Base):
    def test_topic_no_privado_no_consulta_nada(self):
        os.chmod(self.topic, 0o644)
        self.assertEqual(self.corre(), 2)
        self.assertEqual(self.urls, [])
        self.assertIn("topic", self.log())

    def test_topic_enlace_simbolico_rechazado(self):
        real = self.d / "real"; real.write_text(TOPIC, encoding="utf-8"); os.chmod(real, 0o600)
        self.topic.unlink(); self.topic.symlink_to(real)
        self.assertEqual(self.corre(), 2)
        self.assertEqual(self.urls, [])

    def test_topic_formato_invalido_o_ausente(self):
        self.topic.write_text("corto\n", encoding="utf-8")
        self.assertEqual(self.corre(), 2)
        self.topic.unlink()
        self.assertEqual(self.corre(), 2)
        self.assertEqual(self.urls, [])

    def test_servidor_sin_https_rechazado(self):
        self.cfg = self.cfg._replace(servidor="http://ntfy.example")
        self.assertEqual(self.corre(), 2)
        self.assertEqual(self.urls, [])

    def test_kill_switch_ausente_rechazado(self):
        self.ks.unlink()
        self.assertEqual(self.corre(), 2)
        self.assertEqual(self.urls, [])


class Disparo(Base):
    def test_orden_valida_enciende_una_vez_y_registra(self):
        self.lineas = [msg("a1", "ALMA KILL ON"), msg("a2", "alma kill on", t=AHORA - 10)]
        self.assertEqual(self.corre(), 0)
        self.assertEqual(self.ejecuciones, [["/bin/sh", str(self.ks), "on"]])
        url = self.urls[0]
        self.assertTrue(url.startswith("https://ntfy.example/" + TOPIC + "/json?poll=1&since="), url)
        self.assertIn("kill-switch on", self.log())
        # respuesta al móvil: sin la orden repetida (no se re-dispara) y sin el topic en el texto
        self.assertEqual(len(self.publicados), 1)
        self.assertNotEqual(kr.clasifica(self.publicados[0][1]), "on")
        self.assertNotIn(TOPIC, self.publicados[0][1])

    def test_idempotente_entre_pasadas(self):
        self.lineas = [msg("a1", "ALMA KILL ON")]
        self.corre()
        self.corre()   # el servidor devuelve la misma orden: ya procesada
        self.assertEqual(len(self.ejecuciones), 1)
        self.lineas.append(msg("a2", "ALMA KILL ON", t=AHORA - 30))   # mismo segundo, id nuevo
        self.corre()
        self.assertEqual(len(self.ejecuciones), 2)

    def test_since_avanza_con_el_estado(self):
        self.lineas = [msg("a1", "ALMA KILL ON", t=AHORA - 30)]
        self.corre()
        self.lineas = []
        self.corre(ahora=AHORA + 60)
        self.assertTrue(self.urls[-1].endswith("since=%d" % (AHORA - 30)), self.urls[-1])

    def test_apagar_nunca_en_remoto(self):
        self.lineas = [msg("b1", "ALMA KILL OFF")]
        self.assertEqual(self.corre(), 0)
        self.assertEqual(self.ejecuciones, [])
        self.assertIn("apagar", self.log())

    def test_otros_mensajes_y_basura_no_disparan(self):
        self.lineas = ["no es json", json.dumps([1, 2]), msg("c0", "ALMA KILL ON", event="keepalive"),
                       json.dumps({"id": "c1", "time": AHORA, "event": "message"}),
                       json.dumps({"id": "c2", "time": "ayer", "event": "message", "message": "ALMA KILL ON"}),
                       json.dumps({"id": "c3 x", "time": AHORA, "event": "message", "message": "ALMA KILL ON"}),
                       msg("c4", "hola"), msg("c5", "Alma: kill-switch ON verificado")]
        self.assertEqual(self.corre(), 0)
        self.assertEqual(self.ejecuciones, [])

    def test_orden_caducada_no_dispara(self):
        self.lineas = [msg("d1", "ALMA KILL ON", t=AHORA - 13 * 3600)]
        self.assertEqual(self.corre(), 0)
        self.assertEqual(self.ejecuciones, [])

    def test_kill_switch_parcial_se_reintenta_con_espera_y_tope(self):
        # careo R8 r1 nº3: «ejecutado una vez» no es «encendido»: se reintenta con espera creciente.
        self.lineas = [msg("e1", "ALMA KILL ON")]
        self.rc_ks = 1
        self.assertEqual(self.corre(), 1)
        self.assertIn("PARCIAL", self.publicados[0][1])
        self.corre(ahora=AHORA + 10)                      # aún no toca reintentar
        self.assertEqual(len(self.ejecuciones), 1)
        self.corre(ahora=AHORA + 61)                      # 1 min después: reintento
        self.assertEqual(len(self.ejecuciones), 2)
        self.assertEqual(len(self.publicados), 1)         # sin un aviso por intento
        self.rc_ks = 0
        self.assertEqual(self.corre(ahora=AHORA + 61 + 121), 0)
        self.assertEqual(len(self.ejecuciones), 3)
        self.assertIn("verificado", self.publicados[-1][1])
        self.corre(ahora=AHORA + 3600)                    # cumplido: no se repite
        self.assertEqual(len(self.ejecuciones), 3)

    def test_reintentos_con_tope_y_aviso_final(self):
        self.lineas = [msg("e4", "ALMA KILL ON")]
        self.rc_ks = 1
        t = AHORA
        for _ in range(12):
            self.corre(ahora=t)
            t += 3600
        self.assertEqual(len(self.ejecuciones), kr.MAX_INTENTOS)
        self.assertIn("abandono", self.publicados[-1][1].lower())

    def test_reintento_aunque_la_red_caiga(self):
        self.lineas = [msg("e5", "ALMA KILL ON")]
        self.rc_ks = 1
        self.corre()
        self.status = OSError("sin red")
        self.rc_ks = 0
        self.assertEqual(self.corre(ahora=AHORA + 61), 3)
        self.assertEqual(len(self.ejecuciones), 2)

    def test_aviso_final_con_la_red_caida_llega_al_volver(self):
        # careo R8 r2 nº4: el resultado final no se pierde si la red cae justo entonces.
        for rc_final, palabra in ((0, "verificado"), (1, "abandono")):
            self.setUp()
            self.lineas = [msg("e6", "ALMA KILL ON")]
            self.rc_ks = 1
            self.corre()
            self.status = OSError("sin red")
            self.rc_ks = rc_final
            t = AHORA
            for _ in range(kr.MAX_INTENTOS):
                t += 3600
                self.corre(ahora=t)
            n = len(self.publicados)
            self.status = 200
            self.corre(ahora=t + 60)
            self.assertEqual(len(self.publicados), n + 1, palabra)
            self.assertIn(palabra, self.publicados[-1][1].lower())
            self.corre(ahora=t + 120)                       # publicado: no se repite
            self.assertEqual(len(self.publicados), n + 1)
            estado = self.cfg.estado.read_text(encoding="utf-8")
            self.assertNotIn(TOPIC, estado)

    def test_respuesta_truncada_no_pierde_la_orden(self):
        # careo R8 r1 nº6: lo que no cabe se lee en la siguiente pasada (el cursor no lo salta).
        relleno = [msg("r%d" % i, "relleno %03d" % i, t=AHORA - 100 + i) for i in range(20)]
        orden = msg("zz1", "ALMA KILL ON", t=AHORA - 50)
        self.lineas = relleno + [orden]
        viejo = kr.MAX_RESPUESTA
        kr.MAX_RESPUESTA = len(("\n".join(relleno) + "\n").encode()) + 10
        try:
            self.corre()
            self.assertEqual(self.ejecuciones, [])
            since = int(self.urls[-1].rsplit("=", 1)[1])
            self.lineas = [l for l in self.lineas if json.loads(l)["time"] >= since]
            kr.MAX_RESPUESTA = viejo
            self.corre(ahora=AHORA + 60)
            self.assertEqual(len(self.ejecuciones), 1)
        finally:
            kr.MAX_RESPUESTA = viejo

    def test_kill_switch_que_no_termina(self):
        self.lineas = [msg("e2", "ALMA KILL ON")]
        self.rc_ks = kr.subprocess.TimeoutExpired(cmd="ks", timeout=1)
        self.assertEqual(self.corre(), 1)
        self.assertIn("no terminó", self.log())

    def test_publicar_que_falla_no_cambia_nada(self):
        self.lineas = [msg("e3", "ALMA KILL ON")]
        def roto(url, texto):
            raise OSError("sin red")
        self.publicar = roto
        self.assertEqual(self.corre(), 0)
        self.corre()
        self.assertEqual(len(self.ejecuciones), 1)

    def test_simular_no_ejecuta_ni_guarda(self):
        self.lineas = [msg("f1", "ALMA KILL ON")]
        self.assertEqual(self.corre(simular=True), 0)
        self.assertEqual(self.ejecuciones, [])
        self.assertEqual(self.publicados, [])
        self.assertFalse(self.cfg.estado.exists())


class Red(Base):
    def test_red_caida_no_toca_estado_ni_dispara(self):
        self.lineas = [msg("g1", "ALMA KILL ON")]
        self.corre()
        def procesado():
            d = json.loads(self.cfg.estado.read_text(encoding="utf-8"))
            return d.get("ts"), d.get("ids")
        antes = procesado()
        self.status = OSError("sin red")
        self.assertEqual(self.corre(), 3)
        self.assertEqual(procesado(), antes)
        self.assertEqual(len(self.ejecuciones), 1)
        self.assertIn("red", self.log())

    def test_red_caida_se_anota_una_vez(self):
        self.status = OSError("sin red")
        for _ in range(3):
            self.corre()
        self.assertEqual(self.log().count("red caída"), 1)
        self.status = 200
        self.corre()
        self.assertIn("red de nuevo", self.log())

    def test_http_no_200(self):
        self.status = 500
        self.lineas = [msg("g2", "ALMA KILL ON")]
        self.assertEqual(self.corre(), 3)
        self.assertEqual(self.ejecuciones, [])


class Privacidad(Base):
    def test_ni_log_ni_estado_llevan_el_topic_ni_el_texto(self):
        self.lineas = [msg("h1", "ALMA KILL ON"), msg("h2", "texto privado 123")]
        self.corre()
        self.status = OSError("https://ntfy.example/" + TOPIC + " caído")
        self.corre()
        for f in (self.cfg.log, self.cfg.estado):
            contenido = f.read_text(encoding="utf-8")
            self.assertNotIn(TOPIC, contenido, f)
            self.assertNotIn("texto privado", contenido, f)
        self.assertEqual(stat.S_IMODE(os.stat(self.cfg.estado).st_mode), 0o600)

    def test_estado_corrupto_no_revienta(self):
        self.cfg.estado.write_text("{no json", encoding="utf-8")
        self.lineas = [msg("h3", "ALMA KILL ON")]
        self.assertEqual(self.corre(), 0)
        self.assertEqual(len(self.ejecuciones), 1)


class Cerrojo(Base):
    def test_segunda_instancia_no_hace_nada(self):
        import fcntl
        lock = open(str(self.cfg.estado) + ".lock", "w")
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        try:
            self.lineas = [msg("i1", "ALMA KILL ON")]
            self.assertEqual(self.corre(), 0)
            self.assertEqual(self.urls, [])
            self.assertEqual(self.ejecuciones, [])
        finally:
            lock.close()


class Plist(unittest.TestCase):
    def test_plist_de_ejemplo(self):
        import plistlib
        p = AQUI / "com.luisfran.alma-kill-remoto.plist.example"
        d = plistlib.loads(p.read_bytes())
        self.assertEqual(d["Label"], "com.luisfran.alma-kill-remoto")
        self.assertIn(str(AQUI / "kill-remoto.py"), d["ProgramArguments"])
        self.assertGreaterEqual(d["StartInterval"], 30)
        self.assertNotIn("KeepAlive", d)   # una pasada por disparo, sin relanzar en bucle


if __name__ == "__main__":
    unittest.main()
