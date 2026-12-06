/*-----------------------------------------------------------
  File ......: hix_test_audit_b5.prg
  Author.....: Charly 9000
  Created....: 2026-11-28
  Description: Regression test for audit finding B5 — el bucle del
               worker WebSocket (_HixWSFrameLoop) no comprobaba la
               senal de parada del pool. Cada worker leia frames con
               timeout de 1 s y volvia al LOOP sin mirar nada mas; al
               llamar THixPool:Stop() los workers ociosos seguian
               bloqueados dentro del frame loop y la salida cooperativa
               no llegaba hasta nStopGraceMs (30 s por hilo).

               Antes:
                 - 100 workers WS ociosos -> apagado de hasta 50 min
                   (30 s * 100, en serie por el join del pool).
                 - La unica forma de romper el bucle era cerrar el
                   socket desde fuera, cosa que Stop() no hacia.

               Fix v2.5.25:
                 (1) Nuevo flag STATIC `s_lWsShutdown` + mutex en
                     `hix_worker_ws.prg` con tres setters publicos:
                     HIX_WsShutdownBegin / HIX_WsShutdownReset /
                     HIX_WsIsShuttingDown.
                 (2) `_HixWSFrameLoop` comprueba el flag al inicio
                     de cada vuelta; si esta activo envia CLOSE y
                     sale limpio.
                 (3) `THixPool:Stop()` llama HIX_WsShutdownBegin()
                     antes de encolar NIL sentinels cuando el pool
                     es HIX_POOL_WS. `THixPool:Init()` lo resetea
                     para que un restart in-process (tests) parta
                     con flag limpio.

               Semantica final: un worker WS ocioso sale en <=1 s
               tras Stop() (la vuelta del read-timeout) en lugar de
               esperar al grace completo de 30 s.
  Usage      : ./app.exe --cli Audit/B05
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"

// Mock IO que siempre retorna NIL en Read (socket ocioso) y marca
// lConnClosed solo cuando se invoca Close(). Imita el worst case
// de B5: una conexion sin trafico que mantiene el worker rehen.
CLASS THixB5IdleIO
   DATA cWritten    INIT ""
   DATA nWrites     INIT 0
   DATA nReads      INIT 0
   DATA nCloses     INIT 0
   DATA lConnClosed INIT .F.
   DATA hSocket     INIT NIL
   METHOD New()   INLINE Self
   METHOD Read( nBytes, nTimeout )  INLINE ( HB_SYMBOL_UNUSED( nBytes ), HB_SYMBOL_UNUSED( nTimeout ), ::nReads++, NIL )
   METHOD Write( cData )            INLINE ( ::nWrites++, ::cWritten += cData, .T. )
   METHOD Close()                   INLINE ( ::nCloses++, ::lConnClosed := .T., NIL )
ENDCLASS

FUNCTION HIX_TestAuditB5_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_LoadConfig()
   HIX_MetricsInit()

   TRY
      _SafeB5( hCtx, "B5.reset",  {|| _B5_InitialReset(      hCtx ) } )
      _SafeB5( hCtx, "B5.begin",  {|| _B5_BeginSetsFlag(     hCtx ) } )
      _SafeB5( hCtx, "B5.idemp",  {|| _B5_BeginIdempotent(   hCtx ) } )
      _SafeB5( hCtx, "B5.clear",  {|| _B5_ResetClearsFlag(   hCtx ) } )
      _SafeB5( hCtx, "B5.loop",   {|| _B5_FrameLoopExits(    hCtx ) } )
      _SafeB5( hCtx, "B5.quiet",  {|| _B5_IdleLoopContinues( hCtx ) } )
   FINALLY
      // Siempre dejar el flag limpio para no envenenar otros tests
      HIX_WsShutdownReset()
   END

   HIX_MetricsClose()

RETURN hCtx

STATIC PROCEDURE _SafeB5( hCtx, cTag, bTest )
   LOCAL oErr
   TRY
      Eval( bTest )
   CATCH oErr
      HixTU_Check( hCtx, .F., ;
         cTag + " exception: " + hb_defaultValue( oErr:description, "?" ) + ;
         " @" + hb_defaultValue( oErr:operation, "?" ), ;
         "sin excepcion", "EXC" )
   END
RETURN

// ============================================================
// Flag primitives
// ============================================================
STATIC PROCEDURE _B5_InitialReset( hCtx )
   HIX_WsShutdownReset()
   HixTU_Check( hCtx, ! HIX_WsIsShuttingDown(), ;
      "B5.1 reset -> IsShuttingDown == .F.", ".F.", ;
      iif( HIX_WsIsShuttingDown(), "T", "F" ) )
RETURN

STATIC PROCEDURE _B5_BeginSetsFlag( hCtx )
   HIX_WsShutdownReset()
   HIX_WsShutdownBegin()
   HixTU_Check( hCtx, HIX_WsIsShuttingDown(), ;
      "B5.2 begin -> IsShuttingDown == .T.", ".T.", ;
      iif( HIX_WsIsShuttingDown(), "T", "F" ) )
RETURN

STATIC PROCEDURE _B5_BeginIdempotent( hCtx )
   HIX_WsShutdownReset()
   HIX_WsShutdownBegin()
   HIX_WsShutdownBegin()
   HIX_WsShutdownBegin()
   HixTU_Check( hCtx, HIX_WsIsShuttingDown(), ;
      "B5.3 begin x3 idempotente", ".T.", ;
      iif( HIX_WsIsShuttingDown(), "T", "F" ) )
RETURN

STATIC PROCEDURE _B5_ResetClearsFlag( hCtx )
   HIX_WsShutdownBegin()
   HIX_WsShutdownReset()
   HixTU_Check( hCtx, ! HIX_WsIsShuttingDown(), ;
      "B5.4 reset tras begin -> .F.", ".F.", ;
      iif( HIX_WsIsShuttingDown(), "T", "F" ) )
RETURN

// ============================================================
// Integracion con _HixWSFrameLoop:
//   Con el flag activo, el loop debe salir en la primera vuelta
//   sin esperar los 30 s / 1 s de read-timeout. Verificamos:
//     - nReads <= 1 (una lectura o cero, no mas)
//     - se envio una trama CLOSE al peer (nWrites == 1)
//     - la conexion se marco cerrada
// ============================================================
STATIC PROCEDURE _B5_FrameLoopExits( hCtx )
   LOCAL oIO   := THixB5IdleIO():New()
   LOCAL oConn := THixWsConn():New( oIO, "127.0.0.1" )
   LOCAL tStart, nElapsedMs

   HIX_WsShutdownBegin()

   tStart := hb_DateTime()
   HIX_WSTestRunFrameLoop( oConn, {|| NIL } )
   nElapsedMs := Int( ( hb_DateTime() - tStart ) * 86400000 )

   HixTU_Check( hCtx, oIO:nReads <= 1, ;
      "B5.5 frame loop sale sin iterar: reads<=1", "<=1", ;
      hb_NToS( oIO:nReads ) )

   HixTU_Check( hCtx, oIO:nWrites >= 1, ;
      "B5.6 frame loop envia CLOSE al salir", ">=1", ;
      hb_NToS( oIO:nWrites ) )

   HixTU_Check( hCtx, nElapsedMs < 1500, ;
      "B5.7 frame loop sale en <1500ms (shutdown)", "<1500", ;
      hb_NToS( nElapsedMs ) + "ms" )

   HIX_WsShutdownReset()
RETURN

// ============================================================
// Sanity-check inverso: con el flag en .F., el loop sigue
// iterando hasta que lConnClosed se active. Garantiza que el
// chequeo de shutdown no rompe el camino normal.
// ============================================================
STATIC PROCEDURE _B5_IdleLoopContinues( hCtx )
   LOCAL oIO   := THixB5IdleIO():New()
   LOCAL oConn := THixWsConn():New( oIO, "127.0.0.1" )

   HIX_WsShutdownReset()

   // Marcar conexion cerrada antes de entrar al loop: oIO:Read
   // devuelve NIL + lConnClosed=.T. en la primera vuelta y el
   // loop sale por el camino normal (sin involucrar el flag).
   oIO:lConnClosed := .T.

   HIX_WSTestRunFrameLoop( oConn, {|| NIL } )

   HixTU_Check( hCtx, oIO:nReads >= 1, ;
      "B5.8 sin shutdown: loop hace >=1 Read", ">=1", ;
      hb_NToS( oIO:nReads ) )

   HixTU_Check( hCtx, ! HIX_WsIsShuttingDown(), ;
      "B5.9 sin shutdown: flag permanece .F.", ".F.", ;
      iif( HIX_WsIsShuttingDown(), "T", "F" ) )
RETURN
