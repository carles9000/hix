/*-----------------------------------------------------------
  File ......: hix_pool.prg
  Author.....: Carles Aubia Floresvi (Charly 9000)
  Created....: 2026-04-21
  Description: Generic thread worker pool — mutex/notify pattern,
               configurable queue and worker count.
  License....: This Source Code Form is subject to the terms of the
               Mozilla Public License, v. 2.0. (https://mozilla.org/MPL/2.0/).
               Copyright (c) 2026 Carles Aubia Floresví - HIX Server Project
 -----------------------------------------------------------*/
#DEFINE HIX_LOG_MODULE HIX_MOD_POOL

#INCLUDE "hix_logger.ch"
#INCLUDE "error.ch"

// ============================================================
// HIX_WorkerProtect — todo Worker envuelve su ciclo en esto
// Si hay error no controlado: loguea, incrementa metrica,
// el Worker SIGUE VIVO.
// ============================================================
FUNCTION HIX_WorkerProtect( cModule, bBlock )

   LOCAL oErr, cLine

   hb_default( @cModule, "worker" )

   BEGIN SEQUENCE WITH {| e | Break( e ) }

      Eval( bBlock )
   RECOVER USING oErr

      IF __objHasData( oErr, "PROCLINE" )

         cLine := hb_NToS( hb_defaultValue( oErr:ProcLine, 0 ) )
      ELSE
         cLine := "0"

      ENDIF

      le( "[" + cModule + "] Error: " + oErr:Description + ;
         " (" + oErr:FileName + ":" + cLine + ")" )
      HIX_Metric( HIXM_ERRORS )

   END SEQUENCE

RETURN NIL

// ============================================================

CLASS THixPool

   DATA cTipo          INIT ""
   DATA bWorkerFunc    INIT NIL

   DATA oQueue         INIT NIL    // mutex usado como cola de mensajes
   DATA nQueueMax      INIT 512    // límite lógico (saturación)

   DATA aWorkers       INIT {}
   DATA nWorkers       INIT 0
   DATA nActiveWorkers INIT 0
   DATA nDispatched    INIT 0     // total de jobs encolados con exito (solo crece)

   DATA oMutex           INIT NIL    // protege contadores
   DATA lRunning         INIT .F.
   DATA nWorkersRunning  INIT 0     // workers vivos (decrementado al salir)
   DATA nAlertPct      INIT 75
   DATA nStopGraceMs   INIT 30000   // grace por worker en Stop() — audit A2.02
   DATA nDirtyExits    INIT 0       // workers force-quit en el ultimo Stop()
   DATA nUnconfirmedExits INIT 0    // workers que NO respondieron al quit (D4)
   DATA nConfirmPollMs INIT 100     // ventana de confirmacion post-quit (D4)

   METHOD New( cTipo, bWorkerFunc )
   METHOD Init()
   METHOD Dispatch( aJob )
   METHOD Stop()
   METHOD WorkerCount()
   METHOD ActiveCount()
   METHOD IsSaturated()
   METHOD StatusJson()

   METHOD _JobDone()

ENDCLASS

// ------------------------------------------------------------
METHOD New( cTipo, bWorkerFunc ) CLASS THixPool

   LOCAL hSec

   ::cTipo       := cTipo
   ::bWorkerFunc := bWorkerFunc

   DO CASE

      CASE cTipo == HIX_POOL_DETECTOR
         hSec := HIX_GetConfig( "detector" )
         ::nWorkers  := hSec[ "workers" ]
         ::nQueueMax := hSec[ "queue_size" ]
      CASE cTipo == HIX_POOL_HTTP
         hSec := HIX_GetConfig( "pool_http" )
         ::nWorkers  := hSec[ "workers" ]
         ::nQueueMax := hSec[ "queue_size" ]
      CASE cTipo == HIX_POOL_WS
         hSec := HIX_GetConfig( "pool_ws" )
         ::nWorkers  := hSec[ "workers" ]
         ::nQueueMax := hSec[ "queue_size" ]
      CASE cTipo == HIX_POOL_REST
         hSec := HIX_GetConfig( "pool_rest" )
         ::nWorkers  := hSec[ "workers_sse" ] + hSec[ "workers_longpoll" ]
         ::nQueueMax := hSec[ "queue_size" ]
      CASE cTipo == HIX_POOL_HIX
         hSec := HIX_GetConfig( "pool_hix" )
         ::nWorkers  := hSec[ "workers" ]
         ::nQueueMax := hSec[ "queue_size" ]
      OTHERWISE
         ::nWorkers  := 4
         ::nQueueMax := 128

   ENDCASE

   ::nAlertPct := HIX_GetConfig( "monitor", "alert_pct" )
   ::oQueue    := hb_mutexCreate()
   ::oMutex    := hb_mutexCreate()

