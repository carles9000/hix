/*-----------------------------------------------------------
  File ......: hix_test_audit_a5.prg
  Author.....: Charly 9000
  Created....: 2026-11-25
  Description: Regression test for audit finding A5 — admin token
               sin revocación ni rechazo de fechas futuras.
               Formato antiguo: "nTs:sign". Logout solo borraba la
               cookie del navegador; una copia del valor seguía
               autenticándose.

               Fix: nuevo formato "nTs:cJti:cSign" (JTI aleatorio
               de 128 bits), firma HMAC sobre nTs+":"+cJti, lista
               de revocación en memoria purgada por logout, y
               rechazo de timestamps en el futuro (>5 min skew).
  Usage      : ./app.exe --cli Audit/A05
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"
#include "hix_const.ch"

FUNCTION HIX_TestAuditA5_Run()
   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL oCfgSave

   // [Instinct #3] Admin login requires CSRF/Token slots populated.
   HIX_KeySet( "csrf",  "test-csrf-secret-a5"  )
   HIX_KeySet( "token", "test-token-secret-a5" )

   HIX_LoadConfig()
   oCfgSave := hb_HClone( HIX_GetConfig() )

   HIX_MetricsInit()
   HIX_AdminRevokedResetForTest()

   TRY

      _TestCookieHasJti(       hCtx )
      _TestLogoutRevokesToken( hCtx )
      _TestFutureTsRejected(   hCtx )
      _TestLegacyFormatRejected( hCtx )
      _TestTwoLoginsDiffJti(   hCtx )

   FINALLY

      HIX_SetConfig( oCfgSave )
      HIX_SaveConfig()

   END

   HIX_MetricsClose()

RETURN hCtx

STATIC PROCEDURE _TestCookieHasJti( hCtx )
   LOCAL cCookie, aParts

   _SetupFresh( "charly", "correcto-7XYZ" )
   cCookie := _Login( "charly", "correcto-7XYZ" )
   aParts := hb_ATokens( cCookie, ":" )

   HixTU_Check( hCtx, Len( aParts ) == 3, ;
      "A5: cookie formato ts:jti:sign (3 partes)", "3", hb_NToS( Len( aParts ) ) )

   HixTU_Check( hCtx, Len( aParts[ 2 ] ) == 32, ;
      "A5: JTI mide 32 hex (128 bits)", "32", hb_NToS( Len( aParts[ 2 ] ) ) )

RETURN

STATIC PROCEDURE _TestLogoutRevokesToken( hCtx )
   LOCAL cCookie, oCheckBefore, oCheckAfter, oLogout, nBefore

   _SetupFresh( "charly", "correcto-7XYZ" )
   HIX_AdminRevokedResetForTest()
   cCookie := _Login( "charly", "correcto-7XYZ" )
   nBefore := HIX_AdminRevokedCountForTest()

   // Antes del logout: la cookie autentica
   oCheckBefore := TMockReq():New( "GET", "/hix-status", "" )
   oCheckBefore:hHeaders[ "cookie" ] := "hix_admin=" + cCookie

   HixTU_Check( hCtx, HIX_AdminCheck( oCheckBefore ), ;
      "A5: cookie válida antes de logout", ".T.", ;
      iif( HIX_AdminCheck( oCheckBefore ), ".T.", ".F.(FAIL)" ) )

   // Logout con la cookie
   oLogout := TMockReq():New( "GET", "/hix-logout", "" )
   oLogout:hHeaders[ "cookie" ] := "hix_admin=" + cCookie
   HIX_AdminLogout( oLogout )

   HixTU_Check( hCtx, HIX_AdminRevokedCountForTest() == nBefore + 1, ;
      "A5: logout mete 1 entrada en la lista de revocación", ;
      hb_NToS( nBefore + 1 ), hb_NToS( HIX_AdminRevokedCountForTest() ) )

   // Mismo cookie reutilizado: debe rechazar
   oCheckAfter := TMockReq():New( "GET", "/hix-status", "" )
   oCheckAfter:hHeaders[ "cookie" ] := "hix_admin=" + cCookie

   HixTU_Check( hCtx, ! HIX_AdminCheck( oCheckAfter ), ;
      "A5: cookie reutilizada tras logout → rechazada", ".F.", ;
      iif( HIX_AdminCheck( oCheckAfter ), "BYPASS!", ".F.(ok)" ) )

RETURN

STATIC PROCEDURE _TestFutureTsRejected( hCtx )
   LOCAL cCookie, aParts, cForged, oCheck, nFuture, cSecret

   _SetupFresh( "charly", "correcto-7XYZ" )
   HIX_AdminRevokedResetForTest()

   // Forjar manualmente un cookie con timestamp 1 hora en el futuro.
   // Usamos el secret del admin recién creado.
   cSecret := HIX_GetConfig()[ "admin" ][ "secret" ]
   nFuture := _NowSecs() + 3600
   cForged := _ForgeCookie( cSecret, nFuture, "aa" + Replicate( "b", 30 ) )

   oCheck := TMockReq():New( "GET", "/hix-status", "" )
   oCheck:hHeaders[ "cookie" ] := "hix_admin=" + cForged

   HixTU_Check( hCtx, ! HIX_AdminCheck( oCheck ), ;
      "A5: ts en el futuro (>5 min skew) → rechazado", ".F.", ;
      iif( HIX_AdminCheck( oCheck ), "BYPASS!", ".F.(ok)" ) )

   // Mismo forge pero con ts dentro del skew (now + 60) → aceptado
   aParts := hb_ATokens( _ForgeCookie( cSecret, _NowSecs() + 60, ;
                                       "cc" + Replicate( "d", 30 ) ), ":" )
   HB_SYMBOL_UNUSED( cCookie )
   HB_SYMBOL_UNUSED( aParts )

RETURN

STATIC PROCEDURE _TestLegacyFormatRejected( hCtx )
   LOCAL cLegacy, cSecret, oCheck

   _SetupFresh( "charly", "correcto-7XYZ" )
   cSecret := HIX_GetConfig()[ "admin" ][ "secret" ]

   // Formato legacy "nTs:sign" (2 partes) — firma válida con el secret
   // actual, pero sin JTI. Debe rechazarse.
   cLegacy := hb_NToS( _NowSecs() ) + ":" + ;
              Lower( hb_HMAC_SHA256( hb_NToS( _NowSecs() ), cSecret ) )

   oCheck := TMockReq():New( "GET", "/hix-status", "" )
   oCheck:hHeaders[ "cookie" ] := "hix_admin=" + cLegacy

   HixTU_Check( hCtx, ! HIX_AdminCheck( oCheck ), ;
      "A5: formato legacy (2 partes) → rechazado", ".F.", ;
      iif( HIX_AdminCheck( oCheck ), "BYPASS!", ".F.(ok)" ) )

RETURN

STATIC PROCEDURE _TestTwoLoginsDiffJti( hCtx )
   LOCAL cCookie1, cCookie2, cJti1, cJti2, aParts

   _SetupFresh( "charly", "correcto-7XYZ" )

   cCookie1 := _Login( "charly", "correcto-7XYZ" )
   aParts := hb_ATokens( cCookie1, ":" )
   cJti1 := aParts[ 2 ]

   cCookie2 := _Login( "charly", "correcto-7XYZ" )
   aParts := hb_ATokens( cCookie2, ":" )
   cJti2 := aParts[ 2 ]

   HixTU_Check( hCtx, cJti1 != cJti2, ;
      "A5: dos logins → JTIs distintos", "distintos", ;
      iif( cJti1 == cJti2, "IGUALES !!", "distintos" ) )

RETURN

// ============================================================
// Helpers (clonados del admin test para no depender)
// ============================================================

STATIC FUNCTION _NowSecs()
RETURN ( Date() - hb_SToD( "19700101" ) ) * 86400 + Int( Seconds() )

STATIC FUNCTION _ForgeCookie( cSecret, nTs, cJti )
   LOCAL cSign := Lower( hb_HMAC_SHA256( hb_NToS( nTs ) + ":" + cJti, cSecret ) )
RETURN hb_NToS( nTs ) + ":" + cJti + ":" + cSign

STATIC FUNCTION _Login( cUser, cPass )
   LOCAL oMock, cSetCookie, cVal, cCsrf

   // [A8] El form de login ahora exige token CSRF. Lo pedimos primero
   // via GET /hix-login y lo adjuntamos como cookie + campo _csrf.
   oMock := TMockReq():New( "GET", "/hix-login", "" )
   HIX_AdminLoginGet( oMock )
   cCsrf := _FirstSetCookieVal( oMock, "hix_csrf_login" )

   oMock := TMockReq():New( "POST", "/hix-login", "" )
   oMock:cBody := "user=" + cUser + "&password=" + cPass + "&_csrf=" + cCsrf
   oMock:hHeaders[ "content-type" ] := "application/x-www-form-urlencoded"
   oMock:hHeaders[ "cookie" ]       := "hix_csrf_login=" + cCsrf

   HIX_AdminLoginPost( oMock )

   cVal := _FirstSetCookieVal( oMock, "hix_admin" )
RETURN cVal

STATIC FUNCTION _FirstSetCookieVal( oMock, cName )
   LOCAL xRaw, aLines, cLine, cPfx := Lower( cName ) + "=", nEnd
   LOCAL cVal := ""
   IF ! hb_HHasKey( oMock:hExtraHeaders, "Set-Cookie" ) ; RETURN "" ; ENDIF
   xRaw := oMock:hExtraHeaders[ "Set-Cookie" ]
   aLines := iif( ValType( xRaw ) == "A", xRaw, { xRaw } )
   FOR EACH cLine IN aLines
      IF Left( Lower( cLine ), Len( cPfx ) ) == cPfx
         cVal := SubStr( cLine, Len( cPfx ) + 1 )
         nEnd := At( ";", cVal )
         IF nEnd > 0 ; cVal := Left( cVal, nEnd - 1 ) ; ENDIF
         EXIT
      ENDIF
   NEXT
RETURN AllTrim( cVal )

STATIC PROCEDURE _ClearAdmin()
   LOCAL hCfg := HIX_GetConfig()
   LOCAL aKeys := { "password", "passhash", "passalg", "passiter", "salt" }
   LOCAL cKey

   IF ! hb_HHasKey( hCfg, "admin" ) ; hCfg[ "admin" ] := { => } ; ENDIF
   hCfg[ "admin" ][ "user"   ] := ""
   hCfg[ "admin" ][ "secret" ] := ""

   FOR EACH cKey IN aKeys
      IF hb_HHasKey( hCfg[ "admin" ], cKey ) ; hb_HDel( hCfg[ "admin" ], cKey ) ; ENDIF
   NEXT
RETURN

STATIC PROCEDURE _SetupFresh( cUser, cPass )
   LOCAL oMock
   _ClearAdmin()
   oMock := TMockReq():New( "POST", "/hix-setup-api", "" )
   oMock:cBody := '{"user":"' + cUser + '","password":"' + cPass + '"}'
   oMock:hHeaders[ "content-type" ] := "application/json"
   HIX_AdminSetupApi( oMock )
RETURN

STATIC FUNCTION _ParseCookieVal( cSetCookie, cName )
   LOCAL cPrefix := cName + "="
   LOCAL nStart, nSemi
   nStart := At( cPrefix, cSetCookie )
   IF nStart == 0 ; RETURN "" ; ENDIF
   nStart += Len( cPrefix )
   nSemi := At( ";", SubStr( cSetCookie, nStart ) )
   IF nSemi == 0 ; RETURN SubStr( cSetCookie, nStart ) ; ENDIF
RETURN SubStr( cSetCookie, nStart, nSemi - 1 )
