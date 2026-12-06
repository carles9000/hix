/*-----------------------------------------------------------
  File ......: hix_test_audit_d3.prg
  Author.....: Charly 9000
  Created....: 2026-11-28
  Description: Regression test for audit finding D3 — shutdown
               sin plazo global.

               Patron antes del fix:
                 FOR EACH worker:
                    hb_threadWait( worker, nStopGraceMs / 1000 )
                    ...

               Con N workers colgados, el join era SERIE: cada
               worker esperaba hasta nStopGraceMs, con tiempo
               total hasta `N * nStopGraceMs`. Con default
               30000 ms * 64 workers => 32 min en peor caso.

               Fix v2.5.18:
                 nDeadline = now + nStopGraceMs (fijo al inicio)
                 FOR EACH worker:
                    nRemain = nDeadline - now
                    hb_threadWait( worker, max(0, nRemain) )
                    ...

                 Con nRemain=0 el wait es poll no bloqueante —
                 distingue workers ya-terminados (reap normal) de
                 colgados (force-quit). Peor caso: `nStopGraceMs`
                 total para todo el pool.

  Usage      : ./app.exe --cli Audit/D3
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditD3_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_LoadConfig()
   HIX_MetricsInit()

   TRY
      _SafeD3( hCtx, "D3.global.deadline",  {|| _D3_GlobalDeadline(  hCtx ) } )
      _SafeD3( hCtx, "D3.clean.exit.fast",  {|| _D3_CleanExitFast(   hCtx ) } )
   FINALLY
   END

   HIX_MetricsClose()

RETURN hCtx


STATIC PROCEDURE _SafeD3( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


// Handler que se cuelga ignorando lRunning — simula un bug del dispatcher.
STATIC PROCEDURE _D3_HangHandler()

   LOCAL nEnd := hb_MilliSeconds() + 30000

   DO WHILE hb_MilliSeconds() < nEnd
      hb_idleSleep( 0.5 )
   ENDDO

RETURN


// D3.global.deadline — N workers todos colgados: Stop() debe volver
// en ~nStopGraceMs total, NO en nStopGraceMs * N.
STATIC PROCEDURE _D3_GlobalDeadline( hCtx )

   LOCAL oPool
   LOCAL i
   LOCAL nT0, nElapsed
   LOCAL nGraceMs := 500   // 500 ms global
   LOCAL nNW      := 4     // 4 workers colgados

   oPool := THixPool():New( "audit_d3_hang", ;
      {|aJob| HB_SYMBOL_UNUSED( aJob ), _D3_HangHandler() } )
   // Fuerzo cantidad y sobreescribo grace.
   oPool:nWorkers     := nNW
   oPool:nStopGraceMs := nGraceMs
   oPool:Init()

   // Encolar N jobs para que CADA worker tenga uno — todos se cuelgan.
   FOR i := 1 TO nNW
      oPool:Dispatch( { i } )
   NEXT

   // Esperar a que todos cojan el job.
   hb_idleSleep( 0.3 )

   nT0 := hb_MilliSeconds()
   oPool:Stop()
   nElapsed := hb_MilliSeconds() - nT0

   HixTU_Check( hCtx, oPool:nDirtyExits == nNW, ;
      "D3: todos los workers colgados registran dirty exit", ;
      hb_NToS( nNW ), hb_NToS( oPool:nDirtyExits ) )

   // Antes del fix: ~nGraceMs * nNW (= 2000 ms) + overhead.
   // Despues del fix: ~nGraceMs + overhead (<1500 ms margen generoso).
   HixTU_Check( hCtx, nElapsed < nGraceMs + 1500, ;
      "D3: Stop() con N workers colgados vuelve en ~nStopGraceMs (no N*grace)", ;
      "<" + hb_NToS( nGraceMs + 1500 ) + "ms", ;
      hb_NToS( nElapsed ) + "ms" )

   // Verificacion de regresion: tiempo observable DEBE ser < N*grace;
   // si fuera ~N*grace, el fix no esta aplicado.
   HixTU_Check( hCtx, nElapsed < nGraceMs * nNW, ;
      "D3: elapsed < nGraceMs * nWorkers (patron viejo violaria esto)", ;
      "<" + hb_NToS( nGraceMs * nNW ) + "ms", ;
      hb_NToS( nElapsed ) + "ms" )

RETURN


// D3.clean.exit.fast — baseline: workers cooperativos salen todos en
// paralelo (reciben NIL sentinel) y Stop() vuelve en << grace.
STATIC PROCEDURE _D3_CleanExitFast( hCtx )

   LOCAL oPool
   LOCAL nT0, nElapsed

   oPool := THixPool():New( "audit_d3_clean", ;
      {|aJob| HB_SYMBOL_UNUSED( aJob ), hb_idleSleep( 0.01 ) } )
   oPool:nWorkers     := 4
   oPool:nStopGraceMs := 2000
   oPool:Init()

   // Pequena espera para que los workers esten listos en subscribe.
   hb_idleSleep( 0.1 )

   nT0 := hb_MilliSeconds()
   oPool:Stop()
   nElapsed := hb_MilliSeconds() - nT0

   HixTU_Check( hCtx, oPool:nDirtyExits == 0, ;
      "D3: workers cooperativos salen sin dirty exits", ;
      "0", hb_NToS( oPool:nDirtyExits ) )

   HixTU_Check( hCtx, nElapsed < 1000, ;
      "D3: Stop() cooperativo vuelve en <1s (muy por debajo de grace=2000)", ;
      "<1000ms", hb_NToS( nElapsed ) + "ms" )

RETURN
