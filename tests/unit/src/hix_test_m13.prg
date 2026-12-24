/*-----------------------------------------------------------
  File .......: hix_test_m13.prg
  Author.....: Charly 9000
  Created....: 2026-12-13
  Description: Unit test for security audit finding M-13 — cookie
               Secure consultaba server.ssl de la config en vez
               del esquema real del request.

               Root cause: HIX_SetCookie fijaba Secure segun
               HIX_IsHttpsServer(), que lee UConfig("server","ssl").
               En topologias clasicas el listener HIX es HTTP
               plano detras de un reverse proxy TLS: el request
               llega por HTTPS (X-Forwarded-Proto: https) pero
               ssl=.F. en la config → las cookies van sin
               atributo Secure y pueden ser capturadas por MITM
               entre el navegador y el proxy.

               Invariantes (post-fix):
                 1) Server local HTTPS → Secure (igual que antes).
                 2) Server local HTTP + oReq:cProtoScheme=="https"
                    → Secure (nuevo).
                 3) Server local HTTP + oReq:cProtoScheme=="http"
                    → sin Secure (no romper HTTP puro).

  Usage      : ./app.exe --cli M13
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestM13_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL xPrev

   HIX_MetricsInit()
   xPrev := HIX_IsHttpsServerForTest( NIL ) // reset
   HIX_IsHttpsServerForTest( .F. )          // forzar server HTTP plano

   TRY
      _SafeM13( hCtx, "M13.http_plain_no_secure",   {|| _M13_HttpPlain( hCtx )    } )
      _SafeM13( hCtx, "M13.fwd_https_adds_secure",  {|| _M13_FwdHttps( hCtx )     } )
      _SafeM13( hCtx, "M13.tls_server_still_secure",{|| _M13_TlsServer( hCtx )    } )
   FINALLY
      HIX_IsHttpsServerForTest( NIL )       // restore
      HIX_MetricsClose()
   END

RETURN hCtx


STATIC PROCEDURE _SafeM13( hCtx, cTag, bTest )

   LOCAL oError, cDetail

   TRY
      Eval( bTest )
   CATCH oError
      cDetail := oError:description
      HixTU_Check( hCtx, .F., cTag + " threw: " + cDetail, "no throw", cDetail )
   END

RETURN


STATIC FUNCTION _EmitLine( cProtoScheme )

   LOCAL oReq := THixRequest():New()
   LOCAL x

   oReq:cProtoScheme := cProtoScheme
   HIX_SetCookie( oReq, "sid", "abc", 0 )
   x := hb_HGetDef( oReq:hExtraHeaders, "Set-Cookie", "" )
   IF ValType( x ) == "A" .AND. Len( x ) > 0
      RETURN x[ 1 ]
   ENDIF

RETURN hb_CStr( x )


STATIC PROCEDURE _M13_HttpPlain( hCtx )

   LOCAL cLine := _EmitLine( "http" )

   HixTU_Check( hCtx, ! ( "Secure" $ cLine ), ;
      "M13: server http + proto=http → cookie sin Secure", ".F.", ;
      iif( "Secure" $ cLine, ".T.", ".F." ) )

RETURN


STATIC PROCEDURE _M13_FwdHttps( hCtx )

   LOCAL cLine := _EmitLine( "https" )

   HixTU_Check( hCtx, "Secure" $ cLine, ;
      "M13: server http detras de proxy TLS → Secure emitido", ".T.", ;
      iif( "Secure" $ cLine, ".T.", ".F." ) )

RETURN


STATIC PROCEDURE _M13_TlsServer( hCtx )

   LOCAL cLine

   HIX_IsHttpsServerForTest( .T. )
   cLine := _EmitLine( "http" )
   HIX_IsHttpsServerForTest( .F. )       // restore

   HixTU_Check( hCtx, "Secure" $ cLine, ;
      "M13: server TLS directo → Secure (fallback)", ".T.", ;
      iif( "Secure" $ cLine, ".T.", ".F." ) )

RETURN
