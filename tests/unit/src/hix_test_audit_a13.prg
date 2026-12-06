/*-----------------------------------------------------------
  File ......: hix_test_audit_a13.prg
  Author.....: Charly 9000
  Created....: 2026-11-27
  Description: Regression test for audit finding A13 — CSRF
               rotation on SID change + widened session mutex
               pool.

               Fix (v2.5.8):
                 - HIX_SessionRotate now hb_HDel's cached
                   "_csrf_token" / "_csrf_minted" entries from
                   oCtx:hData, so any controller caching the
                   minted token for the request does not leak
                   the old-SID token after a privilege change.
                 - CSRF tokens are already SID-bound since
                   v2.4.3; this test crystallises the invariant
                   so a future refactor of _HixCsrfBind cannot
                   silently drop the binding.
                 - _HIX_SESSION_MTX_POOL expanded from 64 to 256
                   buckets → bucket-collision probability /4,
                   cost ~8 KB extra mutexes at INIT.
  Usage      : ./app.exe --cli Audit/A13
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"

FUNCTION HIX_TestAuditA13_Run()
   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL cOldCsrfKey

   HIX_MetricsInit()

   cOldCsrfKey := HIX_KeyGet( "csrf", "" )
   HIX_KeySet( "csrf", "a13_csrf_secret_key_padded_to_32b" )

   TRY
      _TestOldTokenFailsAfterRotate( hCtx )
      _TestRotateClearsStashedToken( hCtx )
      _TestNewTokenValidPostRotate(  hCtx )
      _TestOldSidTombstonedFileMode( hCtx )
      _TestMtxPoolSizeIs256(         hCtx )
      _TestMtxBucketDistribution(    hCtx )
   FINALLY
      HIX_KeySet( "csrf", cOldCsrfKey )
      HIX_SessionSetStorageForTest( "memory" )
      HIX_SetContext( NIL )
      HIX_SetRequest( NIL )
   END

   HIX_MetricsClose()

RETURN hCtx

// ============================================================
// 1. Token minted with SID=X fails HIX_CsrfBound once _sid=Y.
// ============================================================
STATIC PROCEDURE _TestOldTokenFailsAfterRotate( hCtx )
   LOCAL oCtx, cOldSid, cNewSid, cToken, lBound

   HIX_SessionSetStorageForTest( "memory" )
   oCtx := _MakeCtx()
   HIX_MwSession( oCtx )
   cOldSid := oCtx:hData[ "_sid" ]

   HIX_SetContext( oCtx )
   HIX_SetRequest( oCtx:oReq )
   oCtx:oReq:hData[ "_ctx" ] := oCtx
   cToken := HIX_CsrfMakeToken()

   HIX_SessionRotate( oCtx )
   cNewSid := oCtx:hData[ "_sid" ]

   lBound := HIX_CsrfBound( cToken )

   HixTU_Check( hCtx, ;
      ! Empty( cOldSid ) .AND. ! Empty( cNewSid ) .AND. cOldSid != cNewSid .AND. ! lBound, ;
      "A13.1 token bound to old SID fails HIX_CsrfBound after rotate", ;
      ".F.", hb_ValToExp( lBound ) )

RETURN

// ============================================================
// 2. HIX_SessionRotate elimina _csrf_token / _csrf_minted
//    stashed en oCtx:hData.
// ============================================================
STATIC PROCEDURE _TestRotateClearsStashedToken( hCtx )
   LOCAL oCtx, lTokenGone, lMintedGone

   HIX_SessionSetStorageForTest( "memory" )
   oCtx := _MakeCtx()
   HIX_MwSession( oCtx )

   oCtx:hData[ "_csrf_token"  ] := "stale-cached-value"
   oCtx:hData[ "_csrf_minted" ] := .T.

   HIX_SessionRotate( oCtx )

   lTokenGone  := ! hb_HHasKey( oCtx:hData, "_csrf_token" )
   lMintedGone := ! hb_HHasKey( oCtx:hData, "_csrf_minted" )

   HixTU_Check( hCtx, lTokenGone .AND. lMintedGone, ;
      "A13.2 Rotate wipes _csrf_token and _csrf_minted from oCtx:hData", ;
      ".T.", hb_ValToExp( lTokenGone ) + "/" + hb_ValToExp( lMintedGone ) )

RETURN

// ============================================================
// 3. Un token minted DESPUÉS del rotate valida contra el nuevo SID.
// ============================================================
STATIC PROCEDURE _TestNewTokenValidPostRotate( hCtx )
   LOCAL oCtx, cToken, lBound

   HIX_SessionSetStorageForTest( "memory" )
   oCtx := _MakeCtx()
   HIX_MwSession( oCtx )

   HIX_SessionRotate( oCtx )
   HIX_SetContext( oCtx )
   HIX_SetRequest( oCtx:oReq )
   oCtx:oReq:hData[ "_ctx" ] := oCtx

   cToken := HIX_CsrfMakeToken()
   lBound := HIX_CsrfBound( cToken )

   HixTU_Check( hCtx, lBound, ;
      "A13.3 fresh token post-rotate valida contra el nuevo SID", ;
      ".T.", hb_ValToExp( lBound ) )

RETURN

// ============================================================
// 4. Cross-group sanity: tras rotar en modo file, el SID
//    antiguo queda tombstoneado.
// ============================================================
STATIC PROCEDURE _TestOldSidTombstonedFileMode( hCtx )
   LOCAL cDir := _TmpDir( "a13_tomb" )
   LOCAL oCtx, cOldSid, lTomb

   HIX_SessionResetSetupForTest()
   HIX_MwSessionSetup( "HIXSID", 3600, 500, "file", cDir, "sess_", ;
      .F., "", 3, NIL, 0 )

   oCtx := _MakeCtx()
   HIX_MwSession( oCtx )
   cOldSid := oCtx:hData[ "_sid" ]
   HIX_SessionSave( oCtx )

   HIX_SessionRotate( oCtx )

   lTomb := HIX_SessionFileIsTombstoneForTest( cOldSid )

   HixTU_Check( hCtx, lTomb, ;
      "A13.4 tras rotar en modo file, SID antiguo queda tombstoneado", ;
      ".T.", hb_ValToExp( lTomb ) )

   HIX_SessionSetStorageForTest( "memory" )
   _Cleanup( cDir )
RETURN

// ============================================================
// 5. Pool de mutexes tiene 256 entradas tras inicializar.
// ============================================================
STATIC PROCEDURE _TestMtxPoolSizeIs256( hCtx )
   LOCAL nSize

   // Trigger store init si no está hecho ya.
   HIX_SessionSetStorageForTest( "memory" )
   HIX_MwSession( _MakeCtx() )

   // Forzar init del pool file via la ruta pública.
   HIX_SessionMtxForSidForTest( Replicate( "x", 64 ) )

   nSize := HIX_SessionMtxPoolSizeForTest()

   HixTU_Check( hCtx, nSize == 256, ;
      "A13.5 _HIX_SESSION_MTX_POOL expandido a 256", ;
      "256", hb_NToS( nSize ) )

RETURN

// ============================================================
// 6. Distribución de buckets: 100 SIDs random deberían repartirse
//    en al menos 60 buckets distintos (con 256 buckets, el ratio
//    de colisión es muy bajo — ~18% por el "cumpleaños").
// ============================================================
STATIC PROCEDURE _TestMtxBucketDistribution( hCtx )
   LOCAL aSeen := {}
   LOCAL i, cSid, xMtx, nUnique

   HIX_SessionMtxForSidForTest( Replicate( "y", 64 ) )   // ensure init

   FOR i := 1 TO 100
      cSid := _RandSid()
      xMtx := HIX_SessionMtxForSidForTest( cSid )
      IF AScan( aSeen, {| x | x == xMtx } ) == 0
         AAdd( aSeen, xMtx )
      ENDIF
   NEXT

   nUnique := Len( aSeen )

   HixTU_Check( hCtx, nUnique >= 60, ;
      "A13.6 100 SIDs random → >=60 mutexes distintos (pool=256)", ;
      ">=60", hb_NToS( nUnique ) )

RETURN

// ============================================================
// Helpers
// ============================================================

STATIC FUNCTION _MakeCtx()
   LOCAL oReq := TMockRequest():New( "/", "GET" )
   LOCAL oCtx := THixContext():New( oReq, "", "" )
RETURN oCtx

STATIC FUNCTION _RandSid()
   LOCAL c := "", i
   FOR i := 1 TO 64
      c += hb_StrFormat( "%x", hb_Random( 0, 15 ) )
   NEXT
RETURN c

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
