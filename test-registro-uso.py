#!/usr/bin/env python3
"""Tests del registro de uso de LiteLLM (registro_uso.py). Sin red ni proxy."""
import asyncio, datetime as dt, json, os, sys, tempfile, types, unittest
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
os.environ["REGISTRO_USO_PATH"] = tempfile.mktemp(suffix=".jsonl")
import registro_uso as ru

def kwargs(model_group="cloud-agentic", **extra):
    k = {"model": "openrouter/deepseek/deepseek-v4.1-flash-1017",
         "litellm_params": {"metadata": {"model_group": model_group}},
         "messages": [{"role": "user", "content": "SECRETO-DEL-PROMPT"}],
         "response_cost": 0.00042, "stream": False}
    k.update(extra); return k

class Resp:  # imita ModelResponse.usage
    usage = types.SimpleNamespace(prompt_tokens=120, completion_tokens=30)

class T(unittest.TestCase):
    def setUp(self):
        if os.path.exists(ru.RUTA): os.remove(ru.RUTA)
    def leer(self):
        return [json.loads(l) for l in open(ru.RUTA)]
    def test_exito_anota_metadatos_y_nunca_el_prompt(self):
        t0 = dt.datetime(2026, 10, 21, 20, 0, 0); t1 = t0 + dt.timedelta(seconds=2.5)
        asyncio.run(ru.registro.async_log_success_event(kwargs(), Resp(), t0, t1))
        (fila,) = self.leer()
        self.assertEqual(fila["alias"], "cloud-agentic")
        self.assertEqual(fila["ok"], True)
        self.assertAlmostEqual(fila["latencia_s"], 2.5)
        self.assertEqual((fila["tokens_in"], fila["tokens_out"]), (120, 30))
        self.assertAlmostEqual(fila["coste_usd"], 0.00042)
        self.assertNotIn("SECRETO-DEL-PROMPT", open(ru.RUTA).read())
    def test_fallo_anota_la_clase_de_error_sin_mensaje(self):
        t0 = dt.datetime(2026, 10, 21, 20, 0, 0)
        k = kwargs("local-worker", exception=ValueError("contenido sensible en el mensaje"))
        asyncio.run(ru.registro.async_log_failure_event(k, None, t0, t0))
        (fila,) = self.leer()
        self.assertEqual((fila["alias"], fila["ok"], fila["error"]), ("local-worker", False, "ValueError"))
        self.assertNotIn("contenido sensible", open(ru.RUTA).read())
    def test_etiqueta_dominio_y_sensible_desde_metadata(self):
        # T5 (traza): si el llamante declara el dominio del dato, debe quedar en la traza.
        t0 = dt.datetime(2026, 11, 29, 3, 0, 0); t1 = t0 + dt.timedelta(seconds=1)
        k = kwargs("local-worker")
        k["litellm_params"]["metadata"]["dominio"] = "soho"
        k["litellm_params"]["metadata"]["sensible"] = True
        asyncio.run(ru.registro.async_log_success_event(k, Resp(), t0, t1))
        (fila,) = self.leer()
        self.assertEqual(fila["dominio"], "soho")
        self.assertEqual(fila["sensible"], True)
    def test_sin_dominio_queda_none_y_no_rompe(self):
        t0 = dt.datetime(2026, 11, 29, 3, 0, 0)
        asyncio.run(ru.registro.async_log_success_event(kwargs(), Resp(), t0, t0))
        (fila,) = self.leer()
        self.assertIsNone(fila["dominio"])
        self.assertIsNone(fila["sensible"])
    def test_datos_raros_no_rompen_el_proxy(self):
        asyncio.run(ru.registro.async_log_success_event({}, None, None, None))
        (fila,) = self.leer()
        self.assertEqual(fila["alias"], None)

    # --- R1 completo (08/12): llamantes que no tocan el cuerpo (opencode, hermes) declaran por cabecera ---
    def fila_con(self, meta=None, headers=None):
        k = kwargs("cloud-agentic")
        k["litellm_params"]["metadata"].update(meta or {})
        if headers is not None:
            k["litellm_params"]["metadata"]["headers"] = headers
        t0 = dt.datetime(2026, 12, 8, 14, 0, 0)
        asyncio.run(ru.registro.async_log_success_event(k, Resp(), t0, t0))
        return self.leer()[-1]
    def test_dominio_y_origen_por_cabecera(self):
        f = self.fila_con(headers={"X-Alma-Dominio": "Blindbeds", "x-alma-origen": "opencode",
                                   "x-alma-sensible": "1"})
        self.assertEqual((f["dominio"], f["origen"], f["sensible"]), ("blindbeds", "opencode", True))
    def test_metadata_manda_sobre_cabecera(self):
        f = self.fila_con(meta={"dominio": "soho", "origen": "enrutar"},
                          headers={"x-alma-dominio": "personal", "x-alma-origen": "hermes"})
        self.assertEqual((f["dominio"], f["origen"]), ("soho", "enrutar"))
    def test_dominio_fuera_del_vocabulario_queda_marcado(self):
        for malo in ("clientes", "soho; rm -rf", "x" * 200, 7):
            f = self.fila_con(meta={"dominio": malo})
            self.assertEqual(f["dominio"], "invalido", malo)
    def test_vacios_y_basura_quedan_none(self):
        f = self.fila_con(headers={"x-alma-dominio": "", "x-alma-origen": "", "x-alma-sensible": "quizas"})
        self.assertEqual((f["dominio"], f["origen"], f["sensible"]), (None, None, None))
    def test_sensible_texto_y_origen_raro(self):
        f = self.fila_con(headers={"x-alma-sensible": "false", "x-alma-origen": "Hermes\nINYECTADO"})
        self.assertEqual(f["sensible"], False)
        self.assertEqual(f["origen"], "invalido")
    def test_cabeceras_nunca_se_vuelcan(self):
        self.fila_con(headers={"authorization": "Bearer CLAVE-QUE-NO-DEBE-SALIR", "x-alma-origen": "hermes"})
        self.assertNotIn("CLAVE-QUE-NO-DEBE-SALIR", open(ru.RUTA).read())

    # --- 13/12: un fallo al escribir la traza no tumba el proxy, pero DEJA CONSTANCIA ---
    def _con_ruta_rota(self, llamadas=2):
        import contextlib, io
        d = tempfile.mkdtemp()
        tapon = os.path.join(d, "soy-un-fichero"); open(tapon, "w").close()
        ruta_ok, estado_ok = ru.RUTA, ru.ESTADO
        ru.RUTA = os.path.join(tapon, "uso.jsonl")          # su "directorio" es un fichero: falla
        ru.ESTADO = os.path.join(d, "uso.error.json")
        ru._FALLOS.clear()
        err = io.StringIO()
        try:
            with contextlib.redirect_stderr(err):
                for _ in range(llamadas):
                    asyncio.run(ru.registro.async_log_success_event(kwargs(), Resp(), None, None))
        finally:
            ru.RUTA = ruta_ok
            estado = ru.ESTADO; ru.ESTADO = estado_ok
        return err.getvalue(), estado
    def test_fallo_de_escritura_deja_estado_con_ultimo_error_y_hora(self):
        _, estado = self._con_ruta_rota()
        e = json.load(open(estado))
        self.assertTrue(e["ultimo_error"])
        self.assertTrue(e["ts"])
        self.assertEqual(sum(e["contador"].values()), 2)
        self.assertEqual(oct(os.stat(estado).st_mode & 0o777), "0o600")
    def test_fallo_de_escritura_avisa_por_stderr_una_vez_por_tipo(self):
        err, _ = self._con_ruta_rota(llamadas=3)
        self.assertEqual(len([l for l in err.splitlines() if "registro_uso" in l]), 1, err)
    def test_fallo_al_construir_la_fila_tambien_queda_constancia(self):
        d = tempfile.mkdtemp(); estado_ok, fila_ok = ru.ESTADO, ru._fila
        ru.ESTADO = os.path.join(d, "uso.error.json"); ru._FALLOS.clear()
        def rota(*a, **k): raise RuntimeError("SECRETO-EN-EL-MENSAJE")
        ru._fila = rota
        try:
            import contextlib, io
            with contextlib.redirect_stderr(io.StringIO()) as err:
                asyncio.run(ru.registro.async_log_failure_event(kwargs(), None, None, None))
        finally:
            ru._fila = fila_ok; estado = ru.ESTADO; ru.ESTADO = estado_ok
        e = json.load(open(estado))
        self.assertEqual(e["ultimo_error"], "RuntimeError")
        self.assertNotIn("SECRETO-EN-EL-MENSAJE", open(estado).read() + err.getvalue())

    # --- careo infra r1 (nº13): el temporal del estado es único por proceso ---
    def test_estado_no_pisa_el_temporal_de_otro_proceso(self):
        d = tempfile.mkdtemp(); estado_ok = ru.ESTADO
        ru.ESTADO = os.path.join(d, "uso.error.json"); ru._FALLOS.clear()
        ajeno = ru.ESTADO + ".tmp"            # el nombre fijo que usaría otro proceso a la vez
        with open(ajeno, "w") as f: f.write("AJENO")
        try:
            ru._fallo(OSError("x"), "escribir")
        finally:
            estado = ru.ESTADO; ru.ESTADO = estado_ok
        self.assertEqual(json.load(open(estado))["ultimo_error"], "OSError")
        self.assertEqual(open(ajeno).read(), "AJENO")   # ni truncado ni renombrado
        self.assertEqual(sorted(os.listdir(d)), ["uso.error.json", "uso.error.json.tmp"])  # sin restos propios
        self.assertEqual(oct(os.stat(estado).st_mode & 0o777), "0o600")

if __name__ == "__main__":
    unittest.main()
