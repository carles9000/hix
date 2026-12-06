/*-----------------------------------------------------------
  File ......: hix_test_audit_a7.prg
  Author.....: Charly 9000
  Created....: 2026-11-25
  Description: Regression test for audit finding A7 — la sesión
               no tenía vida máxima absoluta. Cada guardado renovaba
               la caducidad → una sesión robada vivía para siempre
               mientras siguiera activa. Con lifetime=0, el token
               admin tampoco caducaba nunca.

               Fix:
                 - hix_session: nuevo campo "created" por entrada y
                   STATIC s_nMaxLife (default 86400s). Load/Save/
                   Rotate descartan entradas cuyo (now - created) > max.
                 - hix_admin: _HixAdminVerify fuerza cap 24h cuando
                   lifetime <= 0, en vez de dejarlas inmortales.
  Usage      : ./app.exe --cli Audit/A07
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"
#include "hix_const.ch"

FUNCTION HIX_TestAuditA7_Run()
   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL oCfgSave, nMaxLifeSave

   HIX_LoadConfig()
   oCfgSave := hb_HClone( HIX_GetConfig() )
   nMaxLifeSave := HIX_SessionMaxLifeForTest()

   HIX_MetricsInit()

   TRY

      _TestSessionMemHardExpiry( hCtx )
      _TestSessionSaveKeepsCreated( hCtx )
      _TestRotatePreservesCreated( hCtx )
      _TestAdminZeroLifetimeStillExpires( hCtx )

   FINALLY

      HIX_SessionSetMaxLifeForTest( nMaxLifeSave )
      HIX_SetConfig( oCfgSave )
      HIX_SaveConfig()

   END

   HIX_MetricsClose()

RETURN hCtx

// ============================================================
// 1. Sesión en memoria: tras hard expiry, el siguiente request
//    descarta el SID aunque el idle TTL todavía diese margen.
// ============================================================
STATIC PROCEDURE _TestSessionMemHardExpiry( hCtx )
   LOCAL oCtx1, oCtx2, cSidOriginal, nNow, hEntry

   HIX_SessionSetMaxLifeForTest( 2 )   // 2 segundos de vida máxima

   oCtx1 := _MkCtx()
   HIX_MwSession( oCtx1 )
   cSidOriginal := oCtx1:hData[ "_sid" ]

   // Forzar "created" muy en el pasado para simular una sesión vieja.
   hEntry := HIX_SessionMemGetForTest( cSidOriginal )
   nNow   := Int( hb_TToSec( hb_DateTime() ) )
   hEntry[ "created" ] := nNow - 1000   // creada hace 1000s
   hEntry[ "exp" ]     := nNow + 999    // idle todavía vivo
   HIX_SessionMemSetForTest( cSidOriginal, hEntry )

   // Siguiente request usa la misma cookie → debe tratarla como ausente
   // y emitir un SID nuevo.
   oCtx2 := _MkCtx( cSidOriginal )
   HIX_MwSession( oCtx2 )

   HixTU_Check( hCtx, oCtx2:hData[ "_sid" ] != cSidOriginal, ;
      "A7: sesión hard-expired → SID nuevo (memory)", "distinto", ;
      iif( oCtx2:hData[ "_sid" ] == cSidOriginal, "MISMO!!", "distinto" ) )

   // Y no queda rastro de la vieja en el store.
   HixTU_Check( hCtx, HIX_SessionMemGetForTest( cSidOriginal ) == NIL, ;
      "A7: entry vieja purgada del store", "NIL", ;
      iif( HIX_SessionMemGetForTest( cSidOriginal ) == NIL, "NIL", "aún viva" ) )

RETURN

// ============================================================
// 2. Save no debe resetear "created". Varios Save consecutivos
//    deben dejar la marca original intacta.
// ============================================================
STATIC PROCEDURE _TestSessionSaveKeepsCreated( hCtx )
   LOCAL oCtx, cSid, nCreated1, nCreated2, hEntry, nNow

   HIX_SessionSetMaxLifeForTest( 86400 )

   oCtx := _MkCtx()
   HIX_MwSession( oCtx )
   cSid := oCtx:hData[ "_sid" ]

   nNow := Int( hb_TToSec( hb_DateTime() ) )

   // Estampar created hace 10s.
   hEntry := HIX_SessionMemGetForTest( cSid )
   hEntry[ "created" ] := nNow - 10
   HIX_SessionMemSetForTest( cSid, hEntry )

   nCreated1 := HIX_SessionMemGetForTest( cSid )[ "created" ]

   HIX_SessionSet( oCtx, "foo", "bar" )
   HIX_SessionSave( oCtx )

   nCreated2 := HIX_SessionMemGetForTest( cSid )[ "created" ]

   HixTU_Check( hCtx, nCreated1 == nCreated2, ;
      "A7: Save preserva created (memory)", ;
      hb_NToS( nCreated1 ), hb_NToS( nCreated2 ) )

RETURN

// ============================================================
// 3. Rotate NO debe resetear la vida máxima. Un atacante que
//    rota el SID cada pocos minutos no puede extender el cap.
// ============================================================
STATIC PROCEDURE _TestRotatePreservesCreated( hCtx )
   LOCAL oCtx, cSidOld, cSidNew, hEntryOld, hEntryNew, nCreatedOld, nNow

   HIX_SessionSetMaxLifeForTest( 86400 )

   oCtx := _MkCtx()
   HIX_MwSession( oCtx )
   cSidOld := oCtx:hData[ "_sid" ]

   nNow := Int( hb_TToSec( hb_DateTime() ) )
   hEntryOld := HIX_SessionMemGetForTest( cSidOld )
   hEntryOld[ "created" ] := nNow - 500
   HIX_SessionMemSetForTest( cSidOld, hEntryOld )
   nCreatedOld := hEntryOld[ "created" ]

   HIX_SessionRotate( oCtx )
   cSidNew := oCtx:hData[ "_sid" ]

   HixTU_Check( hCtx, cSidNew != cSidOld, ;
      "A7: rotate emite SID distinto", "distinto", ;
      iif( cSidNew == cSidOld, "MISMO!!", "distinto" ) )

   hEntryNew := HIX_SessionMemGetForTest( cSidNew )

   HixTU_Check( hCtx, HB_ISHASH( hEntryNew ) .AND. hb_HHasKey( hEntryNew, "created" ), ;
      "A7: SID nuevo trae 'created'", ".T.", ;
      iif( HB_ISHASH( hEntryNew ) .AND. hb_HHasKey( hEntryNew, "created" ), ".T.", ".F." ) )

   HixTU_Check( hCtx, hEntryNew[ "created" ] == nCreatedOld, ;
      "A7: rotate preserva created del SID viejo", ;
      hb_NToS( nCreatedOld ), hb_NToS( hEntryNew[ "created" ] ) )

RETURN

// ============================================================
// 4. Admin con lifetime=0: antes vivía para siempre; ahora cae
//    a 24h. Un token con ts de hace 25h debe rechazarse.
// ============================================================
STATIC PROCEDURE _TestAdminZeroLifetimeStillExpires( hCtx )
   LOCAL hCfg, cCookieFresh, cCookieOld, oCheckFresh, oCheckOld
   LOCAL cSecret, cJti, nTsOld, cSign

   // Config: lifetime=0 (el bug histórico).
   hCfg := HIX_GetConfig()
   IF ! hb_HHasKey( hCfg, "session" ) ; hCfg[ "session" ] := { => } ; ENDIF
   hCfg[ "session" ][ "lifetime" ] := 0
   HIX_SetConfig( hCfg )
   HIX_SaveConfig()

   _ClearAdmin()
   _SetupAdmin( "charly", "correcto-7XYZ" )

   cSecret := HIX_GetConfig()[ "admin" ][ "secret" ]

   // Token recién emitido (ts = ahora) → aceptado.
   cCookieFresh := _MintAdminCookie( cSecret, _NowSecs() )
   oCheckFresh := TMockReq():New( "GET", "/hix-status", "" )
   oCheckFresh:hHeaders[ "cookie" ] := "hix_admin=" + cCookieFresh

   HixTU_Check( hCtx, HIX_AdminCheck( oCheckFresh ), ;
      "A7: admin fresh (lifetime=0) aceptado", ".T.", ;
      iif( HIX_AdminCheck( oCheckFresh ), ".T.", "RECH!!" ) )

   // Token de hace 25 horas → rechazado (antes lifetime=0 lo dejaba pasar).
   nTsOld := _NowSecs() - ( 25 * 3600 )
   cJti   := Replicate( "a", 32 )
   cSign  := Lower( hb_HMAC_SHA256( hb_NToS( nTsOld ) + ":" + cJti, cSecret ) )
   cCookieOld := hb_NToS( nTsOld ) + ":" + cJti + ":" + cSign

   oCheckOld := TMockReq():New( "GET", "/hix-status", "" )
   oCheckOld:hHeaders[ "cookie" ] := "hix_admin=" + cCookieOld

   HixTU_Check( hCtx, ! HIX_AdminCheck( oCheckOld ), ;
      "A7: admin token de hace 25h (lifetime=0) rechazado", ".F.", ;
      iif( HIX_AdminCheck( oCheckOld ), "BYPASS!!", ".F." ) )

RETURN

// ============================================================
// Helpers
// ============================================================
STATIC FUNCTION _MkCtx( cCookieSid )
   LOCAL oReq, oCtx

   oReq := TMockReq():New( "GET", "/", "" )
   IF ValType( cCookieSid ) == "C" .AND. ! Empty( cCookieSid )
      oReq:hHeaders[ "cookie" ] := "HIXSID=" + cCookieSid
   ENDIF
   oCtx := THixContext():New()
   oCtx:oReq := oReq
RETURN oCtx

STATIC FUNCTION _NowSecs()
RETURN ( Date() - hb_SToD( "19700101" ) ) * 86400 + Int( Seconds() )

STATIC FUNCTION _MintAdminCookie( cSecret, nTs )
   LOCAL cJti := Replicate( "f", 32 )
   LOCAL cSign := Lower( hb_HMAC_SHA256( hb_NToS( nTs ) + ":" + cJti, cSecret ) )
RETURN hb_NToS( nTs ) + ":" + cJti + ":" + cSign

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

STATIC PROCEDURE _SetupAdmin( cUser, cPass )
   LOCAL oMock := TMockReq():New( "POST", "/hix-setup-api", "" )
   oMock:cBody := '{"user":"' + cUser + '","password":"' + cPass + '"}'
   oMock:hHeaders[ "content-type" ] := "application/json"
   HIX_AdminSetupApi( oMock )
RETURN
