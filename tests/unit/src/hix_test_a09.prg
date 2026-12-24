/*-----------------------------------------------------------
  File .......: hix_test_a09.prg
  Author.....: Charly 9000
  Created....: 2026-12-13
  Description: Unit test for security audit finding A-09 — fail-closed
               cuando el OS CSPRNG no está disponible.

               Antes del fix, HIX_EntropyChunk caía a hb_RandomInt +
               hb_MilliSeconds en cualquier entorno. SID, CSRF, JTI
               admin y formId heredaban esa entropía débil.

               Invariantes (post-fix):
                 1) HIX_EntropyChunk devuelve 32 hex chars cuando el
                    CSPRNG está disponible.
                 2) force_unavailable + env=prod → EntropyChunk NIL.
                 3) force_unavailable + env=dev  → fallback string
                    (legacy explícitamente permitido).
                 4) HIX_SessionNewId devuelve "" en fail-closed.
                 5) HIX_TokenGenRandom devuelve "" en fail-closed.
                 6) HIX_RandForceUnavailableForTest restaura estado.
                 7) HIX_RandAvailable refleja override y restore.

               Nota: el guard de arranque en THixServer:Start()
               (`HIX_RandAvailable()==.F. && env=prod → refuse bind`)
               se verifica por compilación — probarlo en caliente
               exigiría ciclar el server. El predicado que decide
               está cubierto por force_hook_restores.

  Usage      : ./app.exe --cli A09
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_const.ch"


FUNCTION HIX_TestA09_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL xPrev, cEnvPrev

   cEnvPrev := _A09_GetEnv()
   xPrev    := HIX_RandForceUnavailableForTest( NIL )

   TRY
      _SafeA09( hCtx, "A09.normal_available",      {|| _A09_NormalAvailable( hCtx )    } )
      _SafeA09( hCtx, "A09.prod_returns_nil",      {|| _A09_ProdReturnsNil( hCtx )     } )
      _SafeA09( hCtx, "A09.dev_falls_back",        {|| _A09_DevFallsBack( hCtx )       } )
      _SafeA09( hCtx, "A09.session_refuses_sid",   {|| _A09_SessionRefusesSid( hCtx )  } )
      _SafeA09( hCtx, "A09.token_refuses_random",  {|| _A09_TokenRefusesRandom( hCtx ) } )
      _SafeA09( hCtx, "A09.force_hook_restores",   {|| _A09_ForceHookRestores( hCtx )  } )
   FINALLY
      HIX_RandForceUnavailableForTest( xPrev )
      _A09_SetEnv( cEnvPrev )
      HIX_EntropyResetWarnForTest()
   END

RETURN hCtx


STATIC PROCEDURE _SafeA09( hCtx, cTag, bTest )

   LOCAL oError, cDetail

   TRY
      Eval( bTest )
   CATCH oError
      cDetail := oError:description
      HixTU_Check( hCtx, .F., cTag + " threw: " + cDetail, "no throw", cDetail )
   END

RETURN


// Helpers para rotar app.env por mutación directa del hash en memoria.
// HIX_GetConfig devuelve una referencia al hash global; mutar sus claves
// cambia lo que UConfig("app","env",…) ve sin reescribir el config.json.

STATIC FUNCTION _A09_GetEnv()

   LOCAL hCfg := HIX_GetConfig()

   IF HB_ISHASH( hCfg ) .AND. hb_HHasKey( hCfg, "app" ) .AND. ;
      hb_HHasKey( hCfg[ "app" ], "env" )

      RETURN hCfg[ "app" ][ "env" ]

   ENDIF

RETURN "prod"


STATIC PROCEDURE _A09_SetEnv( cEnv )

   LOCAL hCfg := HIX_GetConfig()

   IF ! HB_ISHASH( hCfg )
      RETURN
   ENDIF

   IF ! hb_HHasKey( hCfg, "app" )
      hCfg[ "app" ] := { => }
   ENDIF

   hCfg[ "app" ][ "env" ] := cEnv

RETURN


STATIC PROCEDURE _A09_NormalAvailable( hCtx )

   LOCAL cChunk

   HIX_RandForceUnavailableForTest( NIL )
   _A09_SetEnv( "prod" )

   HixTU_Check( hCtx, HIX_RandAvailable(), ;
      "A09: CSPRNG disponible en entorno normal", ".T.", hb_CStr( HIX_RandAvailable() ) )

   cChunk := HIX_EntropyChunk()
   HixTU_Check( hCtx, HB_ISSTRING( cChunk ) .AND. Len( cChunk ) == 32, ;
      "A09: EntropyChunk normal = 32 hex chars", "32", ;
      hb_NToS( iif( HB_ISSTRING( cChunk ), Len( cChunk ), 0 ) ) )

RETURN


STATIC PROCEDURE _A09_ProdReturnsNil( hCtx )

   LOCAL xChunk

   HIX_EntropyResetWarnForTest()
   HIX_RandForceUnavailableForTest( .F. )
   _A09_SetEnv( "prod" )

   HixTU_Check( hCtx, ! HIX_RandAvailable(), ;
      "A09: force unavailable → RandAvailable .F.", ".F.", hb_CStr( HIX_RandAvailable() ) )

   xChunk := HIX_EntropyChunk()
   HixTU_Check( hCtx, xChunk == NIL, ;
      "A09: prod sin CSPRNG → EntropyChunk NIL", "NIL", ;
      iif( xChunk == NIL, "NIL", "<string>" ) )

   HIX_RandForceUnavailableForTest( NIL )

RETURN


STATIC PROCEDURE _A09_DevFallsBack( hCtx )

   LOCAL xChunk

   HIX_EntropyResetWarnForTest()
   HIX_RandForceUnavailableForTest( .F. )
   _A09_SetEnv( "dev" )

   xChunk := HIX_EntropyChunk()
   HixTU_Check( hCtx, HB_ISSTRING( xChunk ) .AND. ! Empty( xChunk ), ;
      "A09: dev sin CSPRNG → fallback string (degradado)", ".T.", ;
      iif( HB_ISSTRING( xChunk ) .AND. ! Empty( xChunk ), ".T.", ".F." ) )

   HIX_RandForceUnavailableForTest( NIL )
   _A09_SetEnv( "prod" )

RETURN


STATIC PROCEDURE _A09_SessionRefusesSid( hCtx )

   LOCAL cSid

   HIX_EntropyResetWarnForTest()
   HIX_RandForceUnavailableForTest( .F. )
   _A09_SetEnv( "prod" )

   cSid := HIX_SessionNewId()
   HixTU_Check( hCtx, Empty( cSid ), ;
      "A09: SessionNewId vacío cuando CSPRNG no disponible", "''", ;
      iif( Empty( cSid ), "''", "<non-empty>" ) )

   HIX_RandForceUnavailableForTest( NIL )

RETURN


STATIC PROCEDURE _A09_TokenRefusesRandom( hCtx )

   LOCAL cTok

   HIX_EntropyResetWarnForTest()
   HIX_RandForceUnavailableForTest( .F. )
   _A09_SetEnv( "prod" )

   cTok := HIX_TokenGenRandom( 16 )
   HixTU_Check( hCtx, Empty( cTok ), ;
      "A09: TokenGenRandom vacío cuando CSPRNG no disponible", "''", ;
      iif( Empty( cTok ), "''", "<non-empty>" ) )

   HIX_RandForceUnavailableForTest( NIL )

RETURN


STATIC PROCEDURE _A09_ForceHookRestores( hCtx )

   LOCAL lBefore, lAfterForce, lAfterRestore

   HIX_RandForceUnavailableForTest( NIL )
   lBefore := HIX_RandAvailable()

   HIX_RandForceUnavailableForTest( .F. )
   lAfterForce := HIX_RandAvailable()

   HIX_RandForceUnavailableForTest( NIL )
   lAfterRestore := HIX_RandAvailable()

   HixTU_Check( hCtx, lBefore, "A09: estado inicial disponible", ".T.", hb_CStr( lBefore ) )
   HixTU_Check( hCtx, ! lAfterForce, "A09: hook .F. fuerza no disponible", ".F.", hb_CStr( lAfterForce ) )
   HixTU_Check( hCtx, lAfterRestore, "A09: hook NIL restaura estado real", ".T.", hb_CStr( lAfterRestore ) )

RETURN
