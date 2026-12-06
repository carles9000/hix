/*-----------------------------------------------------------
  File ......: hix_test_audit_d1.prg
  Author.....: Charly 9000
  Created....: 2026-11-28
  Description: Regression test for audit finding D1 — race de
               admision en THixPool:Dispatch().

               Patron antes del fix:
                 1. hb_mutexQueueInfo(oQueue, @nJobs)   <- lee
                 2. IF nJobs >= nQueueMax ...           <- decide
                 3. hb_mutexNotify(oQueue, aJob)        <- escribe

               Entre (1) y (3) otro thread puede completar la
               misma secuencia. Con N threads y cola a
               nQueueMax-1, hasta N jobs se encolan y la cola
               supera el limite.

               Fix v2.5.16:
                 check + notify bajo ::oMutex (mismo lock que
                 ya protegia nDispatched). Doble-check de
                 lRunning dentro del lock para cubrir la condicion
                 "Stop() en paralelo" (parte de D2).

               Reproduccion fiable: pool con lRunning=.T. pero
               SIN Init() => no hay workers consumiendo. 20 threads
               concurrentes llaman Dispatch() sobre nQueueMax=5.
               Al final deben existir exactamente 5 jobs encolados
               y 15 rechazados.

  Usage      : ./app.exe --cli Audit/D1
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"

STATIC s_oBarrier   := NIL   // mutex usado como start-gate
STATIC s_nAccepted  := 0
STATIC s_nRejected  := 0
STATIC s_oCounter   := NIL


FUNCTION HIX_TestAuditD1_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_LoadConfig()
   HIX_MetricsInit()

   TRY
      _SafeD1( hCtx, "D1.race.admission",  {|| _D1_RaceAdmission(  hCtx ) } )
      _SafeD1( hCtx, "D1.rejects.when.full",{|| _D1_RejectsWhenFull( hCtx ) } )
      _SafeD1( hCtx, "D1.stop.during.race",{|| _D1_StopDuringRace( hCtx ) } )
   FINALLY
   END

   HIX_MetricsClose()

RETURN hCtx


STATIC PROCEDURE _SafeD1( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


// Thread worker: espera a que el start-gate se libere, luego hace
// un Dispatch sobre el pool compartido y acumula resultado en
// s_nAccepted / s_nRejected.
STATIC PROCEDURE _D1_StresserWorker( oPool )

   LOCAL lRes
   LOCAL xDummy

   // Start-gate: todos los threads se bloquean aqui hasta que el
   // dispatcher principal haga hb_mutexNotify(s_oBarrier, NIL).
   hb_mutexSubscribe( s_oBarrier, 5, @xDummy )
   HB_SYMBOL_UNUSED( xDummy )

   lRes := oPool:Dispatch( { "race" } )

   hb_mutexLock( s_oCounter )
   IF lRes
      s_nAccepted++
   ELSE
      s_nRejected++
   ENDIF
   hb_mutexUnlock( s_oCounter )

RETURN


// D1.race.admission — 20 threads concurrentes sobre pool con
// nQueueMax=5 y sin workers consumiendo. Exactamente 5 aceptados,
// 15 rechazados, y la cola termina con exactamente 5 jobs.
STATIC PROCEDURE _D1_RaceAdmission( hCtx )

   LOCAL oPool
   LOCAL aThreads := {}
   LOCAL i
   LOCAL nQueueMax := 5
   LOCAL nStressers := 20
   LOCAL nWorkers := 0, nJobs := 0

   oPool := THixPool():New( "audit_d1_race", ;
      {|aJob| HB_SYMBOL_UNUSED( aJob ) } )
   oPool:nQueueMax := nQueueMax
   // IMPORTANTE: lRunning=.T. sin Init() => no hay workers que consuman
   // la cola. Dispatch() solo encola o rechaza — resultado determinista.
   oPool:lRunning := .T.

   s_oBarrier  := hb_mutexCreate()
   s_oCounter  := hb_mutexCreate()
   s_nAccepted := 0
   s_nRejected := 0

   // Spawn N stressers bloqueados en el start-gate
   FOR i := 1 TO nStressers
      AAdd( aThreads, hb_threadStart( @_D1_StresserWorker(), oPool ) )
   NEXT

   // Dar tiempo a que todos los threads esten esperando el gate
   hb_idleSleep( 0.1 )

   // Liberar la barrera: N notifies para N suscriptores. Esto
   // minimiza la ventana entre threads => maxima contention en
   // Dispatch().
   FOR i := 1 TO nStressers
      hb_mutexNotify( s_oBarrier, NIL )
   NEXT

   // Esperar a todos
   FOR EACH i IN aThreads
      hb_threadJoin( i )
   NEXT

   HixTU_Check( hCtx, s_nAccepted == nQueueMax, ;
      "D1: aceptados == nQueueMax (sin race que supere el limite)", ;
      hb_NToS( nQueueMax ), hb_NToS( s_nAccepted ) )

   HixTU_Check( hCtx, s_nRejected == nStressers - nQueueMax, ;
      "D1: rechazados == nStressers - nQueueMax", ;
      hb_NToS( nStressers - nQueueMax ), hb_NToS( s_nRejected ) )

   // Invariante hard: cola nunca supera nQueueMax
   hb_mutexQueueInfo( oPool:oQueue, @nWorkers, @nJobs )
   HixTU_Check( hCtx, nJobs == nQueueMax, ;
      "D1: cola final contiene exactamente nQueueMax jobs", ;
      hb_NToS( nQueueMax ), hb_NToS( nJobs ) )

   // Teardown: marcar parado y dejar que GC limpie la cola
   oPool:lRunning := .F.

RETURN


// D1.rejects.when.full — escenario baseline: sin race, cola ya a tope,
// Dispatch rechaza correctamente.
STATIC PROCEDURE _D1_RejectsWhenFull( hCtx )

   LOCAL oPool
   LOCAL i
   LOCAL lRes

   oPool := THixPool():New( "audit_d1_full", ;
      {|aJob| HB_SYMBOL_UNUSED( aJob ) } )
   oPool:nQueueMax := 3
   oPool:lRunning  := .T.

   // Llenar la cola
   FOR i := 1 TO 3
      lRes := oPool:Dispatch( { i } )
      HixTU_Check( hCtx, lRes, "D1: job " + hb_NToS(i) + " aceptado (cola no llena)", ".T.", iif(lRes,".T.",".F.") )
   NEXT

   // El siguiente debe ser rechazado
   lRes := oPool:Dispatch( { 999 } )
   HixTU_Check( hCtx, ! lRes, "D1: dispatch con cola llena rechazado", ".F.", iif(lRes,".T.",".F.") )

   oPool:lRunning := .F.

RETURN


// D1.stop.during.race — Dispatch respeta Stop() concurrente:
// marcar lRunning=.F. justo antes de un Dispatch hace que devuelva .F.
STATIC PROCEDURE _D1_StopDuringRace( hCtx )

   LOCAL oPool
   LOCAL lRes

   oPool := THixPool():New( "audit_d1_stop", ;
      {|aJob| HB_SYMBOL_UNUSED( aJob ) } )
   oPool:nQueueMax := 10
   oPool:lRunning  := .F.   // simular Stop() ya ejecutado

   lRes := oPool:Dispatch( { "late" } )

   HixTU_Check( hCtx, ! lRes, ;
      "D1: Dispatch tras Stop() devuelve .F.", ;
      ".F.", iif( lRes, ".T.", ".F." ) )

RETURN
