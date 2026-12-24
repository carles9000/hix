/*-----------------------------------------------------------
  File ......: hix_test_mw_basicauth.prg
  Author.....: Charly 9000
  Created....: 2026-12-13
  Description: Unit test for HIX_MwBasicAuth — HTTP Basic Auth
               middleware (`Authorization: Basic base64(u:p)`).

               Invariantes:
                 1) Sin header Authorization → 401 + lHandled.
                 2) Header mal formado (no empieza por "Basic ")
                    → 401.
                 3) Credenciales validas → lHandled .F.,
                    hData["basic_user"] poblado.
                 4) Password incorrecto → 401, hData sin usuario.
                 5) Store guarda SHA-256, no plaintext.
                 6) Factory funciona con creds propios sin pisar
                    el store global.

  Usage      : ./app.exe --cli MW/BasicAuth
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_const.ch"


FUNCTION HIX_TestMwBasicAuth_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   TRY
      _SafeBA( hCtx, "no_header",      {|| _BA_NoHeader( hCtx )   } )
      _SafeBA( hCtx, "bad_scheme",     {|| _BA_BadScheme( hCtx )  } )
      _SafeBA( hCtx, "valid_creds",    {|| _BA_Valid( hCtx )      } )
      _SafeBA( hCtx, "wrong_pass",     {|| _BA_WrongPass( hCtx )  } )
      _SafeBA( hCtx, "unknown_user",   {|| _BA_Unknown( hCtx )    } )
      _SafeBA( hCtx, "store_hashed",   {|| _BA_StoreHashed( hCtx )} )
      _SafeBA( hCtx, "factory_scope",  {|| _BA_Factory( hCtx )    } )
   FINALLY
      HIX_MwBasicAuthSetup( { => } )
   END

RETURN hCtx


STATIC PROCEDURE _SafeBA( hCtx, cTag, bTest )

   LOCAL oError, cDetail

   TRY
      Eval( bTest )
   CATCH oError
      cDetail := oError:description
      HixTU_Check( hCtx, .F., cTag + " threw: " + cDetail, "no throw", cDetail )
   END

RETURN


STATIC FUNCTION _MkCtx( cAuthHdr )

   LOCAL oReq := TMockRequest():New( "/admin", "GET" )

   IF cAuthHdr != NIL
      oReq:hHeaders[ "authorization" ] := cAuthHdr
   ENDIF

RETURN THixContext():New( oReq )


STATIC PROCEDURE _BA_NoHeader( hCtx )

   LOCAL oCtx, lOk

   HIX_MwBasicAuthSetup( { "alice" => "secret" }, "HIX" )
   oCtx := _MkCtx( NIL )
   lOk  := HIX_MwBasicAuth( oCtx )

   HixTU_Check( hCtx, ! lOk, "BA: sin header → .F.", ".F.", hb_CStr( lOk ) )
   HixTU_Check( hCtx, oCtx:lHandled, "BA: lHandled = .T.", ".T.", hb_CStr( oCtx:lHandled ) )
   HixTU_Check( hCtx, oCtx:oReq:nStatus == 401, "BA: status 401", "401", hb_NToS( oCtx:oReq:nStatus ) )

RETURN


STATIC PROCEDURE _BA_BadScheme( hCtx )

   LOCAL oCtx, lOk

   HIX_MwBasicAuthSetup( { "alice" => "secret" }, "HIX" )
   oCtx := _MkCtx( "Bearer abc.def.ghi" )
   lOk  := HIX_MwBasicAuth( oCtx )

   HixTU_Check( hCtx, ! lOk, "BA: scheme Bearer rechazado", ".F.", hb_CStr( lOk ) )
   HixTU_Check( hCtx, oCtx:oReq:nStatus == 401, "BA: bad scheme → 401", "401", hb_NToS( oCtx:oReq:nStatus ) )

RETURN


STATIC PROCEDURE _BA_Valid( hCtx )

   LOCAL oCtx, lOk, cHdr

   HIX_MwBasicAuthSetup( { "alice" => "secret" }, "HIX" )
   cHdr := "Basic " + hb_base64Encode( "alice:secret" )
   oCtx := _MkCtx( cHdr )
   lOk  := HIX_MwBasicAuth( oCtx )

   HixTU_Check( hCtx, lOk, "BA: credenciales validas → .T.", ".T.", hb_CStr( lOk ) )
   HixTU_Check( hCtx, ! oCtx:lHandled, "BA: lHandled = .F.", ".F.", hb_CStr( oCtx:lHandled ) )
   HixTU_Check( hCtx, hb_HGetDef( oCtx:hData, "basic_user", "" ) == "alice", ;
      "BA: hData[basic_user] = alice", "alice", hb_HGetDef( oCtx:hData, "basic_user", "" ) )

RETURN


STATIC PROCEDURE _BA_WrongPass( hCtx )

   LOCAL oCtx, lOk, cHdr

   HIX_MwBasicAuthSetup( { "alice" => "secret" }, "HIX" )
   cHdr := "Basic " + hb_base64Encode( "alice:WRONG" )
   oCtx := _MkCtx( cHdr )
   lOk  := HIX_MwBasicAuth( oCtx )

   HixTU_Check( hCtx, ! lOk, "BA: pass incorrecto → .F.", ".F.", hb_CStr( lOk ) )
   HixTU_Check( hCtx, oCtx:oReq:nStatus == 401, "BA: wrong pass → 401", "401", hb_NToS( oCtx:oReq:nStatus ) )
   HixTU_Check( hCtx, ! hb_HHasKey( oCtx:hData, "basic_user" ), ;
      "BA: hData sin basic_user tras fallo", ".F.", ;
      iif( hb_HHasKey( oCtx:hData, "basic_user" ), ".T.", ".F." ) )

RETURN


STATIC PROCEDURE _BA_Unknown( hCtx )

   LOCAL oCtx, lOk, cHdr

   HIX_MwBasicAuthSetup( { "alice" => "secret" }, "HIX" )
   cHdr := "Basic " + hb_base64Encode( "eve:anything" )
   oCtx := _MkCtx( cHdr )
   lOk  := HIX_MwBasicAuth( oCtx )

   HixTU_Check( hCtx, ! lOk, "BA: usuario desconocido → .F.", ".F.", hb_CStr( lOk ) )
   HixTU_Check( hCtx, oCtx:oReq:nStatus == 401, "BA: unknown user → 401", "401", hb_NToS( oCtx:oReq:nStatus ) )

RETURN


STATIC PROCEDURE _BA_StoreHashed( hCtx )

   LOCAL hStore, cExpected

   HIX_MwBasicAuthSetup( { "alice" => "secret" }, "HIX" )
   hStore    := HIX_MwBasicAuthStoreForTest()
   cExpected := hb_SHA256( "alice:secret" )

   HixTU_Check( hCtx, Len( hStore ) == 1, "BA: store 1 entrada", "1", hb_NToS( Len( hStore ) ) )
   HixTU_Check( hCtx, hb_HHasKey( hStore, cExpected ), ;
      "BA: store indexa por SHA-256 del par user:pass", ".T.", ;
      iif( hb_HHasKey( hStore, cExpected ), ".T.", ".F." ) )

RETURN


STATIC PROCEDURE _BA_Factory( hCtx )

   LOCAL oCtx, bMw, lOk, cHdr

   HIX_MwBasicAuthSetup( { "alice" => "secret" }, "HIX" )

   bMw  := HIX_MwBasicAuthFactory( { "bob" => "pw" }, "Scoped" )
   cHdr := "Basic " + hb_base64Encode( "bob:pw" )
   oCtx := _MkCtx( cHdr )
   lOk  := Eval( bMw, oCtx )

   HixTU_Check( hCtx, lOk, "BA: factory acepta creds propios", ".T.", hb_CStr( lOk ) )

   // Con el store global "alice" no deberia pasar por factory
   cHdr := "Basic " + hb_base64Encode( "alice:secret" )
   oCtx := _MkCtx( cHdr )
   lOk  := Eval( bMw, oCtx )

   HixTU_Check( hCtx, ! lOk, "BA: factory scope aislado — rechaza alice", ".F.", hb_CStr( lOk ) )

RETURN
