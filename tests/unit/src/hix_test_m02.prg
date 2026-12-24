/*-----------------------------------------------------------
  File .......: hix_test_m02.prg
  Author.....: Charly 9000
  Created....: 2026-12-12
  Description: Unit test for security audit finding M-02 — valores
               absurdos en pool_http pasan sin clamp.

               Root cause: hix_config_data.prg:447-451 ejecuta
               `_GetNumber(...)` para workers, queue_size,
               read_timeout_ms, keep_alive_max y acepta
               cualquier entero (incluyendo negativos, cero y
               valores gigantescos). A diferencia de pool_ws,
               aquí no hay clamp.

               Invariantes (post-fix):
                 1) workers <= 0 debe clampar a un valor mínimo
                    sensato (p.ej. 1).
                 2) read_timeout_ms descomunal debe clampar a un
                    techo razonable (p.ej. 300000 ms = 5 min).
                 3) keep_alive_max negativo no tiene sentido;
                    clampar a 0 o rechazar.

               Bug actual: los tres valores pasan intactos.

  Usage      : ./app.exe --cli M02
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestM02_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL cTmpDir, cTmpFile

   HIX_MetricsInit()

   cTmpDir  := hb_DirBase() + "tmp_m02" + hb_ps()
   cTmpFile := cTmpDir + "hix.json"

   hb_DirCreate( cTmpDir )

   TRY
      _SafeM02( hCtx, "M02.workers_zero",    {|| _M02_WorkersZero(    hCtx, cTmpFile ) } )
      _SafeM02( hCtx, "M02.read_timeout_hi", {|| _M02_ReadTimeoutHi(  hCtx, cTmpFile ) } )
      _SafeM02( hCtx, "M02.ka_max_negative", {|| _M02_KaMaxNegative(  hCtx, cTmpFile ) } )
   FINALLY
      IF File( cTmpFile ) ; FErase( cTmpFile ) ; ENDIF
      hb_DirRemoveAll( cTmpDir )

      HIX_MetricsClose()
   END

RETURN hCtx


STATIC PROCEDURE _SafeM02( hCtx, cTag, bTest )

   LOCAL oError, cDetail

   TRY
      Eval( bTest )
   CATCH oError
      cDetail := oError:description
      HixTU_Check( hCtx, .F., cTag + " threw: " + cDetail, "no throw", cDetail )
   END

RETURN


STATIC FUNCTION _WriteCfgWithPoolHttp( cFile, hPoolHttp )

   LOCAL hCfg := { ;
      "server"    => { "host" => "127.0.0.1", "port" => 9999 }, ;
      "app"       => { "env" => "prod" }, ;
      "pool_http" => hPoolHttp ;
   }

   hb_MemoWrit( cFile, hb_jsonEncode( hCfg, .T. ) )
   HIX_LoadConfig( cFile, .T. )

RETURN HIX_GetConfig()


// ============================================================
// (1) workers = 0 → debe clampar a >= 1 (post-fix).
// Un pool con 0 workers no procesa requests → DoS trivial.
// ============================================================
STATIC PROCEDURE _M02_WorkersZero( hCtx, cTmpFile )

   LOCAL hCfg, nWorkers

   hCfg     := _WriteCfgWithPoolHttp( cTmpFile, { "workers" => 0, "queue_size" => 128 } )
   nWorkers := hCfg[ "pool_http" ][ "workers" ]

   HixTU_Check( hCtx, nWorkers >= 1, ;
      "M02: pool_http.workers=0 debe clamparse a >=1", ">=1", hb_NToS( nWorkers ) )

RETURN


// ============================================================
// (2) read_timeout_ms descomunal → debe clamparse a techo razonable.
// Un timeout de 10 min permite a un slow-loris atar un worker 10 min.
// ============================================================
STATIC PROCEDURE _M02_ReadTimeoutHi( hCtx, cTmpFile )

   LOCAL hCfg, nTimeout

   hCfg     := _WriteCfgWithPoolHttp( cTmpFile, { "read_timeout_ms" => 600000 } )
   nTimeout := hCfg[ "pool_http" ][ "read_timeout_ms" ]

   // Umbral razonable: 300000 ms (5 min). Ajustable por el fix,
   // pero valores > 300000 ya son peligrosos para slow-loris.
   HixTU_Check( hCtx, nTimeout <= 300000, ;
      "M02: pool_http.read_timeout_ms debe clamparse a <= 300000", ;
      "<=300000", hb_NToS( nTimeout ) )

RETURN


// ============================================================
// (3) keep_alive_max negativo → debe clamparse a 0 o >=1.
// Un valor negativo no tiene semántica definida.
// ============================================================
STATIC PROCEDURE _M02_KaMaxNegative( hCtx, cTmpFile )

   LOCAL hCfg, nMax

   hCfg := _WriteCfgWithPoolHttp( cTmpFile, { "keep_alive_max" => -5 } )
   nMax := hCfg[ "pool_http" ][ "keep_alive_max" ]

   HixTU_Check( hCtx, nMax >= 0, ;
      "M02: pool_http.keep_alive_max negativo debe clamparse a >=0", ;
      ">=0", hb_NToS( nMax ) )

RETURN
