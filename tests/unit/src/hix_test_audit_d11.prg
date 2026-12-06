/*-----------------------------------------------------------
  File ......: hix_test_audit_d11.prg
  Author.....: Charly 9000
  Created....: 2026-11-28
  Description: Regression test for audit finding D11 — HTTP
               pipelining: bytes de peticion 2 perdidos.

               Patron antes del fix:
                 ReadHeaders lee del socket en chunks de 1024.
                 Si el cliente envia request 1 (GET) pegado a
                 request 2 (pipelining), el recv devuelve ambos.
                 ReadHeaders encuentra CRLFCRLF y devuelve TODO
                 cRaw. El worker procesa el request 1 pero el
                 inicio del request 2 queda enterrado en el
                 retorno y nadie lo consume: proximo
                 ReadHeaders empieza desde cero, pierde esos
                 bytes.

                 Caso similar body-prefix: "POST /x\r\n
                 Content-Length: 4\r\n\r\nABCD" llega en un
                 solo recv. ReadHeaders retorna todo, el worker
                 extrae "ABCD" a cBodyPre — ok. Pero esto
                 acopla request+body en vez de dejar al IO
                 saber donde cortar.

               Fix v2.5.25:
                 THixIO:cPending — buffer por-conexion que
                 guarda bytes del recv que sobren tras el
                 CRLFCRLF. Read() y ReadHeaders() los consumen
                 primero antes de tocar el socket. Pipelining
                 y body-prefix pasan por la misma via.

  Usage      : ./app.exe --cli Audit/D11
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditD11_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _SafeD11( hCtx, "D11.pipelining.two.requests", {|| _D11_PipeliningTwo( hCtx )    } )
      _SafeD11( hCtx, "D11.body.prefix.in.pending",  {|| _D11_BodyPrefix( hCtx )       } )
      _SafeD11( hCtx, "D11.headers.exact.no.excess", {|| _D11_ExactNoExcess( hCtx )    } )
      _SafeD11( hCtx, "D11.read.split.between.pending.and.socket", {|| _D11_ReadSplit( hCtx ) } )
   FINALLY
   END

   HIX_MetricsClose()

RETURN hCtx


STATIC PROCEDURE _SafeD11( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


STATIC FUNCTION _MakeIO()
   LOCAL oIO := THixIO():New( NIL )
RETURN oIO


STATIC FUNCTION _CRLF() ; RETURN Chr( 13 ) + Chr( 10 )


// --------------------------------------------------------------------
// D11.pipelining.two.requests — dos requests enteros en cPending.
// ReadHeaders() debe devolver solo el primero, y una segunda llamada
// debe devolver el segundo sin tocar el socket (socket es NIL).
// Antes del fix: el recv llegaba con los dos pegados y el segundo
// se perdia.
// --------------------------------------------------------------------
STATIC PROCEDURE _D11_PipeliningTwo( hCtx )

   LOCAL oIO := _MakeIO()
   LOCAL cReq1, cReq2, cGot1, cGot2

   cReq1 := "GET /one HTTP/1.1" + _CRLF() + "Host: x" + _CRLF() + _CRLF()
   cReq2 := "GET /two HTTP/1.1" + _CRLF() + "Host: y" + _CRLF() + _CRLF()

   // Simular que un recv() previo (hipotetico) hubiese guardado los dos
   // juntos. Con el fix D11 esto lo hace ReadHeaders mismo: al encontrar
   // CRLFCRLF tras el primer request, deja el resto en ::cPending.
   oIO:cPending := cReq1 + cReq2

   cGot1 := oIO:ReadHeaders( 100 )

   HixTU_Check( hCtx, cGot1 == cReq1, ;
      "D11: ReadHeaders devuelve solo request #1", ;
      "<req1 ends in CRLFCRLF>", ;
      iif( cGot1 == NIL, "NIL", "len=" + hb_NToS( Len( cGot1 ) ) ) )

   HixTU_Check( hCtx, oIO:cPending == cReq2, ;
      "D11: sobrante en cPending == request #2 completo", ;
      "len=" + hb_NToS( Len( cReq2 ) ), ;
      "len=" + hb_NToS( Len( oIO:cPending ) ) )

   cGot2 := oIO:ReadHeaders( 100 )

   HixTU_Check( hCtx, cGot2 == cReq2, ;
      "D11: segunda ReadHeaders consume request #2 sin socket", ;
      "<req2 complete>", ;
      iif( cGot2 == NIL, "NIL", "len=" + hb_NToS( Len( cGot2 ) ) ) )

   HixTU_Check( hCtx, Len( oIO:cPending ) == 0, ;
      "D11: cPending vacio tras consumir ambos", ;
      "0", ;
      hb_NToS( Len( oIO:cPending ) ) )

RETURN


// --------------------------------------------------------------------
// D11.body.prefix.in.pending — recv con headers + prefijo del body en
// mismo buffer. ReadHeaders devuelve solo headers (hasta CRLFCRLF) y
// deja el body-prefix en cPending. Read(N) lo recoge.
// --------------------------------------------------------------------
STATIC PROCEDURE _D11_BodyPrefix( hCtx )

   LOCAL oIO := _MakeIO()
   LOCAL cHeaders, cBodyPre, cGot, cBody

   cHeaders := "POST /post HTTP/1.1" + _CRLF() + ;
               "Content-Length: 4"   + _CRLF() + _CRLF()
   cBodyPre := "ABCD"

   oIO:cPending := cHeaders + cBodyPre

   cGot := oIO:ReadHeaders( 100 )

   HixTU_Check( hCtx, cGot == cHeaders, ;
      "D11: ReadHeaders corta en CRLFCRLF y no incluye body", ;
      "len=" + hb_NToS( Len( cHeaders ) ), ;
      iif( cGot == NIL, "NIL", "len=" + hb_NToS( Len( cGot ) ) ) )

   HixTU_Check( hCtx, oIO:cPending == cBodyPre, ;
      "D11: body-prefix queda en cPending intacto", ;
      cBodyPre, ;
      oIO:cPending )

   // Read(4) debe recoger los 4 bytes del body desde cPending.
   cBody := oIO:Read( 4, 100 )

   HixTU_Check( hCtx, cBody == cBodyPre, ;
      "D11: Read(4) consume body desde cPending sin socket", ;
      cBodyPre, ;
      iif( cBody == NIL, "NIL", cBody ) )

RETURN


// --------------------------------------------------------------------
// D11.headers.exact.no.excess — request que termina exactamente en
// CRLFCRLF sin sobrante. cPending debe quedar vacio.
// --------------------------------------------------------------------
STATIC PROCEDURE _D11_ExactNoExcess( hCtx )

   LOCAL oIO := _MakeIO()
   LOCAL cReq, cGot

   cReq := "GET /exact HTTP/1.1" + _CRLF() + "Host: z" + _CRLF() + _CRLF()

   oIO:cPending := cReq

   cGot := oIO:ReadHeaders( 100 )

   HixTU_Check( hCtx, cGot == cReq, ;
      "D11: request exacto sin sobrante -> ReadHeaders devuelve todo", ;
      "len=" + hb_NToS( Len( cReq ) ), ;
      iif( cGot == NIL, "NIL", "len=" + hb_NToS( Len( cGot ) ) ) )

   HixTU_Check( hCtx, Len( oIO:cPending ) == 0, ;
      "D11: cPending vacio tras request exacto", ;
      "0", ;
      hb_NToS( Len( oIO:cPending ) ) )

RETURN


// --------------------------------------------------------------------
// D11.read.fully.satisfied.by.pending — cPending tiene >= bytes
// pedidos. Read() debe devolverlos en un corte limpio sin tocar el
// socket (que es NIL aqui y crashearia si se accediese).
// --------------------------------------------------------------------
STATIC PROCEDURE _D11_ReadSplit( hCtx )

   LOCAL oIO := _MakeIO()
   LOCAL cGot

   oIO:cPending := "ABCDEFGH"

   // Pedimos 5 bytes; cPending aporta 8 — nunca deberia tocar el socket.
   cGot := oIO:Read( 5, 50 )

   HixTU_Check( hCtx, cGot == "ABCDE", ;
      "D11: Read(5) devuelve primeros 5 bytes de cPending sin socket", ;
      "ABCDE", ;
      iif( cGot == NIL, "NIL", cGot ) )

   HixTU_Check( hCtx, oIO:cPending == "FGH", ;
      "D11: cPending conserva los 3 bytes restantes", ;
      "FGH", ;
      oIO:cPending )

RETURN
