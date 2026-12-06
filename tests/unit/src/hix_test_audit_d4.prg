/*-----------------------------------------------------------
  File ......: hix_test_audit_d4.prg
  Author.....: Charly 9000
  Created....: 2026-11-28
  Description: Regression test for audit finding D4 — confirmar
               salida de workers tras deadline; registrar los
               que no responden al quit request.

               Patron antes del fix:
                 ON TIMEOUT:
                    hb_threadQuitRequest( h )
                    hb_threadDetach( h )
                    nDirtyExits++

                 Si el worker esta en un syscall no interrumpible,
                 el quit se ignora. Stop() no podia distinguirlo
                 de un dirty exit "contenido" (worker que responde
                 al quit y es reap-eable).

               Fix v2.5.19:
                 nConfirmPollMs ventana post-quit por worker.
                 hb_threadWait( h, nConfirmSec ) distingue:
                   - >0 : worker respondio al quit -> hb_threadJoin
                          (dirty exit confirmado).
                   - ==0 : ignoro el quit -> hb_threadDetach +
                          incremento de nUnconfirmedExits.

               Harbour quit es cooperativo (VM check-point), asi
               que handlers en hb_idleSleep responden en <10 ms.
               Para forzar deterministicamente el camino unconfirmed
               usamos nConfirmPollMs=0 (poll instantaneo que no da
               ni un tick al VM para propagar el quit).

  Usage      : ./app.exe --cli Audit/D4
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditD4_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_LoadConfig()
   HIX_MetricsInit()

   TRY
      _SafeD4( hCtx, "D4.unconfirmed.zero.poll",   {|| _D4_UnconfirmedZeroPoll( hCtx ) } )
      _SafeD4( hCtx, "D4.confirmed.with.window",   {|| _D4_ConfirmedWithWindow( hCtx ) } )
      _SafeD4( hCtx, "D4.counters.reset.per.stop", {|| _D4_CountersResetPerStop( hCtx ) } )
   FINALLY
   END

   HIX_MetricsClose()

RETURN hCtx


STATIC PROCEDURE _SafeD4( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


// Handler colgado en hb_idleSleep (en Harbour el quit se propaga
// via check-points internos de hb_idleSleep en <10 ms, pero con
// nConfirmPollMs=0 el wait no le da tiempo a ver el quit).
STATIC PROCEDURE _D4_StuckHandler()

   hb_idleSleep( 30 )

RETURN


// D4.unconfirmed.zero.poll — nConfirmPollMs=0 fuerza camino unconfirmed:
// despues del quit request, hb_threadWait(h, 0) devuelve 0 porque no
// hay ventana de scheduling para que el VM propague el quit. Todos
// los workers se detach + cuentan como unconfirmed.
STATIC PROCEDURE _D4_UnconfirmedZeroPoll( hCtx )

   LOCAL oPool
   LOCAL i
   LOCAL nNW := 3

   oPool := THixPool():New( "audit_d4_zero", ;
      {|aJob| HB_SYMBOL_UNUSED( aJob ), _D4_StuckHandler() } )
   oPool:nWorkers        := nNW
   oPool:nStopGraceMs    := 200
   oPool:nConfirmPollMs  := 0      // sin ventana -> todos unconfirmed
   oPool:Init()

   FOR i := 1 TO nNW
      oPool:Dispatch( { i } )
   NEXT

   hb_idleSleep( 0.3 )

   oPool:Stop()

   HixTU_Check( hCtx, oPool:nDirtyExits == nNW, ;
      "D4: workers tras plazo cuentan como dirty exits", ;
      hb_NToS( nNW ), hb_NToS( oPool:nDirtyExits ) )

   HixTU_Check( hCtx, oPool:nUnconfirmedExits == nNW, ;
      "D4: con nConfirmPollMs=0 todos salen como unconfirmed", ;
      hb_NToS( nNW ), hb_NToS( oPool:nUnconfirmedExits ) )

   HixTU_Check( hCtx, oPool:nUnconfirmedExits <= oPool:nDirtyExits, ;
      "D4: unconfirmed <= dirty (subconjunto)", ;
      "unconf<=dirty", ;
      hb_NToS( oPool:nUnconfirmedExits ) + "<=" + hb_NToS( oPool:nDirtyExits ) )

RETURN


// D4.confirmed.with.window — misma config pero nConfirmPollMs holgado:
// workers responden al quit (hb_idleSleep check-point interno) dentro
// de la ventana, se hacen join y nUnconfirmedExits queda en 0. Prueba
// que el counter no se incrementa en el camino feliz "dirty confirmado".
STATIC PROCEDURE _D4_ConfirmedWithWindow( hCtx )

   LOCAL oPool
   LOCAL i
   LOCAL nNW := 3

   oPool := THixPool():New( "audit_d4_conf", ;
      {|aJob| HB_SYMBOL_UNUSED( aJob ), _D4_StuckHandler() } )
   oPool:nWorkers        := nNW
   oPool:nStopGraceMs    := 200
   oPool:nConfirmPollMs  := 500    // amplio — quit se propaga a tiempo
   oPool:Init()

   FOR i := 1 TO nNW
      oPool:Dispatch( { i } )
   NEXT

   hb_idleSleep( 0.3 )

   oPool:Stop()

   HixTU_Check( hCtx, oPool:nDirtyExits == nNW, ;
      "D4: tras plazo todos son dirty (independiente de confirmacion)", ;
      hb_NToS( nNW ), hb_NToS( oPool:nDirtyExits ) )

   HixTU_Check( hCtx, oPool:nUnconfirmedExits == 0, ;
      "D4: con ventana suficiente, quit confirma y unconfirmed=0", ;
      "0", hb_NToS( oPool:nUnconfirmedExits ) )

RETURN


// D4.counters.reset.per.stop — nDirtyExits y nUnconfirmedExits se
// resetean en cada Stop() para que operadores puedan reusar el pool
// y leer la metrica del ciclo actual sin arrastrar historia.
STATIC PROCEDURE _D4_CountersResetPerStop( hCtx )

   LOCAL oPool
   LOCAL i
   LOCAL nNW := 2

   oPool := THixPool():New( "audit_d4_reset", ;
      {|aJob| HB_SYMBOL_UNUSED( aJob ), _D4_StuckHandler() } )
   oPool:nWorkers        := nNW
   oPool:nStopGraceMs    := 150
   oPool:nConfirmPollMs  := 0
   oPool:Init()

   FOR i := 1 TO nNW
      oPool:Dispatch( { i } )
   NEXT

   hb_idleSleep( 0.3 )
   oPool:Stop()

   // Ciclo 2: workers cooperativos.
   oPool:bWorkerFunc    := {|aJob| HB_SYMBOL_UNUSED( aJob ), hb_idleSleep( 0.01 ) }
   oPool:nStopGraceMs   := 2000
   oPool:nConfirmPollMs := 500
   oPool:Init()
   hb_idleSleep( 0.1 )
   oPool:Stop()

   HixTU_Check( hCtx, oPool:nDirtyExits == 0, ;
      "D4: nDirtyExits se resetea entre Stop() y Stop()", ;
      "0", hb_NToS( oPool:nDirtyExits ) )

   HixTU_Check( hCtx, oPool:nUnconfirmedExits == 0, ;
      "D4: nUnconfirmedExits se resetea entre Stop() y Stop()", ;
      "0", hb_NToS( oPool:nUnconfirmedExits ) )

RETURN