RETURN Self

// ------------------------------------------------------------
METHOD Init() CLASS THixPool

   LOCAL i

   // [D20] guard contra doble Init mientras el pool este vivo.
   // Un segundo Init() sin Stop() previo abandonaria los workers
   // del primer arranque: la lista aWorkers se reasignaria y los
   // handles del primer lote quedarian huerfanos (no hay forma de
   // volver a hacerles join). Rechazar la llamada deja al caller
   // responsable de invocar Stop() antes.
   IF ::lRunning .AND. Len( ::aWorkers ) > 0
      lw( "Pool [" + ::cTipo + "] Init() ignored - already running (nWorkers=" + ;
          hb_NToS( Len( ::aWorkers ) ) + ")" )
      RETURN Self
   ENDIF

   ::lRunning := .T.
   ::aWorkers := {}

   // [B5] un restart in-process (tests, hot-reload) con el flag
   // de shutdown WS todavia en .T. dejaria a los workers saliendo
   // en la primera vuelta. Resetearlo aqui garantiza arranque limpio.
   IF ::cTipo == HIX_POOL_WS
      HIX_WsShutdownReset()
   ENDIF

   FOR i := 1 TO ::nWorkers

      AAdd( ::aWorkers, hb_threadStart( @_HixPoolWorker(), Self ) )

   NEXT

   l( "Pool [" + ::cTipo + "] started: workers=" + hb_NToS( ::nWorkers ) + ;
      " queue=" + hb_NToS( ::nQueueMax ) )

RETURN Self

// ------------------------------------------------------------
// Dispatch — encolar un job vía mutexNotify
// Retorna .T. si encolado, .F. si saturado (> nQueueMax)
// ------------------------------------------------------------
METHOD Dispatch( aJob ) CLASS THixPool

   LOCAL nWorkers := 0, nJobs := 0
   LOCAL lRejected := .F.
   LOCAL nPct := 0

   IF ! ::lRunning

      RETURN .F.

   ENDIF

   // [D1] admisión atómica: check-de-saturación + insert bajo un solo
   // mutex. Sin este lock, dos threads pueden leer nJobs = nQueueMax-1
   // via hb_mutexQueueInfo y ambos pasar el check antes de que el otro
   // haga hb_mutexNotify, encolando mas de nQueueMax jobs.
   //
   // [D2 — mismo lock] re-chequear lRunning dentro del lock evita
   // encolar un job cuando Stop() marca .F. en paralelo (patron
   // double-checked locking para shutdown).
   hb_mutexLock( ::oMutex )

   IF ! ::lRunning
      hb_mutexUnlock( ::oMutex )
      RETURN .F.
   ENDIF

   hb_mutexQueueInfo( ::oQueue, @nWorkers, @nJobs )

   IF nJobs >= ::nQueueMax

      lRejected := .T.

   ELSE

      // Encolar bajo el mismo lock para que el par (check, notify) sea
      // atomico respecto a otros Dispatch() concurrentes.
      hb_mutexNotify( ::oQueue, aJob )
      ::nDispatched++

      IF nJobs > 0 .AND. ::nQueueMax > 0
         nPct := Int( nJobs * 100 / ::nQueueMax )
      ENDIF

   ENDIF

   hb_mutexUnlock( ::oMutex )

   IF lRejected
      HIX_Metric( HIXM_SATURATED )
      le( "Pool [" + ::cTipo + "] FULL (" + hb_NToS( nJobs ) + ") — rejecting job" )
      RETURN .F.
   ENDIF

   // Alerta de capacidad fuera del lock (metrica + log no bloqueante).
   IF nPct >= ::nAlertPct
      HIX_Metric( HIXM_SATURATED )
      lw( "Pool [" + ::cTipo + "] at " + hb_NToS( nPct ) + "% capacity" )
   ENDIF

RETURN .T.

// ------------------------------------------------------------
METHOD _JobDone() CLASS THixPool

   hb_mutexLock( ::oMutex )

   IF ::nActiveWorkers > 0

      ::nActiveWorkers--

   ENDIF

   hb_mutexUnlock( ::oMutex )

RETURN Self

