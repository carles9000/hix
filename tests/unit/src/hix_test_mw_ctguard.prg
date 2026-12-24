/*-----------------------------------------------------------
  File ......: hix_test_mw_ctguard.prg
  Author.....: Charly 9000
  Created....: 2026-12-13
  Description: Unit test for HIX_MwContentTypeGuard — exige
               Content-Type en metodos con cuerpo.

               Invariantes:
                 1) Default allow-list = { "application/json" }.
                 2) GET / DELETE / OPTIONS / HEAD: pass-through
                    aunque falte Content-Type.
                 3) POST con application/json aceptado.
                 4) POST con text/plain → 415.
                 5) Content-Type con ";charset=utf-8" se normaliza.
                 6) Empty body + sin header: rechaza por defecto,
                    acepta si lAllowEmpty.
                 7) Factory con lista custom funciona per-ruta.

  Usage      : ./app.exe --cli MW/CtGuard
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_const.ch"


FUNCTION HIX_TestMwCtGuard_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   TRY
      _SafeCT( hCtx, "default_cfg",       {|| _CT_DefaultCfg( hCtx )     } )
      _SafeCT( hCtx, "get_passthrough",   {|| _CT_GetPass( hCtx )        } )
      _SafeCT( hCtx, "post_json_ok",      {|| _CT_PostJsonOk( hCtx )     } )
      _SafeCT( hCtx, "post_text_reject",  {|| _CT_PostTextReject( hCtx ) } )
      _SafeCT( hCtx, "ct_with_charset",   {|| _CT_WithCharset( hCtx )    } )
      _SafeCT( hCtx, "empty_body",        {|| _CT_EmptyBody( hCtx )      } )
      _SafeCT( hCtx, "factory_form",      {|| _CT_FactoryForm( hCtx )    } )
   FINALLY
      HIX_MwContentTypeGuardSetup( { "application/json" }, .F. )
   END

RETURN hCtx


STATIC PROCEDURE _SafeCT( hCtx, cTag, bTest )

   LOCAL oError, cDetail

   TRY
      Eval( bTest )
   CATCH oError
      cDetail := oError:description
      HixTU_Check( hCtx, .F., cTag + " threw: " + cDetail, "no throw", cDetail )
   END

RETURN


STATIC FUNCTION _MkCtx( cMethod, cCt, nLen )

   LOCAL oReq := TMockRequest():New( "/api/items", cMethod )

   IF cCt != NIL
      oReq:hHeaders[ "content-type" ] := cCt
   ENDIF

   IF nLen != NIL
      oReq:hHeaders[ "content-length" ] := hb_NToS( nLen )
   ENDIF

RETURN THixContext():New( oReq )


STATIC PROCEDURE _CT_DefaultCfg( hCtx )

   LOCAL hCfg

   HIX_MwContentTypeGuardSetup( NIL, .F. )
   hCfg := HIX_MwContentTypeGuardConfig()

   HixTU_Check( hCtx, Len( hCfg[ "allowed" ] ) == 1, ;
      "CT: default 1 entrada", "1", hb_NToS( Len( hCfg[ "allowed" ] ) ) )
   HixTU_Check( hCtx, hCfg[ "allowed" ][ 1 ] == "application/json", ;
      "CT: default = application/json", "application/json", hCfg[ "allowed" ][ 1 ] )
   HixTU_Check( hCtx, ! hCfg[ "allow_empty" ], ;
      "CT: allow_empty default .F.", ".F.", hb_CStr( hCfg[ "allow_empty" ] ) )

RETURN


STATIC PROCEDURE _CT_GetPass( hCtx )

   LOCAL oCtx, lOk

   HIX_MwContentTypeGuardSetup( { "application/json" }, .F. )
   oCtx := _MkCtx( "GET", NIL, NIL )
   lOk  := HIX_MwContentTypeGuard( oCtx )

   HixTU_Check( hCtx, lOk, "CT: GET sin CT → pass-through", ".T.", hb_CStr( lOk ) )
   HixTU_Check( hCtx, ! oCtx:lHandled, "CT: GET lHandled .F.", ".F.", hb_CStr( oCtx:lHandled ) )

RETURN


STATIC PROCEDURE _CT_PostJsonOk( hCtx )

   LOCAL oCtx, lOk

   HIX_MwContentTypeGuardSetup( { "application/json" }, .F. )
   oCtx := _MkCtx( "POST", "application/json", 25 )
   lOk  := HIX_MwContentTypeGuard( oCtx )

   HixTU_Check( hCtx, lOk, "CT: POST application/json .T.", ".T.", hb_CStr( lOk ) )

RETURN


STATIC PROCEDURE _CT_PostTextReject( hCtx )

   LOCAL oCtx, lOk

   HIX_MwContentTypeGuardSetup( { "application/json" }, .F. )
   oCtx := _MkCtx( "POST", "text/plain", 10 )
   lOk  := HIX_MwContentTypeGuard( oCtx )

   HixTU_Check( hCtx, ! lOk, "CT: POST text/plain rechazado", ".F.", hb_CStr( lOk ) )
   HixTU_Check( hCtx, oCtx:oReq:nStatus == 415, "CT: status 415", "415", hb_NToS( oCtx:oReq:nStatus ) )
   HixTU_Check( hCtx, oCtx:lHandled, "CT: lHandled .T.", ".T.", hb_CStr( oCtx:lHandled ) )

RETURN


STATIC PROCEDURE _CT_WithCharset( hCtx )

   LOCAL oCtx, lOk

   HIX_MwContentTypeGuardSetup( { "application/json" }, .F. )
   oCtx := _MkCtx( "PUT", "application/json; charset=UTF-8", 12 )
   lOk  := HIX_MwContentTypeGuard( oCtx )

   HixTU_Check( hCtx, lOk, "CT: ';charset=utf-8' normalizado", ".T.", hb_CStr( lOk ) )

RETURN


STATIC PROCEDURE _CT_EmptyBody( hCtx )

   LOCAL oCtx, lOk

   HIX_MwContentTypeGuardSetup( { "application/json" }, .F. )
   oCtx := _MkCtx( "POST", NIL, 0 )
   lOk  := HIX_MwContentTypeGuard( oCtx )

   HixTU_Check( hCtx, ! lOk, "CT: empty body sin CT rechaza por defecto", ".F.", hb_CStr( lOk ) )

   HIX_MwContentTypeGuardSetup( { "application/json" }, .T. )
   oCtx := _MkCtx( "POST", NIL, 0 )
   lOk  := HIX_MwContentTypeGuard( oCtx )

   HixTU_Check( hCtx, lOk, "CT: empty body + allow_empty → .T.", ".T.", hb_CStr( lOk ) )

RETURN


STATIC PROCEDURE _CT_FactoryForm( hCtx )

   LOCAL oCtx, bMw, lOk

   HIX_MwContentTypeGuardSetup( { "application/json" }, .F. )
   bMw := HIX_MwContentTypeGuardFactory( { "application/x-www-form-urlencoded" }, .F. )

   oCtx := _MkCtx( "POST", "application/x-www-form-urlencoded", 20 )
   lOk  := Eval( bMw, oCtx )
   HixTU_Check( hCtx, lOk, "CT: factory acepta form", ".T.", hb_CStr( lOk ) )

   oCtx := _MkCtx( "POST", "application/json", 20 )
   lOk  := Eval( bMw, oCtx )
   HixTU_Check( hCtx, ! lOk, "CT: factory rechaza json cuando no listado", ".F.", hb_CStr( lOk ) )

   HixTU_Check( hCtx, HIX_MwContentTypeGuardConfig()[ "allowed" ][ 1 ] == "application/json", ;
      "CT: factory no pisa global", "application/json", ;
      HIX_MwContentTypeGuardConfig()[ "allowed" ][ 1 ] )

RETURN
