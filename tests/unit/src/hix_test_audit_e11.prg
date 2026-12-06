/*-----------------------------------------------------------
  File ......: hix_test_audit_e11.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding E11 — "la deteccion
               de LongPoll/SSE depende de los primeros 512 bytes del
               peek; si cookies/path grandes empujan la cabecera mas
               alla, el request se clasifica HTTP y no entra al bus".

               Fix v2.5.32: HIX_DEFAULT_PEEK_BYTES subido de 512 a
               2048 en src/include/hix_const.ch. Alinea la constante
               standalone con el default de config detector.peek_bytes.

               SSE queda fuera del scope (E10 cerrado por diseno — va
               por el router con stream:true). Este test cubre LongPoll.

               Esta regresion:
                 1) La constante HIX_DEFAULT_PEEK_BYTES vale 2048.
                 2) x-hix-longpoll con cabeceras previas > 512 bytes
                    sigue clasificandose como LONGPOLL.
                 3) El caso corto sigue funcionando (baseline).

  Usage      : ./app.exe --cli Audit/E11
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_const.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditE11_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _SafeE11( hCtx, "E11.peek.bytes.const",     {|| _E11_PeekBytesConst(    hCtx ) } )
      _SafeE11( hCtx, "E11.longpoll.short.peek",  {|| _E11_LongPollShort(     hCtx ) } )
      _SafeE11( hCtx, "E11.longpoll.deep.header", {|| _E11_LongPollDeepHeader(hCtx ) } )
   FINALLY
   END

   HIX_MetricsClose()

RETURN hCtx


STATIC PROCEDURE _SafeE11( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


STATIC FUNCTION _CRLF() ; RETURN Chr( 13 ) + Chr( 10 )


//
// La constante HIX_DEFAULT_PEEK_BYTES debe valer 2048 — el mismo
// valor que config detector.peek_bytes por defecto. Si alguien la
// baja, el clasificador pierde cabeceras que caen fuera del buffer.
//
STATIC PROCEDURE _E11_PeekBytesConst( hCtx )

   HixTU_Check( hCtx, HIX_DEFAULT_PEEK_BYTES == 2048, ;
      "E11: HIX_DEFAULT_PEEK_BYTES == 2048", 2048, HIX_DEFAULT_PEEK_BYTES )

RETURN


//
// Baseline — un peek LongPoll corto sigue clasificandose correcto.
//
STATIC PROCEDURE _E11_LongPollShort( hCtx )

   LOCAL cPeek := "GET /lp HTTP/1.1" + _CRLF() + ;
                 "Host: 127.0.0.1"   + _CRLF() + ;
                 "x-hix-longpoll: true" + _CRLF() + _CRLF()

   HixTU_Check( hCtx, HIX_DetectProtocol( cPeek ) == HIX_CONN_LONGPOLL, ;
      "E11: LongPoll corto -> LONGPOLL", HIX_CONN_LONGPOLL, HIX_DetectProtocol( cPeek ) )

RETURN


//
// x-hix-longpoll detras de una cookie grande (~1500 bytes). Con el
// limite antiguo de 512 este caso fallaba — la cabecera caia fuera
// del peek y el request iba por el pool HTTP.
//
STATIC PROCEDURE _E11_LongPollDeepHeader( hCtx )

   LOCAL cBigCookie := Replicate( "A", 1500 )

   LOCAL cPeek := "GET /lp HTTP/1.1" + _CRLF() + ;
                 "Host: 127.0.0.1"   + _CRLF() + ;
                 "Cookie: session=" + cBigCookie + _CRLF() + ;
                 "x-hix-longpoll: true" + _CRLF() + _CRLF()

   HixTU_Check( hCtx, HIX_DetectProtocol( cPeek ) == HIX_CONN_LONGPOLL, ;
      "E11: LongPoll con cookie 1500B -> LONGPOLL", HIX_CONN_LONGPOLL, HIX_DetectProtocol( cPeek ) )

RETURN
