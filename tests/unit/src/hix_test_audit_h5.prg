/*-----------------------------------------------------------
  File ......: hix_test_audit_h5.prg
  Author.....: Charly 9000
  Created....: 2026-11-27
  Description: Regression test for audit finding H5 — CSRF with
               lapsus=0 skipped expiration, and HIX_CsrfBound
               returned .T. when no session was active (letting
               a stateless-forged token pass on routes that
               should run under a session).

               Fix (v2.5.10):
                 - Default TTL of HIX_MwCsrfSetup raised 0 -> 3600s.
                   Explicit nLapsus=0 still disables expiry.
                 - New opt-in flag strict_bind: when .T., HIX_CsrfBound
                   fails closed if no session is active.
                 - HIX_MwCsrfSetup gains 6th param lStrictBind.
                 - HIX_MwCsrfConfig() exposes lapsus + strict_bind.
                 - MW_WEB_ADMIN group now includes HIX_MwCsrf.
  Usage      : ./app.exe --cli Audit/H05
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"

FUNCTION HIX_TestAuditH5_Run()
   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL cOldCsrfKey

   HIX_MetricsInit()

   cOldCsrfKey := HIX_KeyGet( "csrf", "" )
   HIX_KeySet( "csrf", "h5_csrf_secret_key_padded_to_32b" )

   TRY
      _TestDefaultLapsusIs3600(      hCtx )
      _TestConfigExposesStrictBind(  hCtx )
      _TestBoundNoSessionDefaultTrue( hCtx )
      _TestBoundNoSessionStrictFalse( hCtx )
      _TestSetupTogglesStrictBind(   hCtx )
      _TestAdminGroupIncludesCsrf(   hCtx )
   FINALLY
      HIX_KeySet( "csrf", cOldCsrfKey )
      HIX_CsrfSetStrictBind( .F. )
      HIX_MwCsrfSetup( NIL, NIL, NIL, NIL, 3600 )
      HIX_SetContext( NIL )
      HIX_SetRequest( NIL )
   END

   HIX_MetricsClose()

RETURN hCtx

// ============================================================
// 1. Default TTL is 3600s (was 0 = no expiry before H5).
// ============================================================
STATIC PROCEDURE _TestDefaultLapsusIs3600( hCtx )
   LOCAL hCfg := HIX_MwCsrfConfig()

   HixTU_Check( hCtx, hCfg[ "lapsus" ] == 3600, ;
      "H5.1 default lapsus = 3600 (antes era 0 = sin expiracion)", ;
      "3600", hb_NToS( hCfg[ "lapsus" ] ) )
RETURN

// ============================================================
// 2. HIX_MwCsrfConfig exposes strict_bind flag (default .F.).
// ============================================================
STATIC PROCEDURE _TestConfigExposesStrictBind( hCtx )
   LOCAL hCfg := HIX_MwCsrfConfig()

   HixTU_Check( hCtx, hb_HHasKey( hCfg, "strict_bind" ), ;
      "H5.2 HIX_MwCsrfConfig expone strict_bind", ".T.", ;
      iif( hb_HHasKey( hCfg, "strict_bind" ), ".T.", ".F." ) )

   HixTU_Check( hCtx, hCfg[ "strict_bind" ] == .F., ;
      "H5.2b strict_bind default .F. (backward compat)", ".F.", ;
      hb_ValToExp( hCfg[ "strict_bind" ] ) )
RETURN

// ============================================================
// 3. Default (strict=.F.): token validates without a session.
//    Historical behavior that public forms rely on.
// ============================================================
STATIC PROCEDURE _TestBoundNoSessionDefaultTrue( hCtx )
   LOCAL cToken

   HIX_CsrfSetStrictBind( .F. )
   HIX_SetContext( NIL )
   HIX_SetRequest( NIL )

   cToken := HIX_CsrfMakeToken( "anon-form-nonce" )

   HixTU_Check( hCtx, HIX_CsrfBound( cToken ) == .T., ;
      "H5.3 sin sesion + strict=.F. -> HIX_CsrfBound .T. (stateless OK)", ;
      ".T.", hb_ValToExp( HIX_CsrfBound( cToken ) ) )
RETURN

// ============================================================
// 4. Strict mode: same token without session -> fail closed.
// ============================================================
STATIC PROCEDURE _TestBoundNoSessionStrictFalse( hCtx )
   LOCAL cToken, lBound

   HIX_CsrfSetStrictBind( .T. )
   HIX_SetContext( NIL )
   HIX_SetRequest( NIL )

   cToken := HIX_CsrfMakeToken( "anon-form-nonce" )
   lBound := HIX_CsrfBound( cToken )

   HIX_CsrfSetStrictBind( .F. )

   HixTU_Check( hCtx, lBound == .F., ;
      "H5.4 sin sesion + strict=.T. -> HIX_CsrfBound .F. (fail closed)", ;
      ".F.", hb_ValToExp( lBound ) )
RETURN

// ============================================================
// 5. HIX_MwCsrfSetup 6th param wires strict_bind through.
// ============================================================
STATIC PROCEDURE _TestSetupTogglesStrictBind( hCtx )
   LOCAL lPrev := HIX_CsrfStrictBind()
   LOCAL hCfg

   HIX_MwCsrfSetup( NIL, NIL, NIL, NIL, NIL, .T. )
   hCfg := HIX_MwCsrfConfig()

   HixTU_Check( hCtx, hCfg[ "strict_bind" ] == .T., ;
      "H5.5 setup activa strict_bind", ".T.", ;
      hb_ValToExp( hCfg[ "strict_bind" ] ) )

   HIX_MwCsrfSetup( NIL, NIL, NIL, NIL, NIL, .F. )
   hCfg := HIX_MwCsrfConfig()

   HixTU_Check( hCtx, hCfg[ "strict_bind" ] == .F., ;
      "H5.5b setup desactiva strict_bind", ".F.", ;
      hb_ValToExp( hCfg[ "strict_bind" ] ) )

   HIX_CsrfSetStrictBind( lPrev )
RETURN

// ============================================================
// 6. MW_WEB_ADMIN now includes HIX_MwCsrf in the pipeline.
//    Call the group with a maintenance-free mock; UBaseMiddleware
//    exposes its name via each UMiddleware's cName. We short-circuit
//    before Run by inspecting aMw straight after construction. Since
//    the group factory itself builds + runs in one call, we grep the
//    on-disk source file as the stable regression artefact.
// ============================================================
STATIC PROCEDURE _TestAdminGroupIncludesCsrf( hCtx )
   LOCAL cSrc   := hb_MemoRead( hb_DirBase() + hb_ps() + ;
                                ".." + hb_ps() + ".." + hb_ps() + ;
                                "src" + hb_ps() + "mw" + hb_ps() + ;
                                "hix_mw_web_admin.prg" )
   LOCAL lFound := "HIX_MwCsrf" $ cSrc

   HixTU_Check( hCtx, lFound, ;
      "H5.6 pipeline MW_WEB_ADMIN incluye HIX_MwCsrf", ;
      ".T.", hb_ValToExp( lFound ) )
RETURN
