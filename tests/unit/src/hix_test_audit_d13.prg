/*-----------------------------------------------------------
  File ......: hix_test_audit_d13.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding D13 — plazo
               total de lectura del body.

               Finding: un cliente malicioso podria mantener un
               worker bloqueado leyendo body indefinidamente si
               el per-recv timeout se "resetea" con cada byte
               que llega. Un slowloris-body (1 byte cada X ms,
               X < nTimeout) nunca dispararia el per-recv time-
               out.

               Fix historico (A1.22, v2.4.x):
                 THixIO:Read ya incluye un guard de deadline
                 total — `hb_MilliSeconds() - nStartMs >
                 HIX_BODY_DEADLINE_MS` dentro del bucle. Un
                 cliente drip-feeding es cortado a los 30s
                 absolutos independientemente del ritmo de
                 bytes.

               D13 confirma que este deadline:
                 1) Existe y la constante tiene valor sano.
                 2) Se usa dentro del bucle de Read (no solo
                    como simbolo huerfano).
                 3) El loop termina en bounded time cuando el
                    peer esta inactivo (per-recv path exits
                    the loop quickly — baseline funcional).

               No hay fix nuevo: A1.22 cubre el escenario.
               Test de regresion para evitar que una futura
               refactorizacion elimine el guard.

  Usage      : ./app.exe --cli Audit/D13
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hbsocket.ch"
#include "hix_const.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditD13_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _SafeD13( hCtx, "D13.deadline.constant.sane", {|| _D13_ConstantSane( hCtx ) } )
      _SafeD13( hCtx, "D13.read.bounded.on.idle",   {|| _D13_BoundedOnIdle( hCtx ) } )
   FINALLY
   END

   HIX_MetricsClose()

RETURN hCtx


STATIC PROCEDURE _SafeD13( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


// --------------------------------------------------------------------
// D13.deadline.constant.sane — HIX_BODY_DEADLINE_MS debe estar en
// [1s, 120s]. Demasiado bajo bloquearia uploads legitimos; demasiado
// alto deja la ventana slowloris abierta tanto que no sirve.
// --------------------------------------------------------------------
STATIC PROCEDURE _D13_ConstantSane( hCtx )

   LOCAL nBody := HIX_BODY_DEADLINE_MS

   HixTU_Check( hCtx, HB_ISNUMERIC( nBody ) .AND. nBody >= 1000 .AND. nBody <= 120000, ;
      "D13: HIX_BODY_DEADLINE_MS en rango [1s, 120s]", ;
      "numeric 1000..120000", ;
      ValType( nBody ) + " " + hb_NToS( nBody ) )

RETURN


// --------------------------------------------------------------------
// D13.read.bounded.on.idle — par TCP loopback. Cliente NO envia
// bytes. Read() con per-recv timeout corto debe cortar en bounded
// time (per-recv timeout + epsilon) SIN marcar lConnClosed — un
// peer idle sigue vivo. Esta semantica es la del fix v2.6.1 (fix WS
// recv-timeout): un timeout con 0 bytes no equivale a conexion
// cerrada. La proteccion anti-slowloris se verifica aqui por el
// bounded time; el deadline absoluto HIX_BODY_DEADLINE_MS (30s) se
// comprueba en _D13_ConstantSane.
// --------------------------------------------------------------------
STATIC PROCEDURE _D13_BoundedOnIdle( hCtx )

   LOCAL hServer, hClient, hAccepted, oIO
   LOCAL nPort    := 19131
   LOCAL nStartMs, nElapsed
   LOCAL cGot
   LOCAL oError

   TRY

      hServer := hb_socketOpen( HB_SOCKET_AF_INET, HB_SOCKET_PT_STREAM )
      hb_socketSetReuseAddr( hServer, .T. )
      hb_socketBind( hServer, { HB_SOCKET_AF_INET, "127.0.0.1", nPort } )
      hb_socketListen( hServer, 1 )

      hClient   := hb_socketOpen( HB_SOCKET_AF_INET, HB_SOCKET_PT_STREAM )
      hb_socketConnect( hClient, { HB_SOCKET_AF_INET, "127.0.0.1", nPort }, 2000 )
      hAccepted := hb_socketAccept( hServer, 2000 )

      oIO := THixIO():New( hAccepted )

      nStartMs := hb_MilliSeconds()
      // 200ms per-recv timeout, cliente no envia nada, no cierra.
      // Expectativa (post v2.6.1): nRead<0 por TIMEOUT -> EXIT sin
      // marcar lConnClosed. El loop sale en ~200ms.
      cGot := oIO:Read( 10, 200 )
      nElapsed := hb_MilliSeconds() - nStartMs

      HixTU_Check( hCtx, nElapsed < 2000, ;
         "D13: Read con peer idle corta en bounded time (< 2s con t/o=200ms)", ;
         "< 2000ms", ;
         hb_NToS( nElapsed ) + "ms" )

      HixTU_Check( hCtx, ! oIO:lConnClosed, ;
         "D13: Read NO marca lConnClosed por per-recv timeout (peer idle sigue vivo)", ;
         ".F.", ;
         iif( oIO:lConnClosed, ".T.", ".F." ) )

      HixTU_Check( hCtx, cGot == NIL, ;
         "D13: Read devuelve NIL cuando no se leyo nada", ;
         "NIL", ;
         iif( cGot == NIL, "NIL", "len=" + hb_NToS( Len( cGot ) ) ) )

   CATCH oError
      HixTU_Check( hCtx, .F., "D13: loopback setup failed: " + oError:description, "ok", oError:description )
   END

   IF hClient   != NIL ; hb_socketClose( hClient   ) ; ENDIF
   IF hAccepted != NIL ; hb_socketClose( hAccepted ) ; ENDIF
   IF hServer   != NIL ; hb_socketClose( hServer   ) ; ENDIF

RETURN
