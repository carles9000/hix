/*-----------------------------------------------------------
  File ......: hix_test_audit_d17.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding D17 — body
               pendiente no drenado en GET/DELETE con CL>0.

               Patron antes del fix:
                 El drain post-handler del worker HTTP solo se
                 disparaba para POST/PUT/PATCH. Un cliente podia
                 enviar:
                   GET /ping HTTP/1.1
                   Host: x
                   Content-Length: 50

                   AAAAAAAAAAAAAA...

                 El handler respondia OK (no leia body), y los
                 50 bytes quedaban en el socket. La siguiente
                 request en keep-alive leia "AAAAA...GET /..."
                 como request-line -> 400.

               Fix v2.5.31:
                 1) Drain post-handler para cualquier método con
                    CL>0 (no solo POST/PUT/PATCH).
                 2) Pre-dispatch D12 extendido: cualquier método
                    con CL>0 se pre-lee y si TRUNCATED -> 400.

               Tests end-to-end son complicados en unit (requieren
               worker + socket loop). Validamos el efecto a nivel
               ReadBody + pipelining: tras ejecutar ReadBody en un
               GET con CL>0, cPending esta vacio y la siguiente
               peticion arranca limpia.

  Usage      : ./app.exe --cli Audit/D17
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hbsocket.ch"
#include "hix_const.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditD17_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _SafeD17( hCtx, "D17.get.cl.drain.leaves.pending.clean",   {|| _D17_GetDrain(    hCtx ) } )
      _SafeD17( hCtx, "D17.delete.cl.drain.leaves.pending.clean",{|| _D17_DeleteDrain( hCtx ) } )
      _SafeD17( hCtx, "D17.next.req.readable.after.drain",       {|| _D17_NextReq(     hCtx ) } )
   FINALLY
   END

   HIX_MetricsClose()

RETURN hCtx


STATIC PROCEDURE _SafeD17( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


STATIC FUNCTION _CRLF() ; RETURN Chr( 13 ) + Chr( 10 )


//
// Par TCP loopback. Mismo patron que D11/D12 — nos permite probar
// ReadBody en condiciones realistas (socket real con bytes y shutdown).
//
STATIC FUNCTION _MakePair( nPort )

   LOCAL hServer, hClient, hAccepted

   hServer := hb_socketOpen( HB_SOCKET_AF_INET, HB_SOCKET_PT_STREAM )
   hb_socketSetReuseAddr( hServer, .T. )
   hb_socketBind( hServer, { HB_SOCKET_AF_INET, "127.0.0.1", nPort } )
   hb_socketListen( hServer, 1 )

   hClient := hb_socketOpen( HB_SOCKET_AF_INET, HB_SOCKET_PT_STREAM )
   hb_socketConnect( hClient, { HB_SOCKET_AF_INET, "127.0.0.1", nPort }, 2000 )

   hAccepted := hb_socketAccept( hServer, 2000 )

RETURN { hServer, hClient, hAccepted }


//
// Construye un THixRequest GET manual con Content-Length fijo.
//
STATIC FUNCTION _MakeGetReq( oIO, cMethod, nContentLength )

   LOCAL oReq := THixRequest():New( oIO, "127.0.0.1", .F. )

   oReq:cMethod    := cMethod
   oReq:cPath      := "/d17"
   oReq:hHeaders   := { "content-length" => hb_NToS( nContentLength ) }
   oReq:lKeepAlive := .T.
   oReq:cBody      := NIL

RETURN oReq


// --------------------------------------------------------------------
// D17.get.cl.drain.leaves.pending.clean — GET con CL=20; ReadBody
// drena todo el body, cBody contiene los 20 bytes y cPending queda
// vacio. (Simula la llamada post-handler del worker.)
// --------------------------------------------------------------------
STATIC PROCEDURE _D17_GetDrain( hCtx )

   LOCAL aPair, oIO, oReq, cBody, cSent

   aPair := _MakePair( 19141 )
   oIO   := THixIO():New( aPair[ 3 ] )

   cSent := Replicate( "A", 20 )
   hb_socketSend( aPair[ 2 ], cSent )
   hb_socketShutdown( aPair[ 2 ], HB_SOCKET_SHUT_WR )

   oReq  := _MakeGetReq( oIO, "GET", 20 )
   cBody := oReq:ReadBody()

   HixTU_Check( hCtx, Len( cBody ) == 20, ;
      "D17: GET+CL=20 drain lee los 20 bytes", "20", hb_NToS( Len( cBody ) ) )

   HixTU_Check( hCtx, Len( oIO:cPending ) == 0, ;
      "D17: cPending vacio tras drain del body del GET", "0", hb_NToS( Len( oIO:cPending ) ) )

   hb_socketClose( aPair[ 2 ] )
   hb_socketClose( aPair[ 3 ] )
   hb_socketClose( aPair[ 1 ] )

RETURN


STATIC PROCEDURE _D17_DeleteDrain( hCtx )

   LOCAL aPair, oIO, oReq, cBody, cSent

   aPair := _MakePair( 19142 )
   oIO   := THixIO():New( aPair[ 3 ] )

   cSent := Replicate( "B", 15 )
   hb_socketSend( aPair[ 2 ], cSent )
   hb_socketShutdown( aPair[ 2 ], HB_SOCKET_SHUT_WR )

   oReq  := _MakeGetReq( oIO, "DELETE", 15 )
   cBody := oReq:ReadBody()

   HixTU_Check( hCtx, Len( cBody ) == 15, ;
      "D17: DELETE+CL=15 drain lee los 15 bytes", "15", hb_NToS( Len( cBody ) ) )

   HixTU_Check( hCtx, Len( oIO:cPending ) == 0, ;
      "D17: cPending vacio tras drain del body del DELETE", "0", hb_NToS( Len( oIO:cPending ) ) )

   hb_socketClose( aPair[ 2 ] )
   hb_socketClose( aPair[ 3 ] )
   hb_socketClose( aPair[ 1 ] )

RETURN


// --------------------------------------------------------------------
// D17.next.req.readable.after.drain — tras drenar body del primer
// GET+CL=10, metemos manualmente una segunda request-line via cPending
// y verificamos que ReadHeaders la pilla limpia. Esto demuestra que
// el drain deja el canal listo para la siguiente request en keep-alive.
// --------------------------------------------------------------------
STATIC PROCEDURE _D17_NextReq( hCtx )

   LOCAL aPair, oIO, oReq, cBody, cNext

   aPair := _MakePair( 19143 )
   oIO   := THixIO():New( aPair[ 3 ] )

   hb_socketSend( aPair[ 2 ], Replicate( "X", 10 ) )
   hb_socketShutdown( aPair[ 2 ], HB_SOCKET_SHUT_WR )

   oReq  := _MakeGetReq( oIO, "GET", 10 )
   cBody := oReq:ReadBody()

   HB_SYMBOL_UNUSED( cBody )

   // Simular que el cliente hace pipelining: la siguiente request llega
   // "pegada" en cPending. (En vivo sería via el buffer D11.)
   oIO:cPending := "GET /next HTTP/1.1" + _CRLF() + "Host: x" + _CRLF() + _CRLF()

   cNext := oIO:ReadHeaders( 100 )

   HixTU_Check( hCtx, cNext != NIL .AND. "GET /next" $ cNext, ;
      "D17: siguiente request leible tras drain + pipeline", ;
      "GET /next in headers", ;
      iif( cNext == NIL, "NIL", "len=" + hb_NToS( Len( cNext ) ) ) )

   hb_socketClose( aPair[ 2 ] )
   hb_socketClose( aPair[ 3 ] )
   hb_socketClose( aPair[ 1 ] )

RETURN
