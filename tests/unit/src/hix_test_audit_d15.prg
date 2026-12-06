/*-----------------------------------------------------------
  File ......: hix_test_audit_d15.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding D15 — request
               line y headers malformados aceptados.

               Patron antes del fix:
                 THixRequest:Read solo verificaba que la request
                 line tuviera >= 3 tokens separados por espacio.
                 Sin validar que el metodo fuera un token RFC 7230,
                 que la version fuera HTTP/1.x, ni que los nombres
                 de header carecieran de espacios/control chars.

                 Vectores aceptados en pre-fix:
                   - "GET POST / HTTP/1.1" (4 tokens)
                   - "G\x00ET / HTTP/1.1" (control char en metodo)
                   - "GET / HTTP/9.9" (version desconocida)
                   - "Host : foo" (espacio antes del colon — smuggling)
                   - "fo\x00o: bar" (control char en nombre)

               Fix v2.5.29:
                 1) aParts len != 3 → 400
                 2) Metodo debe pasar _HixIsHttpToken (tchar)
                 3) Protocolo debe ser HTTP/1.0 o HTTP/1.1
                 4) Header name: sin espacio antes del colon, debe
                    pasar _HixIsHttpToken.

  Usage      : ./app.exe --cli Audit/D15
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditD15_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _SafeD15( hCtx, "D15.token.valid",           {|| _D15_TokenValid(       hCtx ) } )
      _SafeD15( hCtx, "D15.token.rejects.ctrl",    {|| _D15_TokenRejectsCtrl( hCtx ) } )
      _SafeD15( hCtx, "D15.token.rejects.empty",   {|| _D15_TokenRejectsEmpty(hCtx ) } )
      _SafeD15( hCtx, "D15.token.rejects.space",   {|| _D15_TokenRejectsSpace(hCtx ) } )
      _SafeD15( hCtx, "D15.version.accepts.1x",    {|| _D15_VersionAccepts(   hCtx ) } )
      _SafeD15( hCtx, "D15.version.rejects.other", {|| _D15_VersionRejects(   hCtx ) } )
      _SafeD15( hCtx, "D15.parse.extra.parts",     {|| _D15_RequestLineExtra( hCtx ) } )
      _SafeD15( hCtx, "D15.parse.method.ctrl",     {|| _D15_MethodCtrl(       hCtx ) } )
      _SafeD15( hCtx, "D15.parse.bad.version",     {|| _D15_BadVersion(       hCtx ) } )
      _SafeD15( hCtx, "D15.parse.header.sp.colon", {|| _D15_HeaderSpaceColon( hCtx ) } )
      _SafeD15( hCtx, "D15.parse.header.empty",    {|| _D15_HeaderEmptyName(  hCtx ) } )
      _SafeD15( hCtx, "D15.parse.header.ctrl",     {|| _D15_HeaderCtrlName(   hCtx ) } )
      _SafeD15( hCtx, "D15.parse.good.request",    {|| _D15_GoodRequest(      hCtx ) } )
   FINALLY
   END

   HIX_MetricsClose()

RETURN hCtx


STATIC PROCEDURE _SafeD15( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


STATIC FUNCTION _CRLF() ; RETURN Chr( 13 ) + Chr( 10 )


// --------------------------------------------------------------------
// Unit tests sobre los validadores exportados.
// --------------------------------------------------------------------
STATIC PROCEDURE _D15_TokenValid( hCtx )

   HixTU_Check( hCtx, HIX_IsHttpTokenForTest( "GET" ), "D15: GET es token", ".T.", "" )
   HixTU_Check( hCtx, HIX_IsHttpTokenForTest( "X-Custom-Header_42" ), "D15: X-Custom-Header_42 es token", ".T.", "" )
   HixTU_Check( hCtx, HIX_IsHttpTokenForTest( "a!#$%&'*+-.^_`|~1z" ), "D15: tchar set completo", ".T.", "" )

RETURN


STATIC PROCEDURE _D15_TokenRejectsCtrl( hCtx )

   HixTU_Check( hCtx, ! HIX_IsHttpTokenForTest( "GE" + Chr( 0 ) + "T" ), "D15: rechaza NUL en token", ".F.", "" )
   HixTU_Check( hCtx, ! HIX_IsHttpTokenForTest( "GE" + Chr( 10 ) + "T" ), "D15: rechaza LF en token", ".F.", "" )

RETURN


STATIC PROCEDURE _D15_TokenRejectsEmpty( hCtx )

   HixTU_Check( hCtx, ! HIX_IsHttpTokenForTest( "" ), "D15: rechaza token vacio", ".F.", "" )
   HixTU_Check( hCtx, ! HIX_IsHttpTokenForTest( NIL ), "D15: rechaza NIL", ".F.", "" )

RETURN


STATIC PROCEDURE _D15_TokenRejectsSpace( hCtx )

   HixTU_Check( hCtx, ! HIX_IsHttpTokenForTest( "GE T" ), "D15: rechaza espacio en token", ".F.", "" )
   HixTU_Check( hCtx, ! HIX_IsHttpTokenForTest( "GET:" ), "D15: rechaza colon en token", ".F.", "" )
   HixTU_Check( hCtx, ! HIX_IsHttpTokenForTest( "@foo" ), "D15: rechaza @ en token", ".F.", "" )

RETURN


STATIC PROCEDURE _D15_VersionAccepts( hCtx )

   HixTU_Check( hCtx, HIX_IsHttpVersionForTest( "HTTP/1.1" ), "D15: HTTP/1.1 aceptada", ".T.", "" )
   HixTU_Check( hCtx, HIX_IsHttpVersionForTest( "HTTP/1.0" ), "D15: HTTP/1.0 aceptada", ".T.", "" )

RETURN


STATIC PROCEDURE _D15_VersionRejects( hCtx )

   HixTU_Check( hCtx, ! HIX_IsHttpVersionForTest( "HTTP/0.9" ), "D15: HTTP/0.9 rechazada", ".F.", "" )
   HixTU_Check( hCtx, ! HIX_IsHttpVersionForTest( "HTTP/2.0" ), "D15: HTTP/2.0 rechazada", ".F.", "" )
   HixTU_Check( hCtx, ! HIX_IsHttpVersionForTest( "HTTP/9.9" ), "D15: HTTP/9.9 rechazada", ".F.", "" )
   HixTU_Check( hCtx, ! HIX_IsHttpVersionForTest( "FOO" ), "D15: FOO rechazada", ".F.", "" )
   HixTU_Check( hCtx, ! HIX_IsHttpVersionForTest( "" ), "D15: vacia rechazada", ".F.", "" )

RETURN


// --------------------------------------------------------------------
// End-to-end tests via TMockIO. Verifican que THixRequest:Read
// devuelve .F. y nReadError == HIX_REQ_ERR_BADREQ (2).
// --------------------------------------------------------------------
STATIC FUNCTION _ParseRaw( cRaw )

   LOCAL oIO  := TMockIO():New( cRaw, "" )
   LOCAL oReq := THixRequest():New( oIO, "127.0.0.1", .F. )

   oReq:Read()

RETURN oReq


STATIC PROCEDURE _D15_RequestLineExtra( hCtx )

   LOCAL oReq := _ParseRaw( "GET /a /b HTTP/1.1" + _CRLF() + "Host: x" + _CRLF() + _CRLF() )

   HixTU_Check( hCtx, oReq:nReadError == 2, ;
      "D15: request line con >3 tokens rechazada 400", "2", hb_NToS( oReq:nReadError ) )

RETURN


STATIC PROCEDURE _D15_MethodCtrl( hCtx )

   LOCAL oReq := _ParseRaw( "GE" + Chr( 0 ) + "T / HTTP/1.1" + _CRLF() + "Host: x" + _CRLF() + _CRLF() )

   HixTU_Check( hCtx, oReq:nReadError == 2, ;
      "D15: metodo con NUL rechazado 400", "2", hb_NToS( oReq:nReadError ) )

RETURN


STATIC PROCEDURE _D15_BadVersion( hCtx )

   LOCAL oReq := _ParseRaw( "GET / HTTP/9.9" + _CRLF() + "Host: x" + _CRLF() + _CRLF() )

   HixTU_Check( hCtx, oReq:nReadError == 2, ;
      "D15: version HTTP/9.9 rechazada 400", "2", hb_NToS( oReq:nReadError ) )

RETURN


STATIC PROCEDURE _D15_HeaderSpaceColon( hCtx )

   LOCAL oReq := _ParseRaw( "GET / HTTP/1.1" + _CRLF() + "Host : x" + _CRLF() + _CRLF() )

   HixTU_Check( hCtx, oReq:nReadError == 2, ;
      "D15: 'Host : x' (espacio antes colon) rechazado 400", "2", hb_NToS( oReq:nReadError ) )

RETURN


STATIC PROCEDURE _D15_HeaderEmptyName( hCtx )

   LOCAL oReq := _ParseRaw( "GET / HTTP/1.1" + _CRLF() + ": value" + _CRLF() + _CRLF() )

   HixTU_Check( hCtx, oReq:nReadError == 2, ;
      "D15: header con nombre vacio rechazado 400", "2", hb_NToS( oReq:nReadError ) )

RETURN


STATIC PROCEDURE _D15_HeaderCtrlName( hCtx )

   LOCAL oReq := _ParseRaw( "GET / HTTP/1.1" + _CRLF() + "fo" + Chr( 7 ) + "o: value" + _CRLF() + _CRLF() )

   HixTU_Check( hCtx, oReq:nReadError == 2, ;
      "D15: header name con BEL rechazado 400", "2", hb_NToS( oReq:nReadError ) )

RETURN


STATIC PROCEDURE _D15_GoodRequest( hCtx )

   LOCAL oReq := _ParseRaw( "GET /path HTTP/1.1" + _CRLF() + ;
      "Host: x" + _CRLF() + ;
      "X-Custom_Hdr: value" + _CRLF() + ;
      _CRLF() )

   HixTU_Check( hCtx, oReq:nReadError == 0, ;
      "D15: request valida pasa parsing sin error", "0", hb_NToS( oReq:nReadError ) )

   HixTU_Check( hCtx, oReq:cMethod == "GET", ;
      "D15: metodo parseado", "GET", oReq:cMethod )

   HixTU_Check( hCtx, hb_HGetDef( oReq:hHeaders, "x-custom_hdr", "" ) == "value", ;
      "D15: header custom parseado", "value", hb_HGetDef( oReq:hHeaders, "x-custom_hdr", "" ) )

RETURN