// ------------------------------------------------------------
// Stop — marca lRunning=.F. y espera que los workers salgan solos.
// Los workers comprueban lRunning cada 200ms via timeout de subscribe.
//
// Audit A2.02 — join con timeout via hb_threadWait(nGraceMs):
//   - Worker cooperativo termina → hb_threadJoin reap normal.
//   - Worker colgado → hb_threadQuitRequest + hb_threadDetach + métrica
//     HIXM_POOL_DIRTY_EXIT. Evita bloqueo indefinido en Stop() cuando
//     un handler se queda enganchado.
// ------------------------------------------------------------
METHOD Stop() CLASS THixPool

   LOCAL hThread, i
   LOCAL nGraceMs  := ::nStopGraceMs
   LOCAL nDeadline := hb_MilliSeconds() + nGraceMs   // D3: plazo global
   LOCAL nRemainMs, nRemainSec
   LOCAL nRet, nDirty := 0, nUnconf := 0
   LOCAL nConfirmSec := Max( 0, ::nConfirmPollMs ) / 1000.0   // D4

   // [D20] idempotente. Si Stop() ya se invoco y la lista de workers
   // esta vacia, volver a entrar emitiria NIL sentinels a una cola sin
   // suscriptores y ejecutaria hb_threadJoin sobre handles ya liberados.
   IF ! ::lRunning .AND. Len( ::aWorkers ) == 0
      RETURN Self
   ENDIF

   l( "Pool [" + ::cTipo + "] stopping..." )

   // [D2] flip de lRunning bajo ::oMutex — el mismo mutex que Dispatch
   // toma para hacer check+notify atomicos (D1). Sin este lock, un
   // Dispatch concurrente que ya estuviese entre el check de lRunning
   // de fuera y el de dentro del lock podria encolar un job tras Stop().
   // Al serializar el flip con la admision, cualquier Dispatch posterior
   // al unlock siguiente ve ::lRunning==.F. deterministicamente.
   hb_mutexLock( ::oMutex )
   ::lRunning := .F.
   hb_mutexUnlock( ::oMutex )

   ::nDirtyExits        := 0
   ::nUnconfirmedExits  := 0

   // [B5] WS pool: los workers ociosos estan bloqueados dentro de
   // _HixWSFrameLoop leyendo frames (timeout 1 s) y no vuelven a
   // la cola para ver el NIL sentinel. Activar el flag hace que
   // salgan al empezar la siguiente vuelta (<=1 s) en lugar de
   // esperar nStopGraceMs (30 s por hilo, en serie por el join).
   IF ::cTipo == HIX_POOL_WS
      HIX_WsShutdownBegin()
   ENDIF

   // Wake each worker with NIL so they drain pending jobs (FIFO) and exit cleanly

   FOR i := 1 TO ::nWorkers

      hb_mutexNotify( ::oQueue, NIL )

   NEXT

   // [D3] plazo global, no por-worker. Con nStopGraceMs=30000 y 64
   // workers colgados, el patron antiguo (nGraceSec por worker en
   // serie) tardaba hasta 32 min en peor caso. Ahora calculamos
   // tiempo restante contra nDeadline en cada iteracion. Cuando se
   // agota, el wait sigue haciendose con timeout 0 (poll instantaneo)
   // para distinguir workers ya-terminados-pero-no-reaped de los
   // genuinamente colgados: los primeros se join()an sin quit force,
   // los segundos se force-quit+detach. Peor caso: nStopGraceMs total
   // para todo el pool.
   FOR EACH hThread IN ::aWorkers

      nRemainMs  := nDeadline - hb_MilliSeconds()
      nRemainSec := Max( 0, nRemainMs ) / 1000.0

      // hb_threadWait devuelve 0 en timeout, >0 (índice) si el thread terminó.
      // Con nRemainSec==0 es un poll no bloqueante — util cuando el plazo
      // global ya expiro pero el worker podria haber terminado cooperativamente.
      nRet := hb_threadWait( hThread, nRemainSec )

      IF nRet == 0
         // Timeout (incluye plazo global agotado) — worker no reap-eable
         // cooperativamente: emitir quit y confirmar salida.
         hb_threadQuitRequest( hThread )
         nDirty++
         ::nDirtyExits++
         HIX_Metric( HIXM_POOL_DIRTY_EXIT )

         // [D4] confirmacion post-quit. hb_threadQuitRequest solo marca
         // el thread para salida en el proximo VM check-point; si el
         // worker esta en un syscall no interrumpible (p.ej. hb_idleSleep
         // largo, recv bloqueante) no respondera. Damos nConfirmPollMs
         // por-worker — si sale en ese plazo hacemos join normal, si no
         // detach + incremento de nUnconfirmedExits para distinguir
         // workers "dirty pero contenidos" de "leaked".
         nRet := hb_threadWait( hThread, nConfirmSec )
         IF nRet == 0
            hb_threadDetach( hThread )
            nUnconf++
            ::nUnconfirmedExits++
            IF nRemainMs <= 0
               lw( "Pool [" + ::cTipo + "] worker UNCONFIRMED exit — ignored quit after global grace" )
            ELSE
               lw( "Pool [" + ::cTipo + "] worker UNCONFIRMED exit — ignored quit request" )
            ENDIF
         ELSE
            hb_threadJoin( hThread )
            IF nRemainMs <= 0
               lw( "Pool [" + ::cTipo + "] worker dirty exit — global grace expired (quit confirmed)" )
            ELSE
               lw( "Pool [" + ::cTipo + "] worker dirty exit — thread quit forced (confirmed)" )
            ENDIF
         ENDIF
      ELSE
         // Terminó cooperativamente — reap normal
         hb_threadJoin( hThread )
      ENDIF

   NEXT

   IF nDirty > 0
      lw( "Pool [" + ::cTipo + "] stopped with " + hb_NToS( nDirty ) + ;
          " dirty exit(s) of " + hb_NToS( ::nWorkers ) + ;
          " (unconfirmed: " + hb_NToS( nUnconf ) + ")" )
   ELSE
      l( "Pool [" + ::cTipo + "] stopped cleanly" )
   ENDIF

   // [B5] workers del pool WS ya salieron — soltar el flag para
   // que el modulo quede reutilizable (restart in-process / tests
   // que invocan HIX_WSTestRunFrameLoop sin crear pool nuevo).
   IF ::cTipo == HIX_POOL_WS
      HIX_WsShutdownReset()
   ENDIF

   // [D20] vaciar la lista para que llamadas posteriores a Stop()
   // sean no-op (ver guard al inicio del metodo).
   ::aWorkers := {}

