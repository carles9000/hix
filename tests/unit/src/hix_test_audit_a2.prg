/*-----------------------------------------------------------
  File ......: hix_test_audit_a2.prg
  Author.....: Charly 9000
  Created....: 2026-11-25
  Description: Regression test for audit finding A2 — file-mode
               sessions resurrected after Destroy/Rotate.
               Un request paralelo con copia vieja del hash hacía
               Save y recreaba el fichero con todos los datos
               (incluido el usuario) tras el logout.

               Fix: HIX_SessionDestroy/Rotate ahora escriben una
               "tombstone" en disco ({"revoked": .T., "exp"}); las
               Save subsiguientes del mismo SID detectan la marca
               en file-load y abortan, limpiando también el estado
               local y expirando la cookie.
  Usage      : ./app.exe --cli Audit/A02
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"

FUNCTION HIX_TestAuditA2_Run()
   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL cDir

   HIX_MetricsInit()

   cDir := hb_DirTemp() + "hix_a2_sess_" + hb_NToS( hb_MilliSeconds() )
   hb_DirCreate( cDir )

   HIX_MwSessionSetup( "HIXSID", 3600, 500, "file", cDir, "sess_", .F., "a2-key" )

   _TestDestroyWritesTombstone( hCtx, cDir )
   _TestStaleSaveAfterDestroy(  hCtx, cDir )
   _TestRotateTombstonesOldSid( hCtx, cDir )
   _TestMwSessionIgnoresTombstone( hCtx, cDir )

   HIX_SessionSetStorageForTest( "memory" )
   hb_DirRemoveAll( cDir )

RETURN hCtx

STATIC FUNCTION _MakeCtx( cSid, hInitialData )
   LOCAL oReq := TMockRequest():New( "/a2", "GET" )
   LOCAL oCtx := THixContext():New( oReq, "", "" )
   oCtx:hData[ "_sid" ]    := cSid
   oCtx:hData[ "session" ] := hb_HClone( hInitialData )
RETURN oCtx

STATIC FUNCTION _ValidSid( cPrefix )
RETURN cPrefix + Replicate( "b", 64 - Len( cPrefix ) )

STATIC PROCEDURE _TestDestroyWritesTombstone( hCtx, cDir )
   LOCAL cSid, oCtx, hLoaded

   HB_SYMBOL_UNUSED( cDir )

   cSid := _ValidSid( "a2tomb" )
   HIX_SessionFileWriteForTest( cSid, ;
      { "exp" => Int( hb_TToSec( hb_DateTime() ) ) + 3600, ;
        "data" => { "user" => "alice" } } )

   oCtx := _MakeCtx( cSid, { "user" => "alice" } )
   HIX_SessionDestroy( oCtx )

   HixTU_Check( hCtx, HIX_SessionFileIsTombstoneForTest( cSid ), ;
      "A2: Destroy escribe tombstone en disco", ".T.", ;
      hb_ValToStr( HIX_SessionFileIsTombstoneForTest( cSid ) ) )

   hLoaded := HIX_SessionFileLoadForTest( cSid, Int( hb_TToSec( hb_DateTime() ) ) )
   HixTU_Check( hCtx, hLoaded != NIL .AND. hb_HGetDef( hLoaded, "revoked", .F. ), ;
      "A2: tombstone persiste tras Load", ".T.", ;
      hb_ValToStr( hLoaded != NIL .AND. hb_HGetDef( hLoaded, "revoked", .F. ) ) )

   HixTU_Check( hCtx, ! hb_HHasKey( hLoaded, "data" ), ;
      "A2: tombstone no contiene datos de sesión", ".T.", ;
      hb_ValToStr( ! hb_HHasKey( hLoaded, "data" ) ) )

RETURN

STATIC PROCEDURE _TestStaleSaveAfterDestroy( hCtx, cDir )
   LOCAL cSid, oCtxLogout, oCtxStale, hLoaded

   HB_SYMBOL_UNUSED( cDir )

   cSid := _ValidSid( "a2stal" )
   HIX_SessionFileWriteForTest( cSid, ;
      { "exp" => Int( hb_TToSec( hb_DateTime() ) ) + 3600, ;
        "data" => { "user" => "alice", "role" => "admin" } } )

   // Request A: holds a stale clone of the session hash
   oCtxStale := _MakeCtx( cSid, { "user" => "alice", "role" => "admin" } )

   // Request L: logout — tombstones the file
   oCtxLogout := _MakeCtx( cSid, { "user" => "alice", "role" => "admin" } )
   HIX_SessionDestroy( oCtxLogout )

   // Request A continues — tries to save its stale clone. Must NOT
   // resurrect the user.
   HIX_SessionSet( oCtxStale, "role", "root" )
   HIX_SessionSave( oCtxStale )

   HixTU_Check( hCtx, HIX_SessionFileIsTombstoneForTest( cSid ), ;
      "A2: tombstone sobrevive al Save stale", ".T.", ;
      hb_ValToStr( HIX_SessionFileIsTombstoneForTest( cSid ) ) )

   hLoaded := HIX_SessionFileLoadForTest( cSid, Int( hb_TToSec( hb_DateTime() ) ) )
   HixTU_Check( hCtx, ! hb_HHasKey( hLoaded, "data" ), ;
      "A2: no se reescriben datos tras logout", ".T.", ;
      hb_ValToStr( ! hb_HHasKey( hLoaded, "data" ) ) )

   // El contexto stale queda limpio tras el rechazo
   HixTU_Check( hCtx, Empty( oCtxStale:hData[ "_sid" ] ), ;
      "A2: ctx stale pierde su _sid tras rechazo", ".T.", ;
      hb_ValToStr( Empty( oCtxStale:hData[ "_sid" ] ) ) )

   HixTU_Check( hCtx, Len( oCtxStale:hData[ "session" ] ) == 0, ;
      "A2: ctx stale pierde su hash tras rechazo", "0", ;
      hb_NToS( Len( oCtxStale:hData[ "session" ] ) ) )

RETURN

STATIC PROCEDURE _TestRotateTombstonesOldSid( hCtx, cDir )
   LOCAL cOldSid, oCtx, cNewSid, hLoadedNew, hLoadedOld

   HB_SYMBOL_UNUSED( cDir )

   cOldSid := _ValidSid( "a2rot" )
   HIX_SessionFileWriteForTest( cOldSid, ;
      { "exp" => Int( hb_TToSec( hb_DateTime() ) ) + 3600, ;
        "data" => { "user" => "bob" } } )

   oCtx := _MakeCtx( cOldSid, { "user" => "bob" } )
   HIX_SessionRotate( oCtx )
   cNewSid := oCtx:hData[ "_sid" ]

   HixTU_Check( hCtx, cNewSid != cOldSid .AND. ! Empty( cNewSid ), ;
      "A2: Rotate produce SID nuevo", ".T.", ;
      hb_ValToStr( cNewSid != cOldSid .AND. ! Empty( cNewSid ) ) )

   HixTU_Check( hCtx, HIX_SessionFileIsTombstoneForTest( cOldSid ), ;
      "A2: Rotate tombstone-a el SID antiguo", ".T.", ;
      hb_ValToStr( HIX_SessionFileIsTombstoneForTest( cOldSid ) ) )

   hLoadedNew := HIX_SessionFileLoadForTest( cNewSid, Int( hb_TToSec( hb_DateTime() ) ) )
   HixTU_Check( hCtx, hLoadedNew != NIL .AND. ;
                      hb_HHasKey( hLoadedNew, "data" ) .AND. ;
                      hLoadedNew[ "data" ][ "user" ] == "bob", ;
      "A2: SID nuevo conserva los datos", "bob", ;
      iif( hLoadedNew != NIL .AND. hb_HHasKey( hLoadedNew, "data" ), ;
           hb_ValToStr( hLoadedNew[ "data" ][ "user" ] ), "<no-data>" ) )

   hLoadedOld := HIX_SessionFileLoadForTest( cOldSid, Int( hb_TToSec( hb_DateTime() ) ) )
   HixTU_Check( hCtx, hLoadedOld != NIL .AND. ;
                      hb_HGetDef( hLoadedOld, "revoked", .F. ) .AND. ;
                      ! hb_HHasKey( hLoadedOld, "data" ), ;
      "A2: SID antiguo sin datos tras rotate", ".T.", ;
      hb_ValToStr( hLoadedOld != NIL .AND. ;
                   hb_HGetDef( hLoadedOld, "revoked", .F. ) .AND. ;
                   ! hb_HHasKey( hLoadedOld, "data" ) ) )

RETURN

STATIC PROCEDURE _TestMwSessionIgnoresTombstone( hCtx, cDir )
   LOCAL cSid, oReq, oCtx, cNewSid

   HB_SYMBOL_UNUSED( cDir )

   cSid := _ValidSid( "a2mws" )
   HIX_SessionFileWriteForTest( cSid, ;
      { "exp" => Int( hb_TToSec( hb_DateTime() ) ) + 3600, ;
        "data" => { "user" => "mallory" } } )

   // Destroy to create a tombstone
   oCtx := _MakeCtx( cSid, { "user" => "mallory" } )
   HIX_SessionDestroy( oCtx )

   // A later request still carrying the revoked cookie
   oReq := TMockRequest():New( "/a2", "GET" )
   oReq:hHeaders[ "cookie" ] := "HIXSID=" + cSid
   oCtx := THixContext():New( oReq, "", "" )

   HIX_MwSession( oCtx )

   cNewSid := oCtx:hData[ "_sid" ]
   HixTU_Check( hCtx, ! Empty( cNewSid ) .AND. cNewSid != cSid, ;
      "A2: MwSession ignora cookie revocada y minta SID fresco", ".T.", ;
      hb_ValToStr( ! Empty( cNewSid ) .AND. cNewSid != cSid ) )

   HixTU_Check( hCtx, Len( oCtx:hData[ "session" ] ) == 0, ;
      "A2: sesión fresca arranca vacía (sin datos del SID revocado)", "0", ;
      hb_NToS( Len( oCtx:hData[ "session" ] ) ) )

RETURN
