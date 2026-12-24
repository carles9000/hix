/*-----------------------------------------------------------
  File .......: hix_test_a01.prg
  Author.....: Charly 9000
  Created....: 2026-12-12
  Description: Unit test for security audit finding A-01 — `app.env`
               defaults to `dev`, not `prod`.

               Root cause: src/hix_config_data.prg:59

                 #DEFINE DEFAULT_APP_ENV 'dev'

               Y luego `HIX_InitDefault()` siembra `app.env := 'dev'`.
               Un operador que despliega HIX sin editar `hix.json`
               acaba con un servidor en modo desarrollo: logging
               verboso, mensajes de error con stack, cookies sin
               `Secure`, warnings de clave publicada ignorados.

               Invariante (post-fix):
                 - Default seguro: `app.env == "prod"`.
                 - Modo dev requiere opt-in explícito en hix.json.

               Bug actual: `app.env` tras `HIX_InitDefault()` es "dev".

  Usage      : ./app.exe --cli A01
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestA01_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL cTmpDir, cTmpFile

   HIX_MetricsInit()

   cTmpDir  := hb_DirBase() + "tmp_a01" + hb_ps()
   cTmpFile := cTmpDir + "hix.json"

   hb_DirCreate( cTmpDir )

   TRY
      _SafeA01( hCtx, "A01.default_env", {|| _A01_DefaultEnv( hCtx, cTmpFile ) } )
   FINALLY
      IF File( cTmpFile ) ; FErase( cTmpFile ) ; ENDIF
      hb_DirRemoveAll( cTmpDir )

      HIX_MetricsClose()
   END

RETURN hCtx


STATIC PROCEDURE _SafeA01( hCtx, cTag, bTest )

   LOCAL oError, cDetail

   TRY
      Eval( bTest )
   CATCH oError
      cDetail := oError:description
      HixTU_Check( hCtx, .F., cTag + " threw: " + cDetail, "no throw", cDetail )
   END

RETURN


// ============================================================
// Cargar config desde un fichero vacío/ausente → HIX_InitDefault
// ejecutado. app.env debe ser "prod", NO "dev".
// ============================================================
STATIC PROCEDURE _A01_DefaultEnv( hCtx, cTmpFile )

   LOCAL cEnv

   // Fichero inexistente: LoadConfig genera defaults y los escribe.
   HIX_LoadConfig( cTmpFile, .T. )

   cEnv := UConfig( "app", "env", "" )

   HixTU_Check( hCtx, cEnv == "prod", ;
      "A01: app.env por defecto debe ser 'prod' (safe-by-default)", ;
      "prod", cEnv )

RETURN
