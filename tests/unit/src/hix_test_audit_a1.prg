/*-----------------------------------------------------------
  File ......: hix_test_audit_a1.prg
  Author.....: Charly 9000
  Created....: 2026-11-25
  Description: Regression test for audit finding A1 — concurrent
               requests for the same SID lost each other's writes.
               HIX_SessionSave replaced the whole "data" hash with
               the local clone, so two parallel handlers mutating
               distinct keys (AJAX side-by-side, two tabs) ended
               with only the last writer surviving.

               Fix: HIX_SessionSet marks keys as dirty on
               oCtx:hData["_session_dirty"]; HIX_SessionSave merges
               only the dirty subset into the shared store under
               s_mtxStore (memory) or _HixSessionFileBucketMtx (file).
  Usage      : ./app.exe --cli Audit/A01
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"

FUNCTION HIX_TestAuditA1_Run()
   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   _TestConcurrentSaveMemory( hCtx )
   _TestConcurrentSaveFile(   hCtx )
   _TestDirtyClearedAfterSave( hCtx )
   _TestDestroyClearsDirty(   hCtx )

RETURN hCtx

STATIC FUNCTION _MakeCtx( cSid, hInitialData )
   LOCAL oReq := TMockRequest():New( "/a1", "GET" )
   LOCAL oCtx := THixContext():New( oReq, "", "" )
   oCtx:hData[ "_sid" ]    := cSid
   oCtx:hData[ "session" ] := hb_HClone( hInitialData )
RETURN oCtx

STATIC FUNCTION _ValidSid( cPrefix )
   LOCAL cHex := cPrefix + Replicate( "a", 64 - Len( cPrefix ) )
RETURN cHex

STATIC PROCEDURE _TestConcurrentSaveMemory( hCtx )
   LOCAL cSid, hSeed, oCtxA, oCtxB, hStored

   HIX_SessionSetStorageForTest( "memory" )

   cSid  := _ValidSid( "a1mem" )
   hSeed := { "a" => 1, "b" => 1, "c" => 1 }
   HIX_SessionMemSetForTest( cSid, ;
      { "exp" => Int( hb_TToSec( hb_DateTime() ) ) + 3600, ;
        "data" => hb_HClone( hSeed ) } )

   oCtxA := _MakeCtx( cSid, hSeed )
   oCtxB := _MakeCtx( cSid, hSeed )

   HIX_SessionSet( oCtxA, "a", 2 )
   HIX_SessionSet( oCtxB, "b", 2 )

   // Interleaved saves — order simulates two workers on the same SID.
   HIX_SessionSave( oCtxA )
   HIX_SessionSave( oCtxB )

   hStored := HIX_SessionMemGetForTest( cSid )

   HixTU_Check( hCtx, ValType( hStored ) == "H", ;
      "A1 memory: store keeps SID entry after merge", "H", hb_ValToExp( ValType( hStored ) ) )

   HixTU_Check( hCtx, hStored[ "data" ][ "a" ] == 2, ;
      "A1 memory: writer A preserves its key", "2", hb_NToS( hStored[ "data" ][ "a" ] ) )

   HixTU_Check( hCtx, hStored[ "data" ][ "b" ] == 2, ;
      "A1 memory: writer B preserves its key", "2", hb_NToS( hStored[ "data" ][ "b" ] ) )

   HixTU_Check( hCtx, hStored[ "data" ][ "c" ] == 1, ;
      "A1 memory: untouched key survives both saves", "1", hb_NToS( hStored[ "data" ][ "c" ] ) )

RETURN

STATIC PROCEDURE _TestConcurrentSaveFile( hCtx )
   LOCAL cDir, cSid, hSeed, oCtxA, oCtxB, hStored, nNow

   cDir := hb_DirTemp() + "hix_a1_sess_" + hb_NToS( hb_MilliSeconds() )
   hb_DirCreate( cDir )

   HIX_MwSessionSetup( "HIXSID", 3600, 500, "file", cDir, "sess_", .F., "a1-key" )

   cSid  := _ValidSid( "a1file" )
   nNow  := Int( hb_TToSec( hb_DateTime() ) )
   hSeed := { "a" => 1, "b" => 1, "c" => 1 }

   HIX_SessionFileWriteForTest( cSid, ;
      { "exp" => nNow + 3600, "data" => hb_HClone( hSeed ) } )

   oCtxA := _MakeCtx( cSid, hSeed )
   oCtxB := _MakeCtx( cSid, hSeed )

   HIX_SessionSet( oCtxA, "a", 2 )
   HIX_SessionSet( oCtxB, "b", 2 )

   HIX_SessionSave( oCtxA )
   HIX_SessionSave( oCtxB )

   hStored := HIX_SessionFileLoadForTest( cSid, Int( hb_TToSec( hb_DateTime() ) ) )

   HixTU_Check( hCtx, ValType( hStored ) == "H", ;
      "A1 file: store keeps SID entry after merge", "H", hb_ValToExp( ValType( hStored ) ) )

   HixTU_Check( hCtx, hStored[ "data" ][ "a" ] == 2, ;
      "A1 file: writer A preserves its key", "2", hb_NToS( hStored[ "data" ][ "a" ] ) )

   HixTU_Check( hCtx, hStored[ "data" ][ "b" ] == 2, ;
      "A1 file: writer B preserves its key", "2", hb_NToS( hStored[ "data" ][ "b" ] ) )

   HixTU_Check( hCtx, hStored[ "data" ][ "c" ] == 1, ;
      "A1 file: untouched key survives both saves", "1", hb_NToS( hStored[ "data" ][ "c" ] ) )

   // Cleanup
   HIX_SessionSetStorageForTest( "memory" )
   FErase( cDir + hb_ps() + "sess_" + cSid )
   hb_DirRemoveAll( cDir )

RETURN

STATIC PROCEDURE _TestDirtyClearedAfterSave( hCtx )
   LOCAL cSid, hSeed, oCtx, hDirty, hStored

   HIX_SessionSetStorageForTest( "memory" )

   cSid  := _ValidSid( "a1drt" )
   hSeed := { "k" => "v0" }
   HIX_SessionMemSetForTest( cSid, ;
      { "exp" => Int( hb_TToSec( hb_DateTime() ) ) + 3600, ;
        "data" => hb_HClone( hSeed ) } )

   oCtx := _MakeCtx( cSid, hSeed )

   HIX_SessionSet( oCtx, "k", "v1" )
   hDirty := oCtx:hData[ "_session_dirty" ]
   HixTU_Check( hCtx, hb_HHasKey( hDirty, "k" ), ;
      "A1 dirty: Set marks key as dirty", ".T.", hb_ValToStr( hb_HHasKey( hDirty, "k" ) ) )

   HIX_SessionSave( oCtx )
   hDirty := oCtx:hData[ "_session_dirty" ]
   HixTU_Check( hCtx, Len( hDirty ) == 0, ;
      "A1 dirty: Save clears dirty slot", "0", hb_NToS( Len( hDirty ) ) )

   // After clearing, another Save without Set must NOT re-apply the same key.
   // Simulate a concurrent writer bumping the value in the store first.
   hStored := HIX_SessionMemGetForTest( cSid )
   hStored[ "data" ][ "k" ] := "v2-concurrent"
   HIX_SessionMemSetForTest( cSid, hStored )

   HIX_SessionSave( oCtx )

   hStored := HIX_SessionMemGetForTest( cSid )
   HixTU_Check( hCtx, hStored[ "data" ][ "k" ] == "v2-concurrent", ;
      "A1 dirty: Save sin Set no re-aplica clave antigua", "v2-concurrent", ;
      hb_ValToStr( hStored[ "data" ][ "k" ] ) )

RETURN

STATIC PROCEDURE _TestDestroyClearsDirty( hCtx )
   LOCAL cSid, oCtx, hDirty

   HIX_SessionSetStorageForTest( "memory" )

   cSid := _ValidSid( "a1dst" )
   HIX_SessionMemSetForTest( cSid, ;
      { "exp" => Int( hb_TToSec( hb_DateTime() ) ) + 3600, ;
        "data" => { "k" => "v" } } )

   oCtx := _MakeCtx( cSid, { "k" => "v" } )
   HIX_SessionSet( oCtx, "k", "v2" )

   HIX_SessionDestroy( oCtx )

   hDirty := hb_HGetDef( oCtx:hData, "_session_dirty", NIL )
   HixTU_Check( hCtx, ValType( hDirty ) == "H" .AND. Len( hDirty ) == 0, ;
      "A1 dirty: Destroy clears dirty slot", "0", ;
      iif( ValType( hDirty ) == "H", hb_NToS( Len( hDirty ) ), "<nil>" ) )

RETURN
