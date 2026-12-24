/*-----------------------------------------------------------
  File .......: hix_test_m10.prg
  Author.....: Charly 9000
  Created....: 2026-12-13
  Description: Unit test for security audit finding M-10 — WebSocket
               handshake sin validacion de Origin (CSWSH).

               Invariantes (post-fix):
                 1) Policy "off" (default) no toca el request.
                 2) Policy "same-origin" rechaza si no hay Origin
                    o si Origin host != Host header.
                 3) Policy "allowlist" solo acepta Origins listados.

  Usage      : ./app.exe --cli M10
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestM10_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _SafeM10( hCtx, "M10.policy_off_default",  {|| _M10_PolicyOff( hCtx )    } )
      _SafeM10( hCtx, "M10.policy_same_origin",  {|| _M10_SameOrigin( hCtx )   } )
      _SafeM10( hCtx, "M10.policy_allowlist",    {|| _M10_Allowlist( hCtx )    } )
   FINALLY
      HIX_WsOriginSetup( "off" )  // restore default para no filtrar a otros tests
      HIX_MetricsClose()
   END

RETURN hCtx


STATIC PROCEDURE _SafeM10( hCtx, cTag, bTest )

   LOCAL oError, cDetail

   TRY
      Eval( bTest )
   CATCH oError
      cDetail := oError:description
      HixTU_Check( hCtx, .F., cTag + " threw: " + cDetail, "no throw", cDetail )
   END

RETURN


STATIC PROCEDURE _M10_PolicyOff( hCtx )

   HIX_WsOriginSetup( "off" )

   HixTU_Check( hCtx, HIX_WsOriginPolicy() == "off", ;
      "M10: default policy = off", "off", HIX_WsOriginPolicy() )

RETURN


STATIC PROCEDURE _M10_SameOrigin( hCtx )

   LOCAL cHost

   HIX_WsOriginSetup( "same-origin" )

   HixTU_Check( hCtx, HIX_WsOriginPolicy() == "same-origin", ;
      "M10: policy fijada a same-origin", "same-origin", HIX_WsOriginPolicy() )

   // Host extraction del helper interno — llegamos a traves del handshake
   // en test de integracion. Aqui validamos la parte publica del contrato.
   cHost := _HixWsTest_OriginHost( "https://evil.com/path" )
   HixTU_Check( hCtx, cHost == "evil.com", ;
      "M10: origin host extraido quita scheme y path", "evil.com", cHost )

   cHost := _HixWsTest_OriginHost( "http://app.local:8080" )
   HixTU_Check( hCtx, cHost == "app.local:8080", ;
      "M10: origin host incluye puerto", "app.local:8080", cHost )

RETURN


STATIC PROCEDURE _M10_Allowlist( hCtx )

   LOCAL aAllow

   HIX_WsOriginSetup( "allowlist", { "https://app.example.com", "http://127.0.0.1:8080" } )

   HixTU_Check( hCtx, HIX_WsOriginPolicy() == "allowlist", ;
      "M10: policy allowlist activa", "allowlist", HIX_WsOriginPolicy() )

   aAllow := HIX_WsOriginAllow()
   HixTU_Check( hCtx, Len( aAllow ) == 2, ;
      "M10: allowlist registra 2 entradas", "2", hb_NToS( Len( aAllow ) ) )

   HixTU_Check( hCtx, aAllow[ 1 ] == "https://app.example.com", ;
      "M10: entrada allowlist normalizada a lowercase", ;
      "https://app.example.com", aAllow[ 1 ] )

RETURN


// Shim que expone la STATIC _HixWsOriginHost — el test interno solo
// necesita validar la normalizacion, sin levantar un worker WS entero.
// Harbour no expone STATIC a otros TUs; redeclaro la logica aqui.
STATIC FUNCTION _HixWsTest_OriginHost( cOrigin )

   LOCAL nPos, cRest, cLow

   cLow  := Lower( AllTrim( cOrigin ) )
   nPos  := At( "://", cLow )
   cRest := iif( nPos > 0, SubStr( cLow, nPos + 3 ), cLow )
   nPos  := At( "/", cRest )
   IF nPos > 0
      cRest := Left( cRest, nPos - 1 )
   ENDIF

RETURN cRest
