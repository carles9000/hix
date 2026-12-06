/*-----------------------------------------------------------
  File ......: hix_test_audit_a8.prg
  Author.....: Charly 9000
  Created....: 2026-11-25
  Description: Regression test for audit finding A8 — el login
               admin no tenía freno ni token CSRF.

               Antes del fix:
                 - Sin límite de intentos por IP+usuario: fuerza
                   bruta contra el único user admin sin pausa.
                 - Sin token CSRF en el form: un POST cross-site
                   con credenciales obtenidas por phishing seteaba
                   la cookie hix_admin en el navegador víctima.

               Fix:
                 - Rate limit por IP+user con bloqueo temporal
                   (admin.login_max_attempts/window_s/lockout_s).
                 - CSRF: GET /hix-login mintea token en cookie
                   hix_csrf_login + form hidden _csrf. POST lo
                   valida contra cookie + firma HMAC.
  Usage      : ./app.exe --cli Audit/A08
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"
#include "hix_const.ch"

FUNCTION HIX_TestAuditA8_Run()
   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL oCfgSave, cCsrfSave

   HIX_LoadConfig()
   oCfgSave  := hb_HClone( HIX_GetConfig() )
   cCsrfSave := HIX_KeyGet( "csrf", "" )

   // Aseguramos clave CSRF; sin ella HIX_TokenMake sigue firmando pero
   // con secret "". Un valor fijo nos deja ver el token en dos requests.
   HIX_KeySet( "csrf", "test-csrf-key-a8" )

   HIX_MetricsInit()

   TRY

      _SetupAdmin( "charly", "correcto-7XYZ" )
      HIX_AdminLoginAttemptsResetForTest()
      HIX_AdminLoginSetLimitsForTest( 3, 300, 900 )

      _TestFormIncludesCsrfAndCookie(    hCtx )
      _TestPostWithoutCsrfRejected(      hCtx )
      _TestPostWithInvalidCsrfRejected(  hCtx )
      _TestWrongPasswordRecordsAttempt(  hCtx )
      _TestLockoutAfterMaxAttempts(      hCtx )
      _TestSuccessfulLoginResetsCounter( hCtx )
      _TestLockoutIsPerIp(               hCtx )

   FINALLY

      HIX_AdminLoginAttemptsResetForTest()
      HIX_AdminLoginSetLimitsForTest( 5, 300, 900 )   // defaults
      HIX_KeySet( "csrf", cCsrfSave )
      HIX_SetConfig( oCfgSave )
      HIX_SaveConfig()

   END

   HIX_MetricsClose()

RETURN hCtx

// ============================================================
// 1. GET /hix-login emite _csrf hidden + Set-Cookie hix_csrf_login
// ============================================================
STATIC PROCEDURE _TestFormIncludesCsrfAndCookie( hCtx )
   LOCAL oMock, cBody, cCookieToken

   oMock := TMockReq():New( "GET", "/hix-login", "" )
   HIX_AdminLoginGet( oMock )

   cBody := oMock:cBodyResp

   HixTU_Check( hCtx, "name='_csrf'" $ cBody, ;
      "A8: form incluye hidden _csrf", "sí", ;
      iif( "name='_csrf'" $ cBody, "sí", "NO" ) )

   cCookieToken := _ExtractSetCookie( oMock, "hix_csrf_login" )

   HixTU_Check( hCtx, ! Empty( cCookieToken ), ;
      "A8: Set-Cookie hix_csrf_login presente", "no vacío", ;
      iif( Empty( cCookieToken ), "vacío", "ok" ) )

RETURN

// ============================================================
// 2. POST sin _csrf → 403
// ============================================================
STATIC PROCEDURE _TestPostWithoutCsrfRejected( hCtx )
   LOCAL oMock

   oMock := _MkLoginPost( "charly", "correcto-7XYZ", "", "" )
   HIX_AdminLoginPost( oMock )

   HixTU_Check( hCtx, oMock:nStatus == 403, ;
      "A8: POST sin _csrf → 403", "403", hb_NToS( oMock:nStatus ) )

   HixTU_Check( hCtx, Empty( _ExtractSetCookie( oMock, "hix_admin" ) ), ;
      "A8: POST sin _csrf no setea hix_admin", "vacío", ;
      iif( Empty( _ExtractSetCookie( oMock, "hix_admin" ) ), "vacío", "SETEADA!" ) )

RETURN

// ============================================================
// 3. POST con _csrf inventado (sin cookie) → 403
// ============================================================
STATIC PROCEDURE _TestPostWithInvalidCsrfRejected( hCtx )
   LOCAL oMock

   // Token arbitrario, sin cookie en el request. La firma puede o no
   // cuadrar; falta la cookie pareja, así que _HixAdminLoginCsrfCheck
   // rechaza en el constant-eq cookie vs post.
   oMock := _MkLoginPost( "charly", "correcto-7XYZ", "ZmFrZQ==.deadbeef", "" )
   HIX_AdminLoginPost( oMock )

   HixTU_Check( hCtx, oMock:nStatus == 403, ;
      "A8: POST con _csrf sin cookie → 403", "403", hb_NToS( oMock:nStatus ) )

RETURN

// ============================================================
// 4. POST con CSRF válido pero password incorrecto registra el fallo
// ============================================================
STATIC PROCEDURE _TestWrongPasswordRecordsAttempt( hCtx )
   LOCAL cToken, oMock, hEntry

   HIX_AdminLoginAttemptsResetForTest()
   cToken := _IssueCsrfForTest()

   oMock := _MkLoginPost( "charly", "wrong-pass", cToken, cToken )
   HIX_AdminLoginPost( oMock )

   HixTU_Check( hCtx, oMock:nStatus == 401, ;
      "A8: password incorrecto → 401", "401", hb_NToS( oMock:nStatus ) )

   hEntry := HIX_AdminLoginGetAttemptsForTest( "127.0.0.1|charly" )

   HixTU_Check( hCtx, HB_ISHASH( hEntry ) .AND. hb_HGetDef( hEntry, "count", 0 ) == 1, ;
      "A8: contador de fallos pasa a 1", "1", ;
      hb_NToS( iif( HB_ISHASH( hEntry ), hb_HGetDef( hEntry, "count", 0 ), 0 ) ) )

RETURN

// ============================================================
// 5. Tras max_attempts fallos → 429 incluso con password correcto
// ============================================================
STATIC PROCEDURE _TestLockoutAfterMaxAttempts( hCtx )
   LOCAL cToken, oMock, i, hEntry

   HIX_AdminLoginAttemptsResetForTest()
   HIX_AdminLoginSetLimitsForTest( 3, 300, 900 )

   FOR i := 1 TO 3
      cToken := _IssueCsrfForTest()
      oMock  := _MkLoginPost( "charly", "wrong-pass", cToken, cToken )
      HIX_AdminLoginPost( oMock )
   NEXT

   hEntry := HIX_AdminLoginGetAttemptsForTest( "127.0.0.1|charly" )

   HixTU_Check( hCtx, HB_ISHASH( hEntry ) .AND. hb_HGetDef( hEntry, "locked_until", 0 ) > 0, ;
      "A8: tras 3 fallos locked_until > 0", ">0", ;
      hb_NToS( iif( HB_ISHASH( hEntry ), hb_HGetDef( hEntry, "locked_until", 0 ), 0 ) ) )

   // Ahora el password correcto también debe rebotar con 429.
   cToken := _IssueCsrfForTest()
   oMock  := _MkLoginPost( "charly", "correcto-7XYZ", cToken, cToken )
   HIX_AdminLoginPost( oMock )

   HixTU_Check( hCtx, oMock:nStatus == 429, ;
      "A8: password correcto durante lock → 429", "429", hb_NToS( oMock:nStatus ) )

   HixTU_Check( hCtx, Empty( _ExtractSetCookie( oMock, "hix_admin" ) ), ;
      "A8: durante lock no se emite hix_admin", "vacío", ;
      iif( Empty( _ExtractSetCookie( oMock, "hix_admin" ) ), "vacío", "SETEADA!" ) )

RETURN

// ============================================================
// 6. Login correcto resetea el contador (desde un IP sin lock)
// ============================================================
STATIC PROCEDURE _TestSuccessfulLoginResetsCounter( hCtx )
   LOCAL cToken, oMock, hEntry

   HIX_AdminLoginAttemptsResetForTest()

   // Un fallo primero.
   cToken := _IssueCsrfForTest()
   oMock  := _MkLoginPost( "charly", "wrong-pass", cToken, cToken )
   HIX_AdminLoginPost( oMock )

   hEntry := HIX_AdminLoginGetAttemptsForTest( "127.0.0.1|charly" )
   HixTU_Check( hCtx, HB_ISHASH( hEntry ) .AND. hb_HGetDef( hEntry, "count", 0 ) == 1, ;
      "A8: contador queda en 1 tras un fallo", "1", ;
      hb_NToS( iif( HB_ISHASH( hEntry ), hb_HGetDef( hEntry, "count", 0 ), 0 ) ) )

   // Ahora el password correcto → 302 (redirect) y contador borrado.
   cToken := _IssueCsrfForTest()
   oMock  := _MkLoginPost( "charly", "correcto-7XYZ", cToken, cToken )
   HIX_AdminLoginPost( oMock )

   HixTU_Check( hCtx, oMock:nStatus == 302, ;
      "A8: login OK → 302", "302", hb_NToS( oMock:nStatus ) )

   HixTU_Check( hCtx, ! Empty( _ExtractSetCookie( oMock, "hix_admin" ) ), ;
      "A8: login OK emite hix_admin", "no vacío", ;
      iif( Empty( _ExtractSetCookie( oMock, "hix_admin" ) ), "vacío", "ok" ) )

   hEntry := HIX_AdminLoginGetAttemptsForTest( "127.0.0.1|charly" )
   HixTU_Check( hCtx, hEntry == NIL, ;
      "A8: login OK resetea el contador", "NIL", ;
      iif( hEntry == NIL, "NIL", "aún vive" ) )

RETURN

// ============================================================
// 7. El lock es por IP: otra IP puede seguir intentando
// ============================================================
STATIC PROCEDURE _TestLockoutIsPerIp( hCtx )
   LOCAL cToken, oMock, i, hEntryIp1, hEntryIp2

   HIX_AdminLoginAttemptsResetForTest()
   HIX_AdminLoginSetLimitsForTest( 3, 300, 900 )

   // 3 fallos desde 127.0.0.1
   FOR i := 1 TO 3
      cToken := _IssueCsrfForTest( "127.0.0.1" )
      oMock  := _MkLoginPost( "charly", "wrong-pass", cToken, cToken, "127.0.0.1" )
      HIX_AdminLoginPost( oMock )
   NEXT

   hEntryIp1 := HIX_AdminLoginGetAttemptsForTest( "127.0.0.1|charly" )
   HixTU_Check( hCtx, HB_ISHASH( hEntryIp1 ) .AND. hb_HGetDef( hEntryIp1, "locked_until", 0 ) > 0, ;
      "A8: 127.0.0.1 queda locked", "locked", ;
      iif( HB_ISHASH( hEntryIp1 ) .AND. hb_HGetDef( hEntryIp1, "locked_until", 0 ) > 0, ;
           "locked", "no locked" ) )

   // Desde 10.0.0.9 el contador está en 0 y un fallo registra 1 (sin lock).
   cToken := _IssueCsrfForTest( "10.0.0.9" )
   oMock  := _MkLoginPost( "charly", "wrong-pass", cToken, cToken, "10.0.0.9" )
   HIX_AdminLoginPost( oMock )

   HixTU_Check( hCtx, oMock:nStatus == 401, ;
      "A8: IP distinta: primer fallo → 401 (no 429)", "401", hb_NToS( oMock:nStatus ) )

   hEntryIp2 := HIX_AdminLoginGetAttemptsForTest( "10.0.0.9|charly" )
   HixTU_Check( hCtx, HB_ISHASH( hEntryIp2 ) .AND. hb_HGetDef( hEntryIp2, "count", 0 ) == 1, ;
      "A8: IP distinta: contador = 1", "1", ;
      hb_NToS( iif( HB_ISHASH( hEntryIp2 ), hb_HGetDef( hEntryIp2, "count", 0 ), 0 ) ) )

RETURN

// ============================================================
// Helpers
// ============================================================

// Hace un GET al endpoint para que _HixAdminLoginCsrfIssue monte la
// cookie y devuelve el token (que es cookie = form value).
STATIC FUNCTION _IssueCsrfForTest( cIp )
   LOCAL oMock
   hb_default( @cIp, "127.0.0.1" )
   oMock := TMockReq():New( "GET", "/hix-login", "" )
   oMock:cIP := cIp
   HIX_AdminLoginGet( oMock )
RETURN _ExtractSetCookie( oMock, "hix_csrf_login" )

STATIC FUNCTION _MkLoginPost( cUser, cPass, cCsrfForm, cCsrfCookie, cIp )
   LOCAL oMock

   hb_default( @cIp, "127.0.0.1" )

   oMock := TMockReq():New( "POST", "/hix-login", "" )
   oMock:cIP  := cIp
   oMock:cBody := "user=" + cUser + "&password=" + cPass + "&_csrf=" + cCsrfForm + "&next=/"
   oMock:hHeaders[ "content-type" ] := "application/x-www-form-urlencoded"
   IF ! Empty( cCsrfCookie )
      oMock:hHeaders[ "cookie" ] := "hix_csrf_login=" + cCsrfCookie
   ENDIF
RETURN oMock

// Lee el value de Set-Cookie <cName> emitido por el handler.
STATIC FUNCTION _ExtractSetCookie( oMock, cName )
   LOCAL xRaw, cLine, aLines, cLow := Lower( cName )
   LOCAL cVal := "", cPrefix, nEnd

   IF ! hb_HHasKey( oMock:hExtraHeaders, "Set-Cookie" )
      RETURN ""
   ENDIF

   xRaw := oMock:hExtraHeaders[ "Set-Cookie" ]

   IF ValType( xRaw ) == "A"
      aLines := xRaw
   ELSE
      aLines := { xRaw }
   ENDIF

   cPrefix := cLow + "="

   FOR EACH cLine IN aLines
      IF Left( Lower( cLine ), Len( cPrefix ) ) == cPrefix
         cVal := SubStr( cLine, Len( cPrefix ) + 1 )
         nEnd := At( ";", cVal )
         IF nEnd > 0 ; cVal := Left( cVal, nEnd - 1 ) ; ENDIF
         EXIT
      ENDIF
   NEXT

RETURN AllTrim( cVal )

STATIC PROCEDURE _SetupAdmin( cUser, cPass )
   LOCAL hCfg, aKeys := { "password", "passhash", "passalg", "passiter", "salt" }
   LOCAL cKey, oMock

   hCfg := HIX_GetConfig()
   IF ! hb_HHasKey( hCfg, "admin" ) ; hCfg[ "admin" ] := { => } ; ENDIF
   hCfg[ "admin" ][ "user"   ] := ""
   hCfg[ "admin" ][ "secret" ] := ""
   FOR EACH cKey IN aKeys
      IF hb_HHasKey( hCfg[ "admin" ], cKey ) ; hb_HDel( hCfg[ "admin" ], cKey ) ; ENDIF
   NEXT
   HIX_SaveConfig()

   oMock := TMockReq():New( "POST", "/hix-setup-api", "" )
   oMock:cBody := '{"user":"' + cUser + '","password":"' + cPass + '"}'
   oMock:hHeaders[ "content-type" ] := "application/json"
   HIX_AdminSetupApi( oMock )
RETURN
