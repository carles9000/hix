/*-----------------------------------------------------------
  File ......: hix_test_audit_h7.prg
  Author.....: Charly 9000
  Created....: 2026-11-27
  Description: Regression test for audit finding H7 — admin
               password policy débil + camino legacy vivo.

               Antes:
                 - `_HixAdminSetupApply` aceptaba passwords de
                   6 caracteres (demasiado corto para OWASP
                   2026).
                 - `_HixAdminVerifyPassword` probaba siempre el
                   camino legacy HMAC-SHA256 si existía un
                   registro `admin.password` + `admin.secret`.
                   No había forma de prohibirlo aunque el
                   operador ya hubiera migrado a PBKDF2.

               Fix v2.5.18:
                 (1) Nuevo `admin.password_min_length` (default
                     12, hard floor 8). `_HixAdminSetupApply`
                     rechaza passwords más cortas.
                 (2) Nuevo `admin.disable_legacy_login` (default
                     .F.). Con `.T.`, `_HixAdminVerifyPassword`
                     no entra en la rama HMAC-SHA256: la
                     credencial legacy no autentica.
                 (3) `HIX_AdminPasswordMinForTest`,
                     `HIX_AdminSetupApplyForTest`,
                     `HIX_AdminVerifyPasswordForTest` expuestos
                     para regresión.
  Usage      : ./app.exe --cli Audit/H07
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"

FUNCTION HIX_TestAuditH7_Run()
   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL hSave, hCfg

   HIX_LoadConfig()
   HIX_MetricsInit()

   // Snapshot admin section — _HixAdminSetupApply escribe a disco, así que
   // hay que restaurar memoria + disco al final para no contaminar los
   // siguientes tests (A0115 asume admin.user vacío al arrancar).
   hCfg := HIX_GetConfig()
   IF ! HB_ISHASH( hCfg )            ; hCfg := { => } ; ENDIF
   IF ! hb_HHasKey( hCfg, "admin" )  ; hCfg[ "admin" ] := { => } ; ENDIF
   hSave := hb_HClone( hCfg[ "admin" ] )

   TRY
      _SafeRun( hCtx, "H7.setup", {|| _TestDefaultMinIsTwelve(      hCtx ) } )
      _SafeRun( hCtx, "H7.setup", {|| _TestSixCharsRejected(        hCtx ) } )
      _SafeRun( hCtx, "H7.setup", {|| _TestTwelveCharsAccepted(     hCtx ) } )
      _SafeRun( hCtx, "H7.setup", {|| _TestConfigOverrideHonored(   hCtx ) } )
      _SafeRun( hCtx, "H7.setup", {|| _TestHardFloorEight(          hCtx ) } )
      _SafeRun( hCtx, "H7.setup", {|| _TestDisableLegacyBlocks(     hCtx ) } )
      _SafeRun( hCtx, "H7.setup", {|| _TestDisableLegacyPreservesPbkdf2( hCtx ) } )
   FINALLY
      HIX_GetConfig()[ "admin" ] := hb_HClone( hSave )
      HIX_SaveConfig()
   END

   HIX_MetricsClose()

RETURN hCtx

// ============================================================
// _SafeRun — wrapper TRY/CATCH para localizar qué test lanza
// la excepción (bound error, etc.).
// ============================================================
STATIC PROCEDURE _SafeRun( hCtx, cTag, bTest )
   LOCAL oErr
   TRY
      Eval( bTest )
   CATCH oErr
      HixTU_Check( hCtx, .F., ;
         cTag + " exception: " + hb_defaultValue( oErr:description, "?" ) + ;
         " @" + hb_defaultValue( oErr:operation, "?" ), ;
         "sin excepcion", "EXC" )
   END
RETURN

// ============================================================
// 1. Default mínimo = 12 chars (OWASP 2026).
// ============================================================
STATIC PROCEDURE _TestDefaultMinIsTwelve( hCtx )
   LOCAL hCfg := HIX_GetConfig()[ "admin" ]
   LOCAL nMin

   IF hb_HHasKey( hCfg, "password_min_length" )
      hb_HDel( hCfg, "password_min_length" )
   ENDIF

   nMin := HIX_AdminPasswordMinForTest()

   HixTU_Check( hCtx, nMin == 12, ;
      "H7.1 password_min_length default = 12", ;
      "12", hb_NToS( nMin ) )
RETURN

// ============================================================
// 2. 6 chars → "password_short" (antes aceptaba).
// ============================================================
STATIC PROCEDURE _TestSixCharsRejected( hCtx )
   LOCAL hCfg := HIX_GetConfig()[ "admin" ]
   LOCAL cErr

   // Reset admin state para que _HixAdminHasCredentials() = .F.
   hCfg[ "user" ]     := ""
   hCfg[ "passhash" ] := ""
   hCfg[ "password" ] := ""
   hCfg[ "password_min_length" ] := 12

   cErr := HIX_AdminSetupApplyForTest( "root", "abc123" )

   HixTU_Check( hCtx, cErr == "password_short", ;
      "H7.2 Setup con 6 chars rechazado (password_short)", ;
      "password_short", cErr )
RETURN

// ============================================================
// 3. 12 chars y password fuerte → OK (vacío).
// ============================================================
STATIC PROCEDURE _TestTwelveCharsAccepted( hCtx )
   LOCAL hCfg := HIX_GetConfig()[ "admin" ]
   LOCAL cErr

   hCfg[ "user" ]     := ""
   hCfg[ "passhash" ] := ""
   hCfg[ "password" ] := ""
   hCfg[ "password_min_length" ] := 12

   cErr := HIX_AdminSetupApplyForTest( "root", "Correct!Horse3" )

   HixTU_Check( hCtx, Empty( cErr ), ;
      "H7.3 Setup con 14 chars aceptado", ;
      "vacio", "'" + cErr + "'" )
RETURN

// ============================================================
// 4. admin.password_min_length configurable.
// ============================================================
STATIC PROCEDURE _TestConfigOverrideHonored( hCtx )
   LOCAL hCfg := HIX_GetConfig()[ "admin" ]
   LOCAL nMin

   hCfg[ "password_min_length" ] := 20
   nMin := HIX_AdminPasswordMinForTest()

   HixTU_Check( hCtx, nMin == 20, ;
      "H7.4 password_min_length override respetado", ;
      "20", hb_NToS( nMin ) )
RETURN

// ============================================================
// 5. Hard floor: configurar < 8 lo eleva a 8.
// ============================================================
STATIC PROCEDURE _TestHardFloorEight( hCtx )
   LOCAL hCfg := HIX_GetConfig()[ "admin" ]
   LOCAL nMin

   hCfg[ "password_min_length" ] := 4
   nMin := HIX_AdminPasswordMinForTest()

   HixTU_Check( hCtx, nMin == 8, ;
      "H7.5 override <8 queda en el floor 8", ;
      "8", hb_NToS( nMin ) )
RETURN

// ============================================================
// 6. disable_legacy_login=.T. rechaza credenciales HMAC
//    aunque existan admin.password y admin.secret.
// ============================================================
STATIC PROCEDURE _TestDisableLegacyBlocks( hCtx )
   LOCAL hCfg := HIX_GetConfig()[ "admin" ]
   LOCAL cSecret := "s3cr3tLegacyKey"
   LOCAL cPass   := "hello-legacy-world"
   LOCAL cHash   := Lower( hb_HMAC_SHA256( cPass, cSecret ) )
   LOCAL lRes

   // Simula registro legacy puro.
   hCfg[ "user" ]     := "admin"
   hCfg[ "secret" ]   := cSecret
   hCfg[ "password" ] := cHash
   hCfg[ "passhash" ] := ""  // no hay PBKDF2
   hCfg[ "disable_legacy_login" ] := .T.

   lRes := HIX_AdminVerifyPasswordForTest( cPass )

   HixTU_Check( hCtx, ! lRes, ;
      "H7.6 disable_legacy_login=.T. rechaza HMAC aunque coincida", ;
      ".F.", hb_ValToStr( lRes ) )
RETURN

// ============================================================
// 7. disable_legacy_login=.T. NO afecta a cuentas migradas
//    (PBKDF2): deben seguir pudiendo autenticarse.
// ============================================================
STATIC PROCEDURE _TestDisableLegacyPreservesPbkdf2( hCtx )
   LOCAL hCfg := HIX_GetConfig()[ "admin" ]
   LOCAL cPass := "modernLongPassphrase#9"
   LOCAL hRec, lRes

   hRec := HIX_PasswordHash( cPass )

   hCfg[ "user" ]     := "admin"
   hCfg[ "passalg" ]  := hRec[ "PASSALG" ]
   hCfg[ "passiter" ] := hRec[ "PASSITER" ]
   hCfg[ "salt" ]     := hRec[ "SALT" ]
   hCfg[ "passhash" ] := hRec[ "PASSHASH" ]
   hCfg[ "password" ] := ""   // sin legacy
   hCfg[ "disable_legacy_login" ] := .T.

   lRes := HIX_AdminVerifyPasswordForTest( cPass )

   HixTU_Check( hCtx, lRes, ;
      "H7.7 disable_legacy_login no afecta a PBKDF2 valido", ;
      ".T.", hb_ValToStr( lRes ) )
RETURN
