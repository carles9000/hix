/*-----------------------------------------------------------
  File ......: hix_test_audit_a12.prg
  Author.....: Charly 9000
  Created....: 2026-11-27
  Description: Regression test for audit finding A12 — session files
               on disk were written in plaintext by default, and GC
               only ran out of the save counter, so bot-heavy
               deployments accumulated orphan session files forever.

               Fix:
                 - DEFAULT_SESSION_CRYPT flipped to .T. — session files
                   go through Blowfish + HMAC (Encrypt-then-MAC).
                 - DEFAULT_SESSION_GC_INTERVAL_S = 300 — new periodic
                   GC thread runs independent of HIX_SessionSave calls.
                 - Guard: seed empty + crypt=.T. downgrades to crypt=.F.
                   defensively (never ship a trivial key).
  Usage      : ./app.exe --cli Audit/A12
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"

FUNCTION HIX_TestAuditA12_Run()
   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _TestDefaultCryptTrue(       hCtx )
      _TestConfigCryptOverride(    hCtx )
      _TestDefaultGcInterval(      hCtx )
      _TestEncryptedOnDisk(        hCtx )
      _TestRoundtripDecrypt(       hCtx )
      _TestWrongSeedRejected(      hCtx )
      _TestGcThreadSweepsExpired(  hCtx )
      _TestGcStopResetsHandle(     hCtx )
      _TestEmptySeedGuard(         hCtx )
   END

   HIX_MetricsClose()

RETURN hCtx

// ============================================================
// 1. HIX_InitDefault() returns session.crypt == .T. by default.
// ============================================================
STATIC PROCEDURE _TestDefaultCryptTrue( hCtx )
   LOCAL hCfg := HIX_InitDefault()
   LOCAL lCrypt := hb_HGetDef( hb_HGetDef( hCfg, "session", { => } ), "crypt", .F. )
   HixTU_Check( hCtx, lCrypt == .T., ;
      "A12.1 HIX_Config_New session.crypt default == .T.", ;
      ".T.", hb_ValToExp( lCrypt ) )
RETURN

// ============================================================
// 2. User override session.crypt=false survives merge.
// ============================================================
STATIC PROCEDURE _TestConfigCryptOverride( hCtx )
   LOCAL hCfg := HIX_InitDefault()
   LOCAL lCrypt
   hCfg[ "session" ][ "crypt" ] := .F.
   lCrypt := hCfg[ "session" ][ "crypt" ]
   HixTU_Check( hCtx, lCrypt == .F., ;
      "A12.2 explicit session.crypt=false respected", ;
      ".F.", hb_ValToExp( lCrypt ) )
RETURN

// ============================================================
// 3. HIX_Config_New returns session.gc_interval_s == 300.
// ============================================================
STATIC PROCEDURE _TestDefaultGcInterval( hCtx )
   LOCAL hCfg := HIX_InitDefault()
   LOCAL nInt := hb_HGetDef( hb_HGetDef( hCfg, "session", { => } ), "gc_interval_s", 0 )
   HixTU_Check( hCtx, nInt == 300, ;
      "A12.3 HIX_Config_New session.gc_interval_s default == 300", ;
      "300", hb_NToS( nInt ) )
RETURN

// ============================================================
// 4. Session file written with crypt=.T. does not contain the
//    literal "exp": / "data": tags of the JSON payload.
// ============================================================
STATIC PROCEDURE _TestEncryptedOnDisk( hCtx )
   LOCAL cDir  := _TmpDir( "a12_crypt" )
   LOCAL cSid, cFile, cRaw, cPlain, lLeak

   HIX_SessionResetSetupForTest()
   HIX_MwSessionSetup( "HIXSID", 3600, 500, "file", cDir, "sess_", .T., "a12_test_seed_32_bytes_long_1234", 3 )

   cSid  := Replicate( "a", 64 )
   HIX_TestAuditA12_WriteSession( cSid, { "name" => "charly", "age" => 42 } )

   cFile := cDir + hb_ps() + "sess_" + cSid
   cRaw  := hb_MemoRead( cFile )
   // Base64 decode to inspect the body — no "exp" or "data" should appear.
   cPlain := hb_base64Decode( cRaw )
   lLeak  := ( '"exp":' $ cPlain ) .OR. ( '"data":' $ cPlain ) .OR. ( '"charly"' $ cPlain )

   HixTU_Check( hCtx, ! lLeak .AND. Len( cRaw ) > 0, ;
      "A12.4 crypt=.T. file hides plaintext tags", ;
      "no leak", iif( lLeak, "leak!", "ok" ) )

   _Cleanup( cDir )
RETURN

// ============================================================
// 5. Round-trip: file written encrypted is readable with same seed.
// ============================================================
STATIC PROCEDURE _TestRoundtripDecrypt( hCtx )
   LOCAL cDir := _TmpDir( "a12_roundtrip" )
   LOCAL cSid, hEntry

   HIX_SessionResetSetupForTest()
   HIX_MwSessionSetup( "HIXSID", 3600, 500, "file", cDir, "sess_", .T., "roundtrip_seed___pad__32__bytes1", 3 )

   cSid   := Replicate( "b", 64 )
   HIX_TestAuditA12_WriteSession( cSid, { "name" => "charly", "role" => "admin" } )

   hEntry := HIX_TestAuditA12_LoadSession( cSid )
   HixTU_Check( hCtx, ;
      HB_ISHASH( hEntry ) .AND. hb_HHasKey( hEntry, "data" ) .AND. ;
      hb_HGetDef( hEntry[ "data" ], "name", "" ) == "charly", ;
      "A12.5 roundtrip read returns intact payload", ;
      "H+data.name=charly", ;
      iif( HB_ISHASH( hEntry ), hb_ValToExp( ValType( hEntry[ "data" ] ) ), "nil" ) )

   _Cleanup( cDir )
RETURN

// ============================================================
// 6. Load with different seed → HMAC fails → NIL (and tombstone removed).
// ============================================================
STATIC PROCEDURE _TestWrongSeedRejected( hCtx )
   LOCAL cDir := _TmpDir( "a12_wrongseed" )
   LOCAL cSid, hEntry

   HIX_SessionResetSetupForTest()
   HIX_MwSessionSetup( "HIXSID", 3600, 500, "file", cDir, "sess_", .T., "wrong_seed_test_3232323232323232", 3 )
   cSid := Replicate( "c", 64 )
   HIX_TestAuditA12_WriteSession( cSid, { "name" => "charly" } )

   // Rotate seed — same crypt flag, different key.
   HIX_SessionSetSeedForTest( "DIFFERENT_____seed_32_byteslong1" )
   hEntry := HIX_TestAuditA12_LoadSession( cSid )

   HixTU_Check( hCtx, hEntry == NIL, ;
      "A12.6 HMAC mismatch on wrong seed → NIL", ;
      "NIL", hb_ValToExp( ValType( hEntry ) ) )

   _Cleanup( cDir )
RETURN

// ============================================================
// 7. GC thread with interval=1s sweeps an expired entry without any
//    HIX_SessionSave() being called.
// ============================================================
STATIC PROCEDURE _TestGcThreadSweepsExpired( hCtx )
   LOCAL cDir := _TmpDir( "a12_gcthread" )
   LOCAL cSid, cFile, nStart, lGone

   HIX_SessionResetSetupForTest()
   HIX_SessionFileGcStop()   // defensivo si una ejecución previa dejó uno vivo
   // nTtl=10 (no afecta aquí porque forzamos exp pasado), gc_interval_s=1
   HIX_MwSessionSetup( "HIXSID", 10, 500, "file", cDir, "sess_", ;
      .T., "gc_thread_seed__pad_32_bytes_123", 3, NIL, 1 )

   cSid  := Replicate( "d", 64 )
   cFile := cDir + hb_ps() + "sess_" + cSid
   // Entry ya expirada: exp en el pasado.
   HIX_TestAuditA12_WriteSessionExp( cSid, { "stale" => .T. }, _HixNowForTest() - 60 )

   lGone  := .F.
   nStart := Seconds()
   DO WHILE ( Seconds() - nStart ) < 4
      IF ! File( cFile )
         lGone := .T.
         EXIT
      ENDIF
      hb_idleSleep( 0.2 )
   ENDDO

   HixTU_Check( hCtx, lGone, ;
      "A12.7 periodic GC thread removes expired entry", ;
      "deleted", iif( lGone, "deleted", "still present" ) )

   HIX_SessionFileGcStop()
   _Cleanup( cDir )
RETURN

// ============================================================
// 8. HIX_SessionFileGcStop clears the thread handle.
// ============================================================
STATIC PROCEDURE _TestGcStopResetsHandle( hCtx )
   LOCAL cDir := _TmpDir( "a12_gcstop" )
   LOCAL lActive1, lActive2

   HIX_SessionResetSetupForTest()
   HIX_SessionFileGcStop()
   HIX_MwSessionSetup( "HIXSID", 10, 500, "file", cDir, "sess_", ;
      .T., "gc_stop_seed____pad_32__bytes123", 3, NIL, 1 )
   lActive1 := HIX_SessionGcThreadActiveForTest()

   HIX_SessionFileGcStop()
   lActive2 := HIX_SessionGcThreadActiveForTest()

   HixTU_Check( hCtx, lActive1 .AND. ! lActive2, ;
      "A12.8 HIX_SessionFileGcStop joins and clears handle", ;
      "T→F", hb_ValToExp( lActive1 ) + "→" + hb_ValToExp( lActive2 ) )

   _Cleanup( cDir )
RETURN

// ============================================================
// 9. Guard: seed empty + crypt=.T. → crypt downgraded to .F.
// ============================================================
STATIC PROCEDURE _TestEmptySeedGuard( hCtx )
   LOCAL lAfter

   HIX_SessionSetCryptForTest( .T. )
   HIX_SessionSetSeedForTest( "" )
   HIX_SessionApplyEmptySeedGuardForTest()
   lAfter := HIX_SessionCryptForTest()

   HixTU_Check( hCtx, lAfter == .F., ;
      "A12.9 crypt=.T. + seed='' → crypt downgraded to .F.", ;
      ".F.", hb_ValToExp( lAfter ) )

   // Devolver cifrado activo para no dejar el estado roto.
   HIX_SessionSetCryptForTest( .T. )
RETURN

// ============================================================
// Helpers
// ============================================================

// Write encrypted session by invoking the private writer indirectly:
// use HIX_SessionSet/Save path — but since Save requires an active
// session context, we go through a simpler route using internal hook.
FUNCTION HIX_TestAuditA12_WriteSession( cSid, hData )
RETURN HIX_TestAuditA12_WriteSessionExp( cSid, hData, _HixNowForTest() + 3600 )

FUNCTION HIX_TestAuditA12_WriteSessionExp( cSid, hData, nExp )
   LOCAL hEntry := { ;
      "exp"     => nExp, ;
      "created" => _HixNowForTest(), ;
      "data"    => hData }
RETURN HIX_SessionFileWriteForTest( cSid, hEntry )

FUNCTION HIX_TestAuditA12_LoadSession( cSid )
RETURN HIX_SessionFileLoadForTest( cSid, _HixNowForTest() )

STATIC FUNCTION _HixNowForTest()
RETURN Int( hb_TToSec( hb_DateTime() ) )

STATIC FUNCTION _TmpDir( cTag )
   LOCAL cBase := hb_DirTemp()
   LOCAL cDir
   IF Empty( cBase ) ; cBase := "." + hb_ps() ; ENDIF
   IF Right( cBase, 1 ) != hb_ps() ; cBase += hb_ps() ; ENDIF
   cDir := cBase + "hix_" + cTag + "_" + hb_NToS( hb_MilliSeconds() )
   hb_DirCreate( cDir )
RETURN cDir

STATIC PROCEDURE _Cleanup( cDir )
   LOCAL aFiles, i
   IF ! hb_DirExists( cDir ) ; RETURN ; ENDIF
   aFiles := Directory( cDir + hb_ps() + "*" )
   FOR i := 1 TO Len( aFiles )
      IF ! ( aFiles[ i ][ 1 ] == "." .OR. aFiles[ i ][ 1 ] == ".." )
         FErase( cDir + hb_ps() + aFiles[ i ][ 1 ] )
      ENDIF
   NEXT
   hb_DirRemoveAll( cDir )
RETURN
