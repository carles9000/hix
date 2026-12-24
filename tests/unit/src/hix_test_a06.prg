/*-----------------------------------------------------------
  File .......: hix_test_a06.prg
  Author.....: Charly 9000
  Created....: 2026-12-12
  Description: Unit test for security audit finding A-06 —
               fail-open por defecto en controles críticos.

               Root cause (dos ramas verificables):

               1) hix_server.prg:1590-1614 HIX_ServerCheckRequiredKeys:
                  cuando falta una clave requerida (JWT/CSRF/Session MW
                  configurado + slot vacío), la función devuelve .T.
                  (sigue arrancando) salvo que `_HixServerRequiredKeysAbort()`
                  lo pida. Ese helper solo retorna .T. si:
                    - env `HIX_KEYS_REQUIRED=abort`, o
                    - config `keys._on_missing=abort` (en www/config.json
                      o hix.json como fallback).
                  Sin opt-in, el server arranca con JWT/CSRF rotos.

               2) hix_keys.prg:192-197 almacén corrupto: aborta solo
                  si `HIX_KEYS_ON_CORRUPT=abort`; por defecto regenera
                  CSPRNG silenciosamente, invalidando tokens vivos.

               Invariantes (post-fix):
                 - En app.env="prod", HIX_ServerCheckRequiredKeys debe
                   devolver .F. si una clave requerida está vacía,
                   SIN necesidad de opt-in.
                 - En app.env="dev", mantener fail-open (compat).

               Bug actual: fail-open también en prod → bug.

  Usage      : ./app.exe --cli A06
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestA06_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL hCfg, cOldEnv, cOldJwtKey

   HIX_LoadConfig( , .T. )
   hCfg := HIX_GetConfig()
   cOldEnv := hb_HGetDef( hCfg[ "app" ], "env", "dev" )
   cOldJwtKey := HIX_KeyGet( "jwt", "" )

   HIX_MetricsInit()

   TRY
      _SafeA06( hCtx, "A06.prod_missing_key",         {|| _A06_ProdMissingKey( hCtx )         } )
      _SafeA06( hCtx, "A06.dev_missing_key",          {|| _A06_DevMissingKey(  hCtx )         } )
      _SafeA06( hCtx, "A06.fw_prod_default_closed",   {|| _A06_FwProdDefaultClosed( hCtx )    } )
      _SafeA06( hCtx, "A06.fw_dev_default_open",      {|| _A06_FwDevDefaultOpen( hCtx )       } )
      _SafeA06( hCtx, "A06.fw_warn_explicit_open",    {|| _A06_FwWarnExplicit( hCtx, hCfg )   } )
      _SafeA06( hCtx, "A06.keys_prod_default_abort",  {|| _A06_KeysProdDefaultAbort( hCtx )   } )
      _SafeA06( hCtx, "A06.keys_dev_default_open",    {|| _A06_KeysDevDefaultOpen( hCtx )     } )
      _SafeA06( hCtx, "A06.keys_warn_explicit_open",  {|| _A06_KeysWarnExplicit( hCtx, hCfg ) } )
   FINALLY
      hCfg[ "app" ][ "env" ] := cOldEnv
      HIX_KeySet( "jwt", cOldJwtKey )

      HIX_MetricsClose()
   END

RETURN hCtx


STATIC PROCEDURE _SafeA06( hCtx, cTag, bTest )

   LOCAL oError, cDetail

   TRY
      Eval( bTest )
   CATCH oError
      cDetail := oError:description
      HixTU_Check( hCtx, .F., cTag + " threw: " + cDetail, "no throw", cDetail )
   END

RETURN


// ============================================================
// (1) app.env=prod + clave jwt vacía + MW jwt configurado →
// HIX_ServerCheckRequiredKeys debe devolver .F. (fail-closed).
// Bug actual: devuelve .T. — fail-open en prod.
// ============================================================
STATIC PROCEDURE _A06_ProdMissingKey( hCtx )

   LOCAL hCfg, lCheck

   hCfg := HIX_GetConfig()
   hCfg[ "app" ][ "env" ] := "prod"

   // Forzar MW jwt configurado y clave vacía
   HIX_MwJwtSetup( "", 3600 )
   HIX_KeySet( "jwt", "" )

   lCheck := HIX_ServerCheckRequiredKeys()

   HixTU_Check( hCtx, lCheck == .F., ;
      "A06: en prod con clave jwt vacía, CheckRequiredKeys debe fallar", ;
      ".F.", iif( lCheck, ".T.", ".F." ) )

RETURN


// ============================================================
// (2) Control: en app.env=dev el fail-open es aceptable.
// Verifica que la semántica dev no se endurece de más.
// ============================================================
STATIC PROCEDURE _A06_DevMissingKey( hCtx )

   LOCAL hCfg, lCheck

   hCfg := HIX_GetConfig()
   hCfg[ "app" ][ "env" ] := "dev"

   HIX_MwJwtSetup( "", 3600 )
   HIX_KeySet( "jwt", "" )

   lCheck := HIX_ServerCheckRequiredKeys()

   // En dev se acepta .T. (fail-open) como baseline. El bug está
   // en prod — este control vigila que un fix no rompa dev.
   HixTU_Check( hCtx, lCheck == .T., ;
      "A06: en dev con clave jwt vacía, CheckRequiredKeys permite (control)", ;
      ".T.", iif( lCheck, ".T.", ".F." ) )

RETURN


// ============================================================
// Segunda pasada A-06: predicado del firewall required default
// pasa a fail-closed en env=prod sin opt-in explícito.
// ============================================================
STATIC PROCEDURE _A06_FwProdDefaultClosed( hCtx )

   LOCAL hCfg, lRequired

   hCfg := HIX_GetConfig()
   hCfg[ "app" ][ "env" ] := "prod"

   // Asegurar que no haya opt-in explícito en config
   IF hb_HHasKey( hCfg, "firewall" ) .AND. hb_HHasKey( hCfg[ "firewall" ], "required" )
      hb_HDel( hCfg[ "firewall" ], "required" )
   ENDIF

   lRequired := HIX_ServerFirewallRequiredForTest()

   HixTU_Check( hCtx, lRequired == .T., ;
      "A06: firewall en prod sin opt-in → required .T. (default fail-closed)", ;
      ".T.", iif( lRequired, ".T.", ".F." ) )

RETURN


STATIC PROCEDURE _A06_FwDevDefaultOpen( hCtx )

   LOCAL hCfg, lRequired

   hCfg := HIX_GetConfig()
   hCfg[ "app" ][ "env" ] := "dev"

   IF hb_HHasKey( hCfg, "firewall" ) .AND. hb_HHasKey( hCfg[ "firewall" ], "required" )
      hb_HDel( hCfg[ "firewall" ], "required" )
   ENDIF

   lRequired := HIX_ServerFirewallRequiredForTest()

   HixTU_Check( hCtx, lRequired == .F., ;
      "A06: firewall en dev sin opt-in → required .F. (default fail-open)", ;
      ".F.", iif( lRequired, ".T.", ".F." ) )

RETURN


// Opt-out explícito "warn" debe ganar incluso en prod.
STATIC PROCEDURE _A06_FwWarnExplicit( hCtx, hCfg )

   LOCAL lRequired

   hCfg[ "app" ][ "env" ] := "prod"
   IF ! hb_HHasKey( hCfg, "firewall" )
      hCfg[ "firewall" ] := { => }
   ENDIF
   hCfg[ "firewall" ][ "required" ] := "warn"

   lRequired := HIX_ServerFirewallRequiredForTest()

   hb_HDel( hCfg[ "firewall" ], "required" )

   HixTU_Check( hCtx, lRequired == .F., ;
      "A06: firewall.required='warn' explícito mantiene fail-open en prod", ;
      ".F.", iif( lRequired, ".T.", ".F." ) )

RETURN


// ============================================================
// Keys store corrupt: default abort en prod, fail-open en dev.
// ============================================================
STATIC PROCEDURE _A06_KeysProdDefaultAbort( hCtx )

   LOCAL hCfg, lAbort, lPrev

   hCfg := HIX_GetConfig()
   hCfg[ "app" ][ "env" ] := "prod"

   // Limpiar _on_corrupt si existe
   IF hb_HHasKey( hCfg, "keys" ) .AND. hb_HHasKey( hCfg[ "keys" ], "_on_corrupt" )
      hb_HDel( hCfg[ "keys" ], "_on_corrupt" )
   ENDIF

   lPrev := HIX_KeysSetDiskCorruptForTest( .T. )

   TRY
      lAbort := HIX_KeysOnCorruptAbortForTest()
   FINALLY
      HIX_KeysSetDiskCorruptForTest( lPrev )
   END

   HixTU_Check( hCtx, lAbort == .T., ;
      "A06: keys corrupt en prod sin opt-in → abort .T. (default)", ;
      ".T.", iif( lAbort, ".T.", ".F." ) )

RETURN


STATIC PROCEDURE _A06_KeysDevDefaultOpen( hCtx )

   LOCAL hCfg, lAbort

   hCfg := HIX_GetConfig()
   hCfg[ "app" ][ "env" ] := "dev"

   IF hb_HHasKey( hCfg, "keys" ) .AND. hb_HHasKey( hCfg[ "keys" ], "_on_corrupt" )
      hb_HDel( hCfg[ "keys" ], "_on_corrupt" )
   ENDIF

   lAbort := HIX_KeysOnCorruptAbortForTest()

   HixTU_Check( hCtx, lAbort == .F., ;
      "A06: keys corrupt en dev sin opt-in → abort .F. (fail-open)", ;
      ".F.", iif( lAbort, ".T.", ".F." ) )

RETURN


STATIC PROCEDURE _A06_KeysWarnExplicit( hCtx, hCfg )

   LOCAL lAbort
   LOCAL hAppKeysPrev, hAppKeys

   hCfg[ "app" ][ "env" ] := "prod"

   // _HixKeysOnCorruptAbort lee de HIX_ConfigApp("keys"), no del hash de
   // hix.json — hay dos stores (www/config.json vs hix.json). Mutamos el
   // app-level store para ejercer la rama de opt-out explícito.
   hAppKeysPrev := HIX_ConfigApp( "keys", NIL )
   hAppKeys     := iif( HB_ISHASH( hAppKeysPrev ), hb_HClone( hAppKeysPrev ), { => } )
   hAppKeys[ "_on_corrupt" ] := "warn"
   HIX_ConfigAppSet( "keys", hAppKeys )

   TRY
      lAbort := HIX_KeysOnCorruptAbortForTest()
   FINALLY
      IF HB_ISHASH( hAppKeysPrev )
         HIX_ConfigAppSet( "keys", hAppKeysPrev )
      ELSE
         HIX_ConfigAppSet( "keys", NIL )
      ENDIF
   END

   HixTU_Check( hCtx, lAbort == .F., ;
      "A06: keys _on_corrupt='warn' explícito mantiene fail-open en prod", ;
      ".F.", iif( lAbort, ".T.", ".F." ) )

RETURN
