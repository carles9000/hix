/*-----------------------------------------------------------
  File ......: hix_test_audit_e8.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding E8 — "URoute no
               codifica parametros (hix_router.prg:URoute)".

               Fix v2.5.46:
                 - Nueva HIX_UrlEncode( cStr ) en hix_request.prg
                   siguiendo RFC 3986 unreserved (A-Z a-z 0-9 - _ . ~).
                 - URoute() ahora pasa cada argumento por HIX_UrlEncode
                   antes de sustituir el placeholder :var.
                 - Antes: URoute("user", "ana/bob") -> "/users/ana/bob"
                   (una barra extra inyectada rompia el matching de
                   rutas subsiguientes y permitia path injection en
                   URLs generadas del lado servidor).

               Invariantes:
                 1) ASCII alfanumerico se preserva.
                 2) "/" -> "%2F", "?" -> "%3F", "#" -> "%23",
                    " " -> "%20", "%" -> "%25".
                 3) UTF-8 multibyte se encodea byte a byte.
                 4) Caracteres unreserved (-, _, ., ~) NO se encodean.
                 5) URoute integra el encode: parametro con "/" no
                    inyecta una barra extra en el path generado.

  Usage      : ./app.exe --cli Audit/E08
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_const.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditE8_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _SafeE8( hCtx, "E8.encode.alnum",     {|| _E8_Alnum( hCtx )     } )
      _SafeE8( hCtx, "E8.encode.reserved",  {|| _E8_Reserved( hCtx )  } )
      _SafeE8( hCtx, "E8.encode.unreserved",{|| _E8_Unreserved( hCtx )} )
      _SafeE8( hCtx, "E8.encode.utf8",      {|| _E8_Utf8( hCtx )      } )
      _SafeE8( hCtx, "E8.encode.empty",     {|| _E8_Empty( hCtx )     } )
      _SafeE8( hCtx, "E8.uroute.injection", {|| _E8_UrouteInject( hCtx ) } )
   FINALLY
      HIX_MetricsClose()
   END

RETURN hCtx


STATIC PROCEDURE _SafeE8( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


// ============================================================
// _E8_Alnum — ASCII alfanumerico se preserva tal cual
// ============================================================
STATIC PROCEDURE _E8_Alnum( hCtx )

   LOCAL cEnc := HIX_UrlEncode( "Hello123" )

   HixTU_Check( hCtx, cEnc == "Hello123", ;
      "E8: alnum se preserva", "Hello123", cEnc )

RETURN


// ============================================================
// _E8_Reserved — caracteres reservados se %XX-encodean
// ============================================================
STATIC PROCEDURE _E8_Reserved( hCtx )

   HixTU_Check( hCtx, HIX_UrlEncode( "a/b" ) == "a%2Fb", ;
      "E8: '/' -> %2F", "a%2Fb", HIX_UrlEncode( "a/b" ) )

   HixTU_Check( hCtx, HIX_UrlEncode( "a?b" ) == "a%3Fb", ;
      "E8: '?' -> %3F", "a%3Fb", HIX_UrlEncode( "a?b" ) )

   HixTU_Check( hCtx, HIX_UrlEncode( "a#b" ) == "a%23b", ;
      "E8: '#' -> %23", "a%23b", HIX_UrlEncode( "a#b" ) )

   HixTU_Check( hCtx, HIX_UrlEncode( "a b" ) == "a%20b", ;
      "E8: ' ' -> %20", "a%20b", HIX_UrlEncode( "a b" ) )

   HixTU_Check( hCtx, HIX_UrlEncode( "a%b" ) == "a%25b", ;
      "E8: '%' -> %25", "a%25b", HIX_UrlEncode( "a%b" ) )

RETURN


// ============================================================
// _E8_Unreserved — -, _, ., ~ se preservan
// ============================================================
STATIC PROCEDURE _E8_Unreserved( hCtx )

   LOCAL cEnc := HIX_UrlEncode( "-_.~" )

   HixTU_Check( hCtx, cEnc == "-_.~", ;
      "E8: unreserved RFC3986 se preserva", "-_.~", cEnc )

RETURN


// ============================================================
// _E8_Utf8 — bytes multibyte se encodean byte a byte
// ============================================================
STATIC PROCEDURE _E8_Utf8( hCtx )

   // "ñ" en UTF-8 = 0xC3 0xB1
   LOCAL cEnc := HIX_UrlEncode( Chr( 0xC3 ) + Chr( 0xB1 ) )

   HixTU_Check( hCtx, cEnc == "%C3%B1", ;
      "E8: UTF-8 multibyte byte-a-byte", "%C3%B1", cEnc )

RETURN


// ============================================================
// _E8_Empty — string vacio y NIL devuelven ""
// ============================================================
STATIC PROCEDURE _E8_Empty( hCtx )

   HixTU_Check( hCtx, HIX_UrlEncode( "" ) == "", ;
      "E8: string vacio -> ''", "", HIX_UrlEncode( "" ) )

   HixTU_Check( hCtx, HIX_UrlEncode( NIL ) == "", ;
      "E8: NIL -> ''", "", HIX_UrlEncode( NIL ) )

RETURN


// ============================================================
// _E8_UrouteInject — URoute con param conteniendo "/" NO
//                    inyecta una barra adicional en la URL
// ============================================================
STATIC PROCEDURE _E8_UrouteInject( hCtx )

   LOCAL hSnap, cUrl

   HIX_RoutesLoad()
   hSnap := HIX_RoutesSnapshot()

   TRY

      HIX_RouteAdd( "e8.user", "/users/:id", {|| NIL }, "GET" )

      cUrl := URoute( "e8.user", "ana/bob" )

      HixTU_Check( hCtx, cUrl == "/users/ana%2Fbob", ;
         "E8: URoute encodea '/' en param", "/users/ana%2Fbob", cUrl )

      cUrl := URoute( "e8.user", "a b" )
      HixTU_Check( hCtx, cUrl == "/users/a%20b", ;
         "E8: URoute encodea ' ' en param", "/users/a%20b", cUrl )

      cUrl := URoute( "e8.user", 42 )
      HixTU_Check( hCtx, cUrl == "/users/42", ;
         "E8: URoute preserva numeros", "/users/42", cUrl )

   FINALLY
      HIX_RoutesRestore( hSnap )
   END

RETURN
