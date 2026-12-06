/*-----------------------------------------------------------
  File ......: hix_test_audit_d16.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding D16 — headers
               duplicados non-whitelisted.

               Patron antes del fix:
                 F1 solo rechazaba duplicados de content-length,
                 transfer-encoding, host. Para cualquier otro
                 header, la segunda ocurrencia hacia silent
                 overwrite en ::hHeaders[cHdrKey] := cHdrVal.

                 Vectores abiertos:
                   - Authorization doble -> proxy ve la primera,
                     backend ve la segunda (auth confusion).
                   - Cookie doble -> idem con sesion.
                   - Content-Type doble -> mismatch de parsing
                     (JSON vs form-urlencoded).

               Fix v2.5.30:
                 1) Ampliar lista single-value: + authorization,
                    cookie, content-type.
                 2) Resto de headers: combinar con ", " (RFC 7230
                    §3.2.2) en lugar de silent-overwrite.

  Usage      : ./app.exe --cli Audit/D16
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditD16_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _SafeD16( hCtx, "D16.reject.dup.authorization",   {|| _D16_DupAuth(      hCtx ) } )
      _SafeD16( hCtx, "D16.reject.dup.cookie",          {|| _D16_DupCookie(    hCtx ) } )
      _SafeD16( hCtx, "D16.reject.dup.content.type",    {|| _D16_DupCType(     hCtx ) } )
      _SafeD16( hCtx, "D16.combine.dup.x-custom",       {|| _D16_CombineX(     hCtx ) } )
      _SafeD16( hCtx, "D16.combine.dup.accept",         {|| _D16_CombineAcc(   hCtx ) } )
      _SafeD16( hCtx, "D16.no.combine.single.x-custom", {|| _D16_NoCombine(    hCtx ) } )
   FINALLY
   END

   HIX_MetricsClose()

RETURN hCtx


STATIC PROCEDURE _SafeD16( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


STATIC FUNCTION _CRLF() ; RETURN Chr( 13 ) + Chr( 10 )


STATIC FUNCTION _ParseRaw( cRaw )

   LOCAL oIO  := TMockIO():New( cRaw, "" )
   LOCAL oReq := THixRequest():New( oIO, "127.0.0.1", .F. )

   oReq:Read()

RETURN oReq


// --------------------------------------------------------------------
// Rechazo de duplicados en single-value headers (F1 + D16 extensions).
// --------------------------------------------------------------------
STATIC PROCEDURE _D16_DupAuth( hCtx )

   LOCAL oReq := _ParseRaw( ;
      "GET / HTTP/1.1" + _CRLF() + ;
      "Host: x" + _CRLF() + ;
      "Authorization: Bearer A" + _CRLF() + ;
      "Authorization: Bearer B" + _CRLF() + ;
      _CRLF() )

   HixTU_Check( hCtx, oReq:nReadError == 2, ;
      "D16: Authorization duplicado rechazado 400", "2", hb_NToS( oReq:nReadError ) )

RETURN


STATIC PROCEDURE _D16_DupCookie( hCtx )

   LOCAL oReq := _ParseRaw( ;
      "GET / HTTP/1.1" + _CRLF() + ;
      "Host: x" + _CRLF() + ;
      "Cookie: sid=A" + _CRLF() + ;
      "Cookie: sid=B" + _CRLF() + ;
      _CRLF() )

   HixTU_Check( hCtx, oReq:nReadError == 2, ;
      "D16: Cookie duplicado rechazado 400", "2", hb_NToS( oReq:nReadError ) )

RETURN


STATIC PROCEDURE _D16_DupCType( hCtx )

   LOCAL oReq := _ParseRaw( ;
      "POST / HTTP/1.1" + _CRLF() + ;
      "Host: x" + _CRLF() + ;
      "Content-Type: application/json" + _CRLF() + ;
      "Content-Type: application/x-www-form-urlencoded" + _CRLF() + ;
      _CRLF() )

   HixTU_Check( hCtx, oReq:nReadError == 2, ;
      "D16: Content-Type duplicado rechazado 400", "2", hb_NToS( oReq:nReadError ) )

RETURN


// --------------------------------------------------------------------
// Combinar duplicados en non-single-value headers (RFC 7230 §3.2.2).
// --------------------------------------------------------------------
STATIC PROCEDURE _D16_CombineX( hCtx )

   LOCAL oReq := _ParseRaw( ;
      "GET / HTTP/1.1" + _CRLF() + ;
      "Host: x" + _CRLF() + ;
      "X-Custom: one" + _CRLF() + ;
      "X-Custom: two" + _CRLF() + ;
      _CRLF() )

   HixTU_Check( hCtx, oReq:nReadError == 0, ;
      "D16: X-Custom doble no rompe parsing", "0", hb_NToS( oReq:nReadError ) )

   HixTU_Check( hCtx, hb_HGetDef( oReq:hHeaders, "x-custom", "" ) == "one, two", ;
      "D16: X-Custom doble combinado con ', '", "one, two", hb_HGetDef( oReq:hHeaders, "x-custom", "" ) )

RETURN


STATIC PROCEDURE _D16_CombineAcc( hCtx )

   LOCAL oReq := _ParseRaw( ;
      "GET / HTTP/1.1" + _CRLF() + ;
      "Host: x" + _CRLF() + ;
      "Accept: text/html" + _CRLF() + ;
      "Accept: application/json" + _CRLF() + ;
      _CRLF() )

   HixTU_Check( hCtx, oReq:nReadError == 0, ;
      "D16: Accept doble parseado OK", "0", hb_NToS( oReq:nReadError ) )

   HixTU_Check( hCtx, hb_HGetDef( oReq:hHeaders, "accept", "" ) == "text/html, application/json", ;
      "D16: Accept doble combinado", "text/html, application/json", hb_HGetDef( oReq:hHeaders, "accept", "" ) )

RETURN


STATIC PROCEDURE _D16_NoCombine( hCtx )

   LOCAL oReq := _ParseRaw( ;
      "GET / HTTP/1.1" + _CRLF() + ;
      "Host: x" + _CRLF() + ;
      "X-Trace: abc123" + _CRLF() + ;
      _CRLF() )

   HixTU_Check( hCtx, hb_HGetDef( oReq:hHeaders, "x-trace", "" ) == "abc123", ;
      "D16: single occurrence sin combinar", "abc123", hb_HGetDef( oReq:hHeaders, "x-trace", "" ) )

RETURN
