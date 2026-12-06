/*-----------------------------------------------------------
  File ......: hix_test_audit_d7.prg
  Author.....: Charly 9000
  Created....: 2026-11-28
  Description: Regression test for audit finding D7 — doble
               respuesta: marca sin lock, caminos saltando guard.

               Patron antes del fix:
                 METHOD Respond()
                    IF ::lResponded             <-- read
                       RETURN .F.
                    ENDIF
                    ...
                    ::lResponded := .T.         <-- write
                    HIX_ResponseRaw(...)        <-- socket write

                 Dos hilos (worker principal + zombi detach-eado
                 tras 504) podian ambos superar el IF antes de
                 que ninguno hiciera el set — write duplicado
                 en la misma conexion keep-alive, a veces con
                 framing chunked solapado (porque RespondStart
                 ni siquiera tenia el guard).

               Fix v2.5.20:
                 ::oRespMutex + METHOD _TryAcquireResponse() que
                 encapsula check+set bajo lock. Respond() y
                 RespondStart() lo usan; solo un hilo gana.

  Usage      : ./app.exe --cli Audit/D7
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


// ------------------------------------------------------------
// Mock IO con contador de Write bajo mutex — para medir cuantas
// respuestas llegan al socket bajo contencion.
// ------------------------------------------------------------
CLASS THixD7MockIO

   DATA oMutex   INIT NIL
   DATA nWrites  INIT 0
   DATA cLast    INIT ""
   DATA hSocket  INIT NIL
   DATA lConnClosed INIT .F.

   METHOD New()
   METHOD Write( cData )
   METHOD WriteChunk( cData )
   METHOD WriteChunkEnd()
   METHOD Read( nBytes, nTimeout )
   METHOD PeerAlive()
   METHOD Close()

ENDCLASS

METHOD New() CLASS THixD7MockIO
   ::oMutex := hb_mutexCreate()
RETURN Self

METHOD Write( cData ) CLASS THixD7MockIO
   hb_mutexLock( ::oMutex )
   ::nWrites++
   ::cLast += cData
   hb_mutexUnlock( ::oMutex )
RETURN .T.

METHOD WriteChunk( cData ) CLASS THixD7MockIO
   HB_SYMBOL_UNUSED( cData )
RETURN .T.

METHOD WriteChunkEnd() CLASS THixD7MockIO
RETURN .T.

METHOD Read( nBytes, nTimeout ) CLASS THixD7MockIO
   HB_SYMBOL_UNUSED( nBytes )
   HB_SYMBOL_UNUSED( nTimeout )
RETURN NIL

METHOD PeerAlive() CLASS THixD7MockIO
RETURN .T.

METHOD Close() CLASS THixD7MockIO
   ::lConnClosed := .T.
RETURN Self


FUNCTION HIX_TestAuditD7_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_LoadConfig()
   HIX_MetricsInit()

   TRY
      _SafeD7( hCtx, "D7.acquire.single.winner",   {|| _D7_AcquireSingle(   hCtx ) } )
      _SafeD7( hCtx, "D7.respond.race.one.write",  {|| _D7_RespondRace(     hCtx ) } )
      _SafeD7( hCtx, "D7.respondstart.guard",      {|| _D7_RespondStart(    hCtx ) } )
      _SafeD7( hCtx, "D7.fallback.no.mutex",       {|| _D7_FallbackNoMutex( hCtx ) } )
   FINALLY
   END

   HIX_MetricsClose()

RETURN hCtx


STATIC PROCEDURE _SafeD7( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


// Start-gate: N hilos bloqueados en subscribe se despiertan todos
// a la vez con N notifies -> maximiza ventana de race en el acquire.
STATIC PROCEDURE _D7_AcquireRunner( oReq, oGate, aCounters )

   hb_mutexSubscribe( oGate )
   IF oReq:_TryAcquireResponse()
      hb_mutexLock( aCounters[ 3 ] )
      aCounters[ 1 ]++               // nWinners
      hb_mutexUnlock( aCounters[ 3 ] )
   ELSE
      hb_mutexLock( aCounters[ 3 ] )
      aCounters[ 2 ]++               // nLosers
      hb_mutexUnlock( aCounters[ 3 ] )
   ENDIF

RETURN


// D7.acquire.single.winner — 10 hilos llaman _TryAcquireResponse
// simultaneamente. Exactamente uno gana; los demas pierden.
STATIC PROCEDURE _D7_AcquireSingle( hCtx )

   LOCAL oIO, oReq, oGate, aThreads, aCounters
   LOCAL i
   LOCAL nNT := 10

   oIO       := THixD7MockIO():New()
   oReq      := THixRequest():New( oIO, "127.0.0.1" )
   oGate     := hb_mutexCreate()
   aCounters := { 0, 0, hb_mutexCreate() }   // winners, losers, lock
   aThreads  := {}

   FOR i := 1 TO nNT
      AAdd( aThreads, hb_threadStart( {|| _D7_AcquireRunner( oReq, oGate, aCounters ) } ) )
   NEXT

   hb_idleSleep( 0.1 )   // asegurar que todos estan en subscribe

   FOR i := 1 TO nNT
      hb_mutexNotify( oGate )
   NEXT

   FOR i := 1 TO nNT
      hb_threadJoin( aThreads[ i ] )
   NEXT

   HixTU_Check( hCtx, aCounters[ 1 ] == 1, ;
      "D7: exactamente un hilo gana el acquire bajo contencion", ;
      "1", hb_NToS( aCounters[ 1 ] ) )

   HixTU_Check( hCtx, aCounters[ 2 ] == nNT - 1, ;
      "D7: resto de hilos pierden el acquire", ;
      hb_NToS( nNT - 1 ), hb_NToS( aCounters[ 2 ] ) )

   HixTU_Check( hCtx, oReq:lResponded == .T., ;
      "D7: lResponded queda a .T. tras el acquire ganador", ;
      ".T.", hb_ValToExp( oReq:lResponded ) )

RETURN


// Respond-runner: cada hilo intenta responder con un payload distinto.
// Solo el ganador acaba escribiendo en el IO.
STATIC PROCEDURE _D7_RespondRunner( oReq, oGate, nIdx )

   hb_mutexSubscribe( oGate )
   oReq:Respond( "payload-" + hb_NToS( nIdx ), 200, "html" )

RETURN


// D7.respond.race.one.write — 8 hilos llaman Respond simultaneo.
// IO recibe exactamente UN write (el del ganador). Sin el fix,
// nWrites seria > 1 en milisegundos de ventana.
STATIC PROCEDURE _D7_RespondRace( hCtx )

   LOCAL oIO, oReq, oGate, aThreads
   LOCAL i
   LOCAL nNT := 8

   oIO       := THixD7MockIO():New()
   oReq      := THixRequest():New( oIO, "127.0.0.1" )
   oReq:lKeepAlive := .T.
   oGate     := hb_mutexCreate()
   aThreads  := {}

   FOR i := 1 TO nNT
      AAdd( aThreads, hb_threadStart( {|| _D7_RespondRunner( oReq, oGate, i ) } ) )
   NEXT

   hb_idleSleep( 0.1 )

   FOR i := 1 TO nNT
      hb_mutexNotify( oGate )
   NEXT

   FOR i := 1 TO nNT
      hb_threadJoin( aThreads[ i ] )
   NEXT

   HixTU_Check( hCtx, oIO:nWrites == 1, ;
      "D7: solo un Respond llega al socket bajo contencion", ;
      "1", hb_NToS( oIO:nWrites ) )

RETURN


// D7.respondstart.guard — llama Respond primero (acquire gana),
// luego RespondStart desde otro hilo -> debe ignorarse.
STATIC PROCEDURE _D7_RespondStart( hCtx )

   LOCAL oIO, oReq, lStartOk

   oIO  := THixD7MockIO():New()
   oReq := THixRequest():New( oIO, "127.0.0.1" )

   oReq:Respond( "first", 200, "html" )
   HixTU_Check( hCtx, oIO:nWrites == 1, ;
      "D7: Respond inicial escribe una vez", ;
      "1", hb_NToS( oIO:nWrites ) )

   lStartOk := oReq:RespondStart( "html", 200 )
   // RespondStart devuelve .F. (acquire fallido) y NO llama a
   // HIX_ResponseStreamStart -> nWrites sigue en 1.
   HixTU_Check( hCtx, lStartOk == .F., ;
      "D7: RespondStart tras Respond retorna .F.", ;
      ".F.", hb_ValToExp( lStartOk ) )

   HixTU_Check( hCtx, oIO:nWrites == 1, ;
      "D7: RespondStart tras Respond no escribe en el socket", ;
      "1", hb_NToS( oIO:nWrites ) )

RETURN


// D7.fallback.no.mutex — objeto creado sin New() (tests legacy /
// factorias). _TryAcquireResponse debe hacer check+set sin crash.
STATIC PROCEDURE _D7_FallbackNoMutex( hCtx )

   LOCAL oReq := THixRequest():New( NIL, "127.0.0.1" )
   LOCAL lOk1, lOk2

   // Simular objeto sin mutex: borramos oRespMutex (algunos tests
   // instancian directamente sin pasar por New en producciones
   // antiguas).
   oReq:oRespMutex := NIL

   lOk1 := oReq:_TryAcquireResponse()
   lOk2 := oReq:_TryAcquireResponse()

   HixTU_Check( hCtx, lOk1 == .T., ;
      "D7: fallback sin mutex: primera llamada gana", ;
      ".T.", hb_ValToExp( lOk1 ) )

   HixTU_Check( hCtx, lOk2 == .F., ;
      "D7: fallback sin mutex: segunda llamada pierde", ;
      ".F.", hb_ValToExp( lOk2 ) )

RETURN
