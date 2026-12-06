/*-----------------------------------------------------------
  File ......: hix_test_audit_f7.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding F7 — "Error page
               dev por defecto: un deploy sin `app.env` explicito
               mostraba la pagina detallada con stack, filenames y
               operation al atacante".

               Fix v2.5.53:
                 - `_HixIsDevEnv` (hix_error.prg) default "prod"
                 - `HIX_ErrorSys` / `HIX_ErrorSysFallback` default "prod"
                 - `UEnv` (hix_helpers.prg) default "prod"
                 - `_HixCacheControl` (hix_dispatcher.prg) default "prod"
                   → sin env explicito: `public, max-age=3600`.

               Invariantes:
                 1) env ausente => prod (no dev).
                 2) env="prod" => prod.
                 3) env="dev"  => dev (unico opt-in).
                 4) env="DEV"  => dev (case-insensitive).
                 5) UEnv() devuelve "prod" cuando falta la clave.

  Usage      : ./app.exe --cli Audit/F7
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditF7_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL hCfg, cSaveEnv, lHadKey

   HIX_LoadConfig()
   HIX_MetricsInit()

   hCfg := HIX_GetConfig()
   IF ! HB_ISHASH( hCfg )            ; hCfg := { => } ; ENDIF
   IF ! hb_HHasKey( hCfg, "app" )    ; hCfg[ "app" ] := { => } ; ENDIF

   lHadKey  := hb_HHasKey( hCfg[ "app" ], "env" )
   cSaveEnv := hb_HGetDef( hCfg[ "app" ], "env", "" )

   TRY
      _SafeF7( hCtx, "F7.default.prod",          {|| _F7_MissingKey( hCtx )     } )
      _SafeF7( hCtx, "F7.explicit.prod",         {|| _F7_ExplicitProd( hCtx )   } )
      _SafeF7( hCtx, "F7.explicit.dev",          {|| _F7_ExplicitDev( hCtx )    } )
      _SafeF7( hCtx, "F7.case.insensitive.DEV",  {|| _F7_CaseInsensitive( hCtx )} )
      _SafeF7( hCtx, "F7.UEnv.default.prod",     {|| _F7_UEnvDefault( hCtx )    } )
   FINALLY
      IF lHadKey
         HIX_GetConfig()[ "app" ][ "env" ] := cSaveEnv
      ELSEIF hb_HHasKey( HIX_GetConfig()[ "app" ], "env" )
         hb_HDel( HIX_GetConfig()[ "app" ], "env" )
      ENDIF
      HIX_MetricsClose()
   END

RETURN hCtx


STATIC PROCEDURE _SafeF7( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


// ============================================================
// _F7_MissingKey — sin `env` en config => _HixIsDevEnv() == .F.
// ============================================================
STATIC PROCEDURE _F7_MissingKey( hCtx )

   LOCAL lDev

   IF hb_HHasKey( HIX_GetConfig()[ "app" ], "env" )
      hb_HDel( HIX_GetConfig()[ "app" ], "env" )
   ENDIF

   lDev := HIX_IsDevEnvForTest()

   HixTU_Check( hCtx, ! lDev, ;
      "F7: env ausente => prod (no dev)", .F., lDev )

RETURN


// ============================================================
// _F7_ExplicitProd — env="prod" => _HixIsDevEnv() == .F.
// ============================================================
STATIC PROCEDURE _F7_ExplicitProd( hCtx )

   LOCAL lDev

   HIX_GetConfig()[ "app" ][ "env" ] := "prod"
   lDev := HIX_IsDevEnvForTest()

   HixTU_Check( hCtx, ! lDev, ;
      "F7: env=prod explicito => prod", .F., lDev )

RETURN


// ============================================================
// _F7_ExplicitDev — env="dev" => _HixIsDevEnv() == .T.
// Unico opt-in para activar la pagina detallada.
// ============================================================
STATIC PROCEDURE _F7_ExplicitDev( hCtx )

   LOCAL lDev

   HIX_GetConfig()[ "app" ][ "env" ] := "dev"
   lDev := HIX_IsDevEnvForTest()

   HixTU_Check( hCtx, lDev, ;
      "F7: env=dev explicito => dev", .T., lDev )

RETURN


// ============================================================
// _F7_CaseInsensitive — env="DEV" => dev (comparacion lowercase)
// ============================================================
STATIC PROCEDURE _F7_CaseInsensitive( hCtx )

   LOCAL lDev

   HIX_GetConfig()[ "app" ][ "env" ] := "DEV"
   lDev := HIX_IsDevEnvForTest()

   HixTU_Check( hCtx, lDev, ;
      "F7: env=DEV (uppercase) => dev por lower()", .T., lDev )

RETURN


// ============================================================
// _F7_UEnvDefault — UEnv() devuelve "prod" sin la clave env.
// ============================================================
STATIC PROCEDURE _F7_UEnvDefault( hCtx )

   LOCAL cEnv

   IF hb_HHasKey( HIX_GetConfig()[ "app" ], "env" )
      hb_HDel( HIX_GetConfig()[ "app" ], "env" )
   ENDIF

   cEnv := UEnv()

   HixTU_Check( hCtx, cEnv == "prod", ;
      "F7: UEnv() sin clave devuelve 'prod'", "prod", cEnv )

RETURN
