/*-----------------------------------------------------------
  File ......: hix_test_audit_d2.prg
  Author.....: Charly 9000
  Created....: 2026-11-28
  Description: Regression test for audit finding D2 — admision
               permitia encolar jobs tras llamar a Stop().

               Patron antes del fix:
                 Stop(): ::lRunning := .F.   // sin lock
                 Dispatch(): IF ! ::lRunning RETURN .F.
                             hb_mutexLock(::oMutex)
                             IF ! ::lRunning RETURN .F.   <- D1 fix
                             hb_mutexNotify(...)

               El double-check de Dispatch (D1) cubre la race si
               Stop() ejecuta el flip ANTES de que Dispatch adquiera
               el lock. Pero si Stop() modifica el flag mientras un
               Dispatch ya esta dentro de la seccion critica (justo
               despues de pasar el segundo check), queda una ventana
               microscopica entre check y notify.

               Fix v2.5.17:
                 Stop() flipa ::lRunning dentro de ::oMutex. Esto
                 serializa el flip con el par (check, notify) de
                 Dispatch — garantizando que si Stop() ha retornado
                 del unlock, ningun Dispatch posterior pasara el check
                 interno con lRunning==.T.

  Usage      : ./app.exe --cli Audit/D2
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"

STATIC s_oLockGate    := NIL
STATIC s_lStopperDone := .F.
STATIC s_oStopperMtx  := NIL


FUNCTION HIX_TestAuditD2_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_LoadConfig()
   HIX_MetricsInit()

   TRY
      _SafeD2( hCtx, "D2.stop.waits.lock",  {|| _D2_StopWaitsForDispatchLock( hCtx ) } )
      _SafeD2( hCtx, "D2.post.stop.reject", {|| _D2_PostStopDispatchRejected( hCtx ) } )
   FINALLY
   END

   HIX_MetricsClose()

RETURN hCtx


STATIC PROCEDURE _SafeD2( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


// Thread stopper: espera un instante y luego llama oPool:Stop().
STATIC PROCEDURE _D2_StopperThread( oPool )

   oPool:Stop()

   hb_mutexLock( s_oStopperMtx )
   s_lStopperDone := .T.
   hb_mutexUnlock( s_oStopperMtx )

RETURN


// D2.stop.waits.lock — demuestra que Stop() queda bloqueado si otro
// thread posee ::oMutex. Sin el fix (Stop sin lock), Stop() progresaba
// inmediatamente y marcaba lRunning=.F. mientras un Dispatch estaba
// dentro de su seccion critica.
STATIC PROCEDURE _D2_StopWaitsForDispatchLock( hCtx )

   LOCAL oPool
   LOCAL hStopper
   LOCAL lDoneWhileLocked

   oPool := THixPool():New( "audit_d2_lock", ;
      {|aJob| HB_SYMBOL_UNUSED( aJob ) } )
   oPool:nQueueMax := 100
   oPool:nWorkers  := 0     // sin workers reales => Stop() no bloquea en join
   oPool:lRunning  := .T.

   s_oStopperMtx  := hb_mutexCreate()
   s_lStopperDone := .F.

   // Simular un Dispatch en curso: tomar el lock que Dispatch tomaria.
   hb_mutexLock( oPool:oMutex )

   // Lanzar Stop() en un thread. Con el fix, debe bloquearse esperando
   // ::oMutex. Sin el fix, hace flip+NIL sentinels + sale.
   hStopper := hb_threadStart( @_D2_StopperThread(), oPool )

   // Dar tiempo de sobra para que, si el fix esta mal, Stop() termine.
   hb_idleSleep( 0.2 )

   hb_mutexLock( s_oStopperMtx )
   lDoneWhileLocked := s_lStopperDone
   hb_mutexUnlock( s_oStopperMtx )

   // Con el fix: Stop() sigue bloqueado => lDoneWhileLocked == .F.
   // lRunning sigue .T. porque el flip aun no se ejecuto.
   HixTU_Check( hCtx, ! lDoneWhileLocked, ;
      "D2: Stop() no completa mientras otro thread posee ::oMutex", ;
      ".F. (bloqueado)", iif( lDoneWhileLocked, ".T. (ejecutado — bug)", ".F." ) )

   HixTU_Check( hCtx, oPool:lRunning, ;
      "D2: lRunning sigue .T. mientras Stop() esta bloqueado en lock", ;
      ".T.", iif( oPool:lRunning, ".T.", ".F. (flip prematuro)" ) )

   // Soltar el lock => Stop() progresa y completa.
   hb_mutexUnlock( oPool:oMutex )

   hb_threadJoin( hStopper )

   HixTU_Check( hCtx, ! oPool:lRunning, ;
      "D2: tras unlock + Stop() completo, lRunning==.F.", ;
      ".F.", iif( oPool:lRunning, ".T.", ".F." ) )

RETURN


// D2.post.stop.reject — tras Stop() completo, cualquier Dispatch
// posterior devuelve .F. deterministicamente (verificacion directa
// del contrato post-condicion).
STATIC PROCEDURE _D2_PostStopDispatchRejected( hCtx )

   LOCAL oPool
   LOCAL lRes

   oPool := THixPool():New( "audit_d2_post", ;
      {|aJob| HB_SYMBOL_UNUSED( aJob ) } )
   oPool:nQueueMax := 10
   oPool:nWorkers  := 0
   oPool:lRunning  := .T.

   // Pre-condicion: Dispatch funciona
   lRes := oPool:Dispatch( { "pre" } )
   HixTU_Check( hCtx, lRes, "D2: Dispatch antes de Stop() funciona", ".T.", iif(lRes,".T.",".F.") )

   oPool:Stop()

   // Post-condicion D2: tras Stop(), Dispatch rechaza.
   lRes := oPool:Dispatch( { "post" } )
   HixTU_Check( hCtx, ! lRes, ;
      "D2: Dispatch tras Stop() rechazado", ".F.", iif( lRes, ".T.", ".F." ) )

RETURN
