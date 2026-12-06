/*-----------------------------------------------------------
  File ......: hix_test_audit_d18.prg
  Author.....: Charly 9000
  Created....: 2026-11-28
  Description: Regression test for audit finding D18 — buffer
               oReq:cEchoBuffer sin lock entre padre e hijo.

               Patron antes del fix:
                 HIX_Echo( "x" ) hace:
                    oReq:cEchoBuffer += UStr( "x" ) + ' '

                 El operador += se expande a:
                    1) leer oReq:cEchoBuffer
                    2) concat con nuevo trozo
                    3) asignar resultado

                 Si dos hilos (worker + zombi tras 504) comparten
                 referencia a oReq, pueden solapar las tres fases
                 y perder escrituras. Ejemplo:
                    T1 lee buf="ABC"
                    T2 lee buf="ABC"
                    T1 asigna buf="ABC" + "x" = "ABCx"
                    T2 asigna buf="ABC" + "y" = "ABCy"   ; T1 perdido

               Fix v2.5.22:
                 THixRequest anade oEchoMutex + EchoAppend/
                 EchoTakeAndClear/EchoReset atomicos. hix_echo.prg
                 los invoca en vez de mutar cEchoBuffer directo.

  Usage      : ./app.exe --cli Audit/D18
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditD18_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _SafeD18( hCtx, "D18.fallback.no.mutex",{|| _D18_FallbackNoMutex( hCtx ) } )
      _SafeD18( hCtx, "D18.append.race",      {|| _D18_AppendRace(      hCtx ) } )
      _SafeD18( hCtx, "D18.take.race",        {|| _D18_TakeRace(        hCtx ) } )
   FINALLY
   END

   HIX_MetricsClose()

RETURN hCtx


STATIC PROCEDURE _SafeD18( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


// D18.append.race — N hilos concurrentes escriben M veces cada uno.
// Sin lock, la suma de bytes final es inconsistente. Con lock debe
// ser exactamente N*M*Len(cTag).
STATIC PROCEDURE _D18_AppendRace( hCtx )

   LOCAL oReq, oGate, i, aThreads
   LOCAL cTag, nThreads, nIters, nExpected, nGot

   oReq     := TMockRequest():New( "/d18", "GET" )
   oGate    := hb_mutexCreate()
   cTag     := "AB"       // 2 bytes por iter
   nThreads := 6
   nIters   := 200        // 200 iters/hilo => 2400 bytes esperados con 6 hilos
   aThreads := {}

   hb_mutexLock( oGate )

   FOR i := 1 TO nThreads
      AAdd( aThreads, hb_threadStart( {|| _D18_AppenderThread( oReq, oGate, cTag, nIters ) } ) )
   NEXT

   hb_mutexUnlock( oGate )  // libera a todos a la vez

   FOR i := 1 TO nThreads
      hb_threadJoin( aThreads[ i ] )
   NEXT

   nExpected := nThreads * nIters * Len( cTag )
   nGot      := Len( oReq:cEchoBuffer )

   HixTU_Check( hCtx, nGot == nExpected, ;
      "D18: append concurrente conserva todos los bytes", ;
      hb_NToS( nExpected ), hb_NToS( nGot ) )

RETURN


STATIC PROCEDURE _D18_AppenderThread( oReq, oGate, cTag, nIters )

   LOCAL i

   // Start-gate: se bloquea hasta que el padre haga unlock. Garantiza
   // que todos los hilos empiezan simultaneamente y la race sea maxima.
   hb_mutexLock( oGate )
   hb_mutexUnlock( oGate )

   FOR i := 1 TO nIters
      oReq:EchoAppend( cTag )
   NEXT

RETURN


// D18.take.race — un hilo appends sin parar mientras otro hace
// take+clear ciclico. Al final, append_total == drenado_acumulado
// + residuo. Sin lock, bytes se perderian entre "leer" y "asignar=''".
STATIC PROCEDURE _D18_TakeRace( hCtx )

   LOCAL oReq, oGate, i
   LOCAL cTag, nIters, nExpected
   LOCAL hAppender, hDrainer
   LOCAL aDone, aCollect

   oReq     := TMockRequest():New( "/d18b", "GET" )
   oGate    := hb_mutexCreate()
   cTag     := "X"
   nIters   := 2000
   aDone    := { .F. }            // flag compartido: appender termino
   aCollect := { "" }             // buffer drenado acumulado

   hb_mutexLock( oGate )

   hAppender := hb_threadStart( {|| ;
      hb_mutexLock( oGate ), hb_mutexUnlock( oGate ), ;
      _D18_DrainAppender( oReq, cTag, nIters, aDone ) ;
   } )

   hDrainer := hb_threadStart( {|| ;
      hb_mutexLock( oGate ), hb_mutexUnlock( oGate ), ;
      _D18_Drainer( oReq, aDone, aCollect ) ;
   } )

   hb_mutexUnlock( oGate )

   hb_threadJoin( hAppender )
   hb_threadJoin( hDrainer )

   // Residuo final
   aCollect[ 1 ] += oReq:EchoTakeAndClear()

   nExpected := nIters * Len( cTag )

   HixTU_Check( hCtx, Len( aCollect[ 1 ] ) == nExpected, ;
      "D18: take+append concurrentes no pierden bytes", ;
      hb_NToS( nExpected ), hb_NToS( Len( aCollect[ 1 ] ) ) )

RETURN


STATIC PROCEDURE _D18_DrainAppender( oReq, cTag, nIters, aDone )

   LOCAL i

   FOR i := 1 TO nIters
      oReq:EchoAppend( cTag )
   NEXT

   aDone[ 1 ] := .T.

RETURN


STATIC PROCEDURE _D18_Drainer( oReq, aDone, aCollect )

   // Mientras el appender siga vivo, drenar en bucle apretado.
   // Al detectar el flag, hacer un drain final y salir.
   DO WHILE ! aDone[ 1 ]
      aCollect[ 1 ] += oReq:EchoTakeAndClear()
   ENDDO

   // Drain final: captura lo que el appender escribio entre la ultima
   // iteracion del loop y el aDone[1] := .T.
   aCollect[ 1 ] += oReq:EchoTakeAndClear()

RETURN


// D18.fallback.no.mutex — con oEchoMutex := NIL, EchoAppend cae
// a la rama sin lock y preserva semantica single-thread (no crashea).
STATIC PROCEDURE _D18_FallbackNoMutex( hCtx )

   LOCAL oReq := TMockRequest():New( "/d18c", "GET" )

   oReq:oEchoMutex := NIL
   oReq:EchoAppend( "hola" )
   oReq:EchoAppend( "mundo" )

   HixTU_Check( hCtx, oReq:cEchoBuffer == "holamundo", ;
      "D18: fallback sin mutex preserva semantica single-thread", ;
      "holamundo", oReq:cEchoBuffer )

   oReq:cEchoBuffer := "xx"
   HixTU_Check( hCtx, oReq:EchoTakeAndClear() == "xx", ;
      "D18: EchoTakeAndClear sin mutex devuelve y vacia", ;
      "xx", "diferente" )

   HixTU_Check( hCtx, oReq:cEchoBuffer == "", ;
      "D18: EchoTakeAndClear sin mutex deja buffer vacio", ;
      "(vacio)", oReq:cEchoBuffer )

RETURN
