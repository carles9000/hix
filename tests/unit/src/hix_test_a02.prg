/*-----------------------------------------------------------
  File .......: hix_test_a02.prg
  Author.....: Charly 9000
  Created....: 2026-12-12
  Description: Unit test for security audit finding A-02 —
               `HIX_KeyUsable` accepts weak and published-pattern
               keys.

               Root cause: hix_keys.prg:683-684 only requires
               non-empty, non-whitespace strings.
                 FUNCTION HIX_KeyUsable( cKey )
                 RETURN HB_ISSTRING( cKey ) .AND. Len( AllTrim( cKey ) ) > 0

               Published-default pattern "H!x@…" present in
               example configs is only logged as a warning at load
               time (hix_keys.prg:175-180), the key is still
               stored and used by JWT/CSRF/session engines.

               Invariantes (post-fix):
                 1) Clave vacía / solo espacios → .F. (ya pasa).
                 2) Clave corta (< 32 bytes en prod) → .F.
                 3) Clave con patrón publicado "H!x@" → .F. en prod.
                 4) Clave fuerte (≥ 32 bytes, no publicada) → .T.

               Bug actual: (2) y (3) devuelven .T. — una app que
               copie un ejemplo a producción firma JWT/CSRF con
               un secreto público.

  Usage      : ./app.exe --cli A02
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestA02_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL cEnvPrev

   HIX_MetricsInit()

   cEnvPrev := _A02_GetEnv()

   TRY
      _SafeA02( hCtx, "A02.empty",            {|| _A02_Empty( hCtx )          } )
      _SafeA02( hCtx, "A02.short_prod_rejects",{|| _A02_ShortProdRejects( hCtx ) } )
      _SafeA02( hCtx, "A02.short_dev_accepts", {|| _A02_ShortDevAccepts( hCtx )  } )
      _SafeA02( hCtx, "A02.published",         {|| _A02_Published( hCtx )     } )
      _SafeA02( hCtx, "A02.strong",            {|| _A02_Strong( hCtx )        } )
   FINALLY
      _A02_SetEnv( cEnvPrev )
      HIX_MetricsClose()
   END

RETURN hCtx


// Helpers env-aware: mutan el hash app.env in-memory para alternar
// la regla de longitud mínima sin tocar disco (mismo patrón que A09).

STATIC FUNCTION _A02_GetEnv()

   LOCAL hCfg := HIX_GetConfig()

   IF HB_ISHASH( hCfg ) .AND. hb_HHasKey( hCfg, "app" ) .AND. ;
      hb_HHasKey( hCfg[ "app" ], "env" )
      RETURN hCfg[ "app" ][ "env" ]
   ENDIF

RETURN "prod"


STATIC PROCEDURE _A02_SetEnv( cEnv )

   LOCAL hCfg := HIX_GetConfig()

   IF ! HB_ISHASH( hCfg )
      RETURN
   ENDIF
   IF ! hb_HHasKey( hCfg, "app" )
      hCfg[ "app" ] := { => }
   ENDIF
   hCfg[ "app" ][ "env" ] := cEnv

RETURN


STATIC PROCEDURE _SafeA02( hCtx, cTag, bTest )

   LOCAL oError, cDetail

   TRY
      Eval( bTest )
   CATCH oError
      cDetail := oError:description
      HixTU_Check( hCtx, .F., cTag + " threw: " + cDetail, "no throw", cDetail )
   END

RETURN


// ============================================================
// (1) Control: vacio/espacios ya se rechazan. Debe seguir asi.
// ============================================================
STATIC PROCEDURE _A02_Empty( hCtx )

   HixTU_Check( hCtx, HIX_KeyUsable( "" ) == .F., ;
      "A02: clave vacia rechazada (control)", ".F.", ;
      iif( HIX_KeyUsable( "" ), ".T.", ".F." ) )

   HixTU_Check( hCtx, HIX_KeyUsable( "   " ) == .F., ;
      "A02: clave solo-espacios rechazada (control)", ".F.", ;
      iif( HIX_KeyUsable( "   " ), ".T.", ".F." ) )

RETURN


// ============================================================
// (2a) Segunda pasada A-02: en env=prod, claves < 32 chars son
// rechazadas. Core slots regeneran automáticamente con 64 hex.
// ============================================================
STATIC PROCEDURE _A02_ShortProdRejects( hCtx )

   _A02_SetEnv( "prod" )

   HixTU_Check( hCtx, HIX_KeyUsable( "abc" ) == .F., ;
      "A02: prod rechaza clave 3 bytes (segunda pasada)", ".F.", ;
      iif( HIX_KeyUsable( "abc" ), ".T.", ".F." ) )

   HixTU_Check( hCtx, HIX_KeyUsable( "0123456789abcdef" ) == .F., ;
      "A02: prod rechaza clave 16 bytes (<32)", ".F.", ;
      iif( HIX_KeyUsable( "0123456789abcdef" ), ".T.", ".F." ) )

   // Umbral: exactamente 32 chars ya es aceptable
   HixTU_Check( hCtx, HIX_KeyUsable( "01234567890123456789012345678901" ) == .T., ;
      "A02: prod acepta clave de 32 chars (umbral)", ".T.", ;
      iif( HIX_KeyUsable( "01234567890123456789012345678901" ), ".T.", ".F." ) )

RETURN


// ============================================================
// (2b) En env=dev, claves cortas siguen aceptándose para no
// romper fixtures ni casos de uso locales legítimos.
// ============================================================
STATIC PROCEDURE _A02_ShortDevAccepts( hCtx )

   _A02_SetEnv( "dev" )

   HixTU_Check( hCtx, HIX_KeyUsable( "abc" ) == .T., ;
      "A02: dev acepta clave 3 bytes (fixtures locales)", ".T.", ;
      iif( HIX_KeyUsable( "abc" ), ".T.", ".F." ) )

   HixTU_Check( hCtx, HIX_KeyUsable( "0123456789abcdef" ) == .T., ;
      "A02: dev acepta clave 16 bytes", ".T.", ;
      iif( HIX_KeyUsable( "0123456789abcdef" ), ".T.", ".F." ) )

RETURN


// ============================================================
// (3) Patron publicado — "H!x@" aparece en ejemplos del repo.
// ============================================================
STATIC PROCEDURE _A02_Published( hCtx )

   LOCAL cPub := "H!x@-example-JWT-key-do-not-use-in-prod"

   HixTU_Check( hCtx, HIX_KeyUsable( cPub ) == .F., ;
      "A02: clave con patron publicado 'H!x@' debe rechazarse", ".F.", ;
      iif( HIX_KeyUsable( cPub ), ".T.", ".F." ) )

RETURN


// ============================================================
// (4) Clave fuerte — 32 bytes random-hex, sin patron publicado.
// Debe seguir aceptandose post-fix.
// ============================================================
STATIC PROCEDURE _A02_Strong( hCtx )

   LOCAL cStrong := "c5f9a0b1e2d3f4a5b6c7d8e9f0a1b2c3d4e5f607182939"

   HixTU_Check( hCtx, HIX_KeyUsable( cStrong ) == .T., ;
      "A02: clave fuerte (46 hex, sin patron) debe aceptarse", ".T.", ;
      iif( HIX_KeyUsable( cStrong ), ".T.", ".F." ) )

RETURN
