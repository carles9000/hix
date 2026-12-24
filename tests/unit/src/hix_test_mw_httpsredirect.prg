/*-----------------------------------------------------------
  File ......: hix_test_mw_httpsredirect.prg
  Author.....: Charly 9000
  Created....: 2026-12-13
  Description: Unit test for HIX_MwHttpsRedirect — forzar
               TLS con 301/308 cuando llega HTTP plano.

               Invariantes:
                 1) Default status 301.
                 2) oReq:IsHttps() == .T. → pass-through (.T.).
                 3) HTTP plano con Host header → 301 + Location.
                 4) Setup acepta 301/302/307/308; rechaza otros.
                 5) Sin Host → 400 missing_host.
                 6) Factory respeta nStatus (308) sin pisar global.

  Usage      : ./app.exe --cli MW/HttpsRedirect
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_const.ch"


FUNCTION HIX_TestMwHttpsRedirect_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   TRY
      _SafeHR( hCtx, "default_status",  {|| _HR_DefaultStatus( hCtx )  } )
      _SafeHR( hCtx, "already_https",   {|| _HR_AlreadyHttps( hCtx )   } )
      _SafeHR( hCtx, "plain_redirect",  {|| _HR_PlainRedirect( hCtx )  } )
      _SafeHR( hCtx, "setup_filters",   {|| _HR_SetupFilters( hCtx )   } )
      _SafeHR( hCtx, "missing_host",    {|| _HR_MissingHost( hCtx )    } )
      _SafeHR( hCtx, "factory_308",     {|| _HR_Factory308( hCtx )     } )
   FINALLY
      HIX_MwHttpsRedirectSetup( 301 )
   END

RETURN hCtx


STATIC PROCEDURE _SafeHR( hCtx, cTag, bTest )

   LOCAL oError, cDetail

   TRY
      Eval( bTest )
   CATCH oError
      cDetail := oError:description
      HixTU_Check( hCtx, .F., cTag + " threw: " + cDetail, "no throw", cDetail )
   END

RETURN


STATIC FUNCTION _MkCtx( cProtoScheme, cHost, cPath, cQuery )

   LOCAL oReq := TMockRequest():New( iif( cPath == NIL, "/", cPath ), "GET" )

   IF cProtoScheme != NIL ; oReq:cProtoScheme := cProtoScheme ; ENDIF
   IF cHost        != NIL ; oReq:hHeaders[ "host" ] := cHost  ; ENDIF
   IF cQuery       != NIL ; oReq:cQuery := cQuery              ; ENDIF

RETURN THixContext():New( oReq )


STATIC PROCEDURE _HR_DefaultStatus( hCtx )

   LOCAL hCfg

   HIX_MwHttpsRedirectSetup( 301 )
   hCfg := HIX_MwHttpsRedirectConfig()

   HixTU_Check( hCtx, hCfg[ "status" ] == 301, "HR: default = 301", "301", hb_NToS( hCfg[ "status" ] ) )

RETURN


STATIC PROCEDURE _HR_AlreadyHttps( hCtx )

   LOCAL oCtx, lOk

   HIX_MwHttpsRedirectSetup( 301 )
   oCtx := _MkCtx( "https", "app.example.com", "/dashboard" )
   lOk  := HIX_MwHttpsRedirect( oCtx )

   HixTU_Check( hCtx, lOk, "HR: ya https → pass-through .T.", ".T.", hb_CStr( lOk ) )
   HixTU_Check( hCtx, ! oCtx:lHandled, "HR: lHandled .F.", ".F.", hb_CStr( oCtx:lHandled ) )

RETURN


STATIC PROCEDURE _HR_PlainRedirect( hCtx )

   LOCAL oCtx, lOk

   HIX_MwHttpsRedirectSetup( 301 )
   oCtx := _MkCtx( "", "app.example.com", "/users", "page=2" )
   lOk  := HIX_MwHttpsRedirect( oCtx )

   HixTU_Check( hCtx, ! lOk, "HR: http plano → corta cadena .F.", ".F.", hb_CStr( lOk ) )
   HixTU_Check( hCtx, oCtx:oReq:nStatus == 301, "HR: status 301", "301", hb_NToS( oCtx:oReq:nStatus ) )
   HixTU_Check( hCtx, oCtx:lHandled, "HR: lHandled .T.", ".T.", hb_CStr( oCtx:lHandled ) )

RETURN


STATIC PROCEDURE _HR_SetupFilters( hCtx )

   LOCAL hCfg

   HIX_MwHttpsRedirectSetup( 308 )
   hCfg := HIX_MwHttpsRedirectConfig()
   HixTU_Check( hCtx, hCfg[ "status" ] == 308, "HR: 308 aceptado", "308", hb_NToS( hCfg[ "status" ] ) )

   HIX_MwHttpsRedirectSetup( 404 )      // valor invalido: ignorar
   hCfg := HIX_MwHttpsRedirectConfig()
   HixTU_Check( hCtx, hCfg[ "status" ] == 308, "HR: 404 invalido no pisa", "308", hb_NToS( hCfg[ "status" ] ) )

   HIX_MwHttpsRedirectSetup( 301 )      // restore

RETURN


STATIC PROCEDURE _HR_MissingHost( hCtx )

   LOCAL oCtx, lOk

   HIX_MwHttpsRedirectSetup( 301 )
   oCtx := _MkCtx( "", "", "/page" )
   lOk  := HIX_MwHttpsRedirect( oCtx )

   HixTU_Check( hCtx, ! lOk, "HR: sin host corta cadena", ".F.", hb_CStr( lOk ) )
   HixTU_Check( hCtx, oCtx:oReq:nStatus == 400, "HR: missing_host → 400", "400", hb_NToS( oCtx:oReq:nStatus ) )

RETURN


STATIC PROCEDURE _HR_Factory308( hCtx )

   LOCAL oCtx, bMw, lOk

   HIX_MwHttpsRedirectSetup( 301 )   // global: 301
   bMw  := HIX_MwHttpsRedirectFactory( 308 )
   oCtx := _MkCtx( "", "api.example.com", "/webhook" )
   lOk  := Eval( bMw, oCtx )

   HixTU_Check( hCtx, ! lOk, "HR: factory redirige", ".F.", hb_CStr( lOk ) )
   HixTU_Check( hCtx, oCtx:oReq:nStatus == 308, "HR: factory status 308", "308", hb_NToS( oCtx:oReq:nStatus ) )
   HixTU_Check( hCtx, HIX_MwHttpsRedirectConfig()[ "status" ] == 301, ;
      "HR: factory no pisa global", "301", hb_NToS( HIX_MwHttpsRedirectConfig()[ "status" ] ) )

RETURN
