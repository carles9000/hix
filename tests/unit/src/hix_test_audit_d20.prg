/*-----------------------------------------------------------
  File ......: hix_test_audit_d20.prg
  Author.....: Charly 9000
  Created....: 2026-11-28
  Description: Regression test for audit finding D20 — pool/server
               lifecycle no era idempotente:

               (1) `THixPool:Init()` sin guarda: un segundo Init()
                   sobre un pool ya corriendo reasignaba `aWorkers`
                   y los handles del primer lote quedaban huerfanos
                   (no hay forma de volver a hacerles join).
               (2) `THixPool:Stop()` sin idempotencia: una segunda
                   llamada a Stop() emitia NIL sentinels a una cola
                   sin suscriptores y hacia hb_threadJoin sobre
                   handles ya liberados.
               (3) `THixServer:Start()` sin guarda contra doble
                   arranque: el segundo abandonaba accept loop +
                   pools del primero.
               (4) `THixServer:Stop()` hacia `hb_threadJoin` sobre
                   el accept loop sin plazo — si el bucle quedaba
                   bloqueado dentro de accept(), Stop() colgaba
                   indefinido.

               Fix v2.5.15:
                 (1) `THixPool:Init()` rechaza la llamada si ya hay
                     workers vivos (lRunning && Len(aWorkers)>0).
                 (2) `THixPool:Stop()` sale no-op si ya se llamo
                     (lRunning==.F. && Len(aWorkers)==0) y vacia
                     aWorkers al final para dejar el estado limpio.
                 (3) `THixServer:Start()` rechaza si ::lRunning.
                 (4) `THixServer:Stop()` usa hb_threadWait(grace) en
                     lugar de hb_threadJoin; grace de 10s por defecto
                     (configurable: server.stop_accept_grace_sec).

  Usage      : ./app.exe --cli Audit/D20
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditD20_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_LoadConfig()
   HIX_MetricsInit()

   TRY
      _SafeD20( hCtx, "D20.init.guard",    {|| _D20_InitDoubleGuard(   hCtx ) } )
      _SafeD20( hCtx, "D20.stop.idemp",    {|| _D20_StopIdempotent(    hCtx ) } )
      _SafeD20( hCtx, "D20.stop.no.init",  {|| _D20_StopWithoutInit(   hCtx ) } )
      _SafeD20( hCtx, "D20.restart.ok",    {|| _D20_InitStopInitAgain( hCtx ) } )
   FINALLY
   END

   HIX_MetricsClose()

RETURN hCtx


STATIC PROCEDURE _SafeD20( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


// D20.init.guard — un segundo Init() sobre un pool corriendo NO debe
// duplicar workers. El guard rechaza y la lista aWorkers mantiene su
// tamano original.
STATIC PROCEDURE _D20_InitDoubleGuard( hCtx )

   LOCAL oPool
   LOCAL nWorkersAntes, nWorkersDespues

   oPool := THixPool():New( "audit_d20_guard", ;
      {|aJob| HB_SYMBOL_UNUSED( aJob ), hb_idleSleep( 0.01 ) } )
   oPool:nStopGraceMs := 1000
   oPool:Init()

   nWorkersAntes := Len( oPool:aWorkers )

   // Segundo Init — debe ser rechazado por el guard.
   oPool:Init()

   nWorkersDespues := Len( oPool:aWorkers )

   HixTU_Check( hCtx, nWorkersAntes == nWorkersDespues, ;
      "D20: segundo Init() no spawnea workers nuevos", ;
      hb_NToS( nWorkersAntes ), hb_NToS( nWorkersDespues ) )

   HixTU_Check( hCtx, oPool:lRunning, ;
      "D20: tras Init() guard el pool sigue running", ;
      ".T.", iif( oPool:lRunning, ".T.", ".F." ) )

   oPool:Stop()

RETURN


// D20.stop.idemp — una segunda llamada a Stop() sobre un pool ya
// parado debe salir sin hacer nada (no re-join sobre handles liberados,
// no re-emitir sentinels, no error).
STATIC PROCEDURE _D20_StopIdempotent( hCtx )

   LOCAL oPool
   LOCAL nT0, nElapsed
   LOCAL lThrew := .F.
   LOCAL oError

   oPool := THixPool():New( "audit_d20_stop2", ;
      {|aJob| HB_SYMBOL_UNUSED( aJob ), hb_idleSleep( 0.01 ) } )
   oPool:nStopGraceMs := 1000
   oPool:Init()
   oPool:Stop()   // primera llamada OK

   HixTU_Check( hCtx, Len( oPool:aWorkers ) == 0, ;
      "D20: tras Stop() aWorkers queda vacio", ;
      "0", hb_NToS( Len( oPool:aWorkers ) ) )

   // Segunda llamada: debe ser no-op rapido (< 50ms) y no lanzar.
   TRY
      nT0 := hb_MilliSeconds()
      oPool:Stop()
      nElapsed := hb_MilliSeconds() - nT0
   CATCH oError
      lThrew := .T.
      nElapsed := -1
   END

   HixTU_Check( hCtx, ! lThrew, ;
      "D20: segundo Stop() no lanza excepcion", ;
      "no throw", iif( lThrew, oError:description, "ok" ) )

   HixTU_Check( hCtx, nElapsed >= 0 .AND. nElapsed < 100, ;
      "D20: segundo Stop() es no-op rapido (<100ms)", ;
      "<100ms", hb_NToS( nElapsed ) + "ms" )

RETURN


// D20.stop.no.init — Stop() sobre un pool que nunca se inicializo
// (lRunning==.F. por default) debe ser no-op sin crash.
STATIC PROCEDURE _D20_StopWithoutInit( hCtx )

   LOCAL oPool
   LOCAL lThrew := .F.
   LOCAL oError

   oPool := THixPool():New( "audit_d20_no_init", ;
      {|aJob| HB_SYMBOL_UNUSED( aJob ) } )

   HixTU_Check( hCtx, ! oPool:lRunning, ;
      "D20: pool recien new (sin Init) lRunning==.F.", ;
      ".F.", iif( oPool:lRunning, ".T.", ".F." ) )

   TRY
      oPool:Stop()
   CATCH oError
      lThrew := .T.
   END

   HixTU_Check( hCtx, ! lThrew, ;
      "D20: Stop() sin Init previo no lanza", ;
      "no throw", iif( lThrew, oError:description, "ok" ) )

RETURN


// D20.restart.ok — Init() -> Stop() -> Init() legitimo (restart in-process)
// NO debe estar bloqueado por el guard: tras Stop(), aWorkers=={}
// asi que Init() vuelve a spawnear.
STATIC PROCEDURE _D20_InitStopInitAgain( hCtx )

   LOCAL oPool
   LOCAL nSpawn1, nSpawn2

   oPool := THixPool():New( "audit_d20_restart", ;
      {|aJob| HB_SYMBOL_UNUSED( aJob ), hb_idleSleep( 0.01 ) } )
   oPool:nStopGraceMs := 1000

   oPool:Init()
   nSpawn1 := Len( oPool:aWorkers )
   oPool:Stop()

   HixTU_Check( hCtx, Len( oPool:aWorkers ) == 0, ;
      "D20: tras Stop() aWorkers=={}", ;
      "0", hb_NToS( Len( oPool:aWorkers ) ) )

   // Restart legitimo
   oPool:Init()
   nSpawn2 := Len( oPool:aWorkers )

   HixTU_Check( hCtx, nSpawn2 == nSpawn1 .AND. nSpawn2 > 0, ;
      "D20: Init() tras Stop() spawnea workers de nuevo", ;
      hb_NToS( nSpawn1 ), hb_NToS( nSpawn2 ) )

   oPool:Stop()

RETURN