RETURN Self

// ------------------------------------------------------------
METHOD WorkerCount() CLASS THixPool
RETURN Len( ::aWorkers )

METHOD ActiveCount() CLASS THixPool

   LOCAL n

   hb_mutexLock( ::oMutex )
   n := ::nActiveWorkers
   hb_mutexUnlock( ::oMutex )

RETURN n

METHOD IsSaturated() CLASS THixPool

   LOCAL nW := 0, nJ := 0

   hb_mutexQueueInfo( ::oQueue, @nW, @nJ )

RETURN nJ >= ::nQueueMax

METHOD StatusJson() CLASS THixPool

   LOCAL nW := 0, nJ := 0, nActive

   hb_mutexQueueInfo( ::oQueue, @nW, @nJ )
   hb_mutexLock( ::oMutex )
   nActive := ::nActiveWorkers
   hb_mutexUnlock( ::oMutex )

RETURN '{"pool":"' + ::cTipo + '",' + ;
      '"workers":'  + hb_NToS( ::nWorkers ) + ',' + ;
      '"active":'   + hb_NToS( nActive )    + ',' + ;
      '"queued":'   + hb_NToS( nJ )         + ',' + ;
      '"max":'      + hb_NToS( ::nQueueMax ) + '}'

// ============================================================
// Hilo Worker: espera jobs vía mutexSubscribe
// ============================================================
STATIC FUNCTION _HixPoolWorker( oPool )

   LOCAL aJob

   ld( "Pool [" + oPool:cTipo + "] worker started" )

   // Harbour sets + RDD default heredados del hilo main via hb_setClone
   // (vm/thread.c:1109). El main llama HIX_HarbourConfigApply() antes de
   // spawn de este pool, asi que los sets ya llegan correctos.

   DO WHILE .T.

      // Wait for a job or timeout every 200ms (seconds, not ms)

      IF ! hb_mutexSubscribe( oPool:oQueue, 0.2, @aJob )

         // Timeout: only exit if Stop() was called

         IF ! oPool:lRunning

            EXIT

         ENDIF

         LOOP

      ENDIF

      // NIL is the stop signal sent by Stop() — drain remaining real jobs first (FIFO)

      IF aJob == NIL

         EXIT

      ENDIF

      hb_mutexLock( oPool:oMutex )
      oPool:nActiveWorkers++
      hb_mutexUnlock( oPool:oMutex )

      HIX_WorkerProtect( oPool:cTipo, {|| Eval( oPool:bWorkerFunc, aJob ) } )

      oPool:_JobDone()

   ENDDO

   ld( "Pool [" + oPool:cTipo + "] worker stopped" )

RETURN NIL
