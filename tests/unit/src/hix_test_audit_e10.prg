/*-----------------------------------------------------------
  File ......: hix_test_audit_e10.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding E10 — "el worker SSE
               es inalcanzable: el clasificador no mira
               text/event-stream".

               Lectura del auditor vs. diseno actual:
                 El auditor observa que HIX_CONN_SSE y el worker SSE
                 legacy en hix_worker_otros.prg existen pero no reciben
                 trafico porque HIX_DetectProtocol no los selecciona.
                 Concluye "finding Alta: activar la rama".

                 Desde v2.1.03 (commit c9158ec) la decision explicita
                 fue la opuesta: SSE no pasa por un pool dedicado, va
                 por el router como ruta normal con flag stream:true
                 (ver hix_bible §11 y examples/web/hi/www/controllers/
                 api_sse_clock.prg). El codigo del worker SSE legacy
                 quedo de transicion.

               Cierre E10 — defer/diseno:
                 La rama SSE en el clasificador queda desactivada a
                 proposito. Un request "GET /ev + Accept: text/event-
                 stream" se clasifica HIX_CONN_HTTP y entra al pool
                 HTTP; el router despacha la ruta con stream:true y
                 el dispatcher usa server.stream_exec_timeout_ms.

                 Si en el futuro se decide limpiar el worker SSE
                 legacy (hix_worker_otros.prg + la rama Otros en
                 hix_server.prg:751) se abrira plan dedicado.

               Esta regresion:
                 1) Un peek SSE estandar clasifica HTTP (no SSE).
                 2) Un peek SSE legacy tampoco clasifica SSE.
                 3) La constante HIX_CONN_SSE sigue disponible para
                    quien quiera activar el bus manualmente.

  Usage      : ./app.exe --cli Audit/E10
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_const.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditE10_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _SafeE10( hCtx, "E10.eventsource.goes.http",   {|| _E10_EventSourceHttp( hCtx ) } )
      _SafeE10( hCtx, "E10.mixed.accept.goes.http",  {|| _E10_MixedAcceptHttp( hCtx ) } )
      _SafeE10( hCtx, "E10.sse.constant.available",  {|| _E10_SseConstant(     hCtx ) } )
   FINALLY
   END

   HIX_MetricsClose()

RETURN hCtx


STATIC PROCEDURE _SafeE10( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


STATIC FUNCTION _CRLF() ; RETURN Chr( 13 ) + Chr( 10 )


//
// Un request de EventSource estandar ha de resolverse como HTTP.
// SSE va por el router con stream:true, no por el pool Otros.
//
STATIC PROCEDURE _E10_EventSourceHttp( hCtx )

   LOCAL cPeek := "GET /events HTTP/1.1" + _CRLF() + ;
                 "Host: 127.0.0.1" + _CRLF() + ;
                 "Accept: text/event-stream" + _CRLF() + ;
                 "Cache-Control: no-cache" + _CRLF() + _CRLF()

   HixTU_Check( hCtx, HIX_DetectProtocol( cPeek ) == HIX_CONN_HTTP, ;
      "E10: EventSource peek se clasifica como HTTP (via router)", HIX_CONN_HTTP, HIX_DetectProtocol( cPeek ) )

RETURN


//
// Accept mixto (text/html, text/event-stream) idem — HTTP.
//
STATIC PROCEDURE _E10_MixedAcceptHttp( hCtx )

   LOCAL cPeek := "GET /events HTTP/1.1" + _CRLF() + ;
                 "Host: 127.0.0.1" + _CRLF() + ;
                 "Accept: text/html, text/event-stream" + _CRLF() + _CRLF()

   HixTU_Check( hCtx, HIX_DetectProtocol( cPeek ) == HIX_CONN_HTTP, ;
      "E10: Accept mixto se clasifica HTTP (via router)", HIX_CONN_HTTP, HIX_DetectProtocol( cPeek ) )

RETURN


//
// HIX_CONN_SSE sigue definida — quien quiera el bus legacy puede
// activarlo manualmente devolviendo esa constante desde un hook.
//
STATIC PROCEDURE _E10_SseConstant( hCtx )

   HixTU_Check( hCtx, HIX_CONN_SSE == "SSE", ;
      "E10: constante HIX_CONN_SSE sigue disponible", "SSE", HIX_CONN_SSE )

RETURN
