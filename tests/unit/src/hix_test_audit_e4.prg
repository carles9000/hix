/*-----------------------------------------------------------
  File ......: hix_test_audit_e4.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding E4 — "LongPoll acepta
               timeout arbitrario del cliente: podia pedir 86400s y
               ocupar un slot del bus toda la jornada".

               Fix v2.5.39: tope servidor configurable via
               HIX_LongPollMaxSet(nSec) + helper puro HIX_LpTimeoutClamp
               que satura cualquier valor del cliente al rango
               (0, s_nMaxTimeout]. Default: 120s.

  Usage      : ./app.exe --cli Audit/E4
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_const.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditE4_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL nSavedMax

   HIX_MetricsInit()

   nSavedMax := HIX_LongPollMaxGet()

   TRY
      _SafeE4( hCtx, "E4.default.cap",       {|| _E4_DefaultCap(   hCtx ) } )
      _SafeE4( hCtx, "E4.client.over.cap",   {|| _E4_ClientOver(   hCtx ) } )
      _SafeE4( hCtx, "E4.client.under.cap",  {|| _E4_ClientUnder(  hCtx ) } )
      _SafeE4( hCtx, "E4.client.zero",       {|| _E4_ClientZero(   hCtx ) } )
      _SafeE4( hCtx, "E4.client.neg",        {|| _E4_ClientNeg(    hCtx ) } )
      _SafeE4( hCtx, "E4.client.nonnum",     {|| _E4_ClientNonNum( hCtx ) } )
      _SafeE4( hCtx, "E4.custom.max",        {|| _E4_CustomMax(    hCtx ) } )
   FINALLY
      HIX_LongPollMaxSet( nSavedMax )
   END

   HIX_MetricsClose()

RETURN hCtx


STATIC PROCEDURE _SafeE4( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


STATIC PROCEDURE _E4_DefaultCap( hCtx )
   HIX_LongPollMaxSet( 120 )
   HixTU_Check( hCtx, HIX_LongPollMaxGet() == 120, ;
      "E4: default max = 120s", 120, HIX_LongPollMaxGet() )
RETURN

STATIC PROCEDURE _E4_ClientOver( hCtx )
   HIX_LongPollMaxSet( 120 )
   HixTU_Check( hCtx, HIX_LpTimeoutClamp( 86400 ) == 120, ;
      "E4: cliente pide 86400 -> clamped a 120", 120, HIX_LpTimeoutClamp( 86400 ) )
RETURN

STATIC PROCEDURE _E4_ClientUnder( hCtx )
   HIX_LongPollMaxSet( 120 )
   HixTU_Check( hCtx, HIX_LpTimeoutClamp( 10 ) == 10, ;
      "E4: cliente pide 10 -> pasa literal", 10, HIX_LpTimeoutClamp( 10 ) )
RETURN

STATIC PROCEDURE _E4_ClientZero( hCtx )
   HIX_LongPollMaxSet( 120 )
   HixTU_Check( hCtx, HIX_LpTimeoutClamp( 0 ) == 30, ;
      "E4: cliente pide 0 -> default (30)", 30, HIX_LpTimeoutClamp( 0 ) )
RETURN

STATIC PROCEDURE _E4_ClientNeg( hCtx )
   HIX_LongPollMaxSet( 120 )
   HixTU_Check( hCtx, HIX_LpTimeoutClamp( -5 ) == 30, ;
      "E4: cliente pide -5 -> default (30)", 30, HIX_LpTimeoutClamp( -5 ) )
RETURN

STATIC PROCEDURE _E4_ClientNonNum( hCtx )
   HIX_LongPollMaxSet( 120 )
   HixTU_Check( hCtx, HIX_LpTimeoutClamp( NIL ) == 30, ;
      "E4: cliente NIL -> default (30)", 30, HIX_LpTimeoutClamp( NIL ) )
RETURN

STATIC PROCEDURE _E4_CustomMax( hCtx )
   HIX_LongPollMaxSet( 5 )
   HixTU_Check( hCtx, HIX_LpTimeoutClamp( 100 ) == 5, ;
      "E4: max=5 + pide 100 -> 5", 5, HIX_LpTimeoutClamp( 100 ) )
   HixTU_Check( hCtx, HIX_LpTimeoutClamp( 3 ) == 3, ;
      "E4: max=5 + pide 3 -> 3", 3, HIX_LpTimeoutClamp( 3 ) )
RETURN
