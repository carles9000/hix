/*-----------------------------------------------------------
  File ......: hix_test_audit_a11.prg
  Author.....: Charly 9000
  Created....: 2026-11-26
  Description: Regression test for audit finding A11 — the five core
               keys (csrf, jwt, session, token, resource) were minted
               from hb_Random+time with a public HMAC key. Real entropy
               ~31 bits; keys died at every restart, invalidating
               every emitted JWT/CSRF/session token.

               Fix:
                 - _HixGenKey uses HIX_RandHex(32) → 256 bits from
                   OpenSSL RAND_bytes (no time, no MT).
                 - .hix-keys.json in cwd persists generated keys so
                   tokens survive restarts.
                 - Precedence: HIX_KeySet > config.json > disk > generate.
                 - CSPRNG absent → _HixGenKey returns "" (no weak
                   fallback → does not regress C2).
  Usage      : ./app.exe --cli Audit/A11
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"

FUNCTION HIX_TestAuditA11_Run()
   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL hSnap, cTmpFile

   HIX_MetricsInit()

   hSnap    := HIX_KeysSnapshotForTest()
   cTmpFile := _TmpKeysFile()
   HIX_KeysFileForTest( cTmpFile )

   TRY

      _TestCsprngAvailable(     hCtx )
      _TestRandBytesLength(     hCtx )
      _TestRandBytesEntropy(    hCtx )
      _TestRandBytesRange(      hCtx )
      _TestRandHexLowerHex(     hCtx )
      _TestGenKeyDistinct(      hCtx )
      _TestFiveCoreSlotsDiffer( hCtx )
      _TestPersistence(         hCtx )
      _TestReloadFromDisk(      hCtx )
      _TestTamperedFile(        hCtx )
      _TestUserSetBeatsDisk(    hCtx )
      _TestConfigBeatsDisk(     hCtx )

   FINALLY

      HIX_KeysFileForTest( "" )
      IF File( cTmpFile ) ; FErase( cTmpFile ) ; ENDIF
      HIX_KeysRestoreForTest( hSnap )

   END

   HIX_MetricsClose()

RETURN hCtx

STATIC FUNCTION _TmpKeysFile()
   LOCAL cDir := hb_DirTemp()
   IF Empty( cDir ) ; cDir := "." + hb_ps() ; ENDIF
   IF Right( cDir, 1 ) != hb_ps() ; cDir += hb_ps() ; ENDIF
RETURN cDir + "hix_test_a11_keys_" + hb_NToS( hb_MilliSeconds() ) + ".json"

STATIC PROCEDURE _ResetKeys()
   HIX_KeysReset()
   IF File( HIX_KeysFileForTest() )
      FErase( HIX_KeysFileForTest() )
   ENDIF
RETURN

STATIC FUNCTION _BitCount( cBuf )
   LOCAL n := 0, i, b
   FOR i := 1 TO Len( cBuf )
      b := Asc( SubStr( cBuf, i, 1 ) )
      DO WHILE b > 0
         n += hb_bitAnd( b, 1 )
         b := hb_bitShift( b, -1 )
      ENDDO
   NEXT
RETURN n

// ============================================================
// 1. CSPRNG bridge responds .T. — libcrypto loaded.
// ============================================================
STATIC PROCEDURE _TestCsprngAvailable( hCtx )
   HixTU_Check( hCtx, HIX_RandAvailable(), ;
      "A11.1 HIX_RandAvailable() == .T. (libcrypto loaded)", ;
      ".T.", hb_ValToExp( HIX_RandAvailable() ) )
RETURN

// ============================================================
// 2. HIX_RandBytes(32) returns exactly 32 bytes.
// ============================================================
STATIC PROCEDURE _TestRandBytesLength( hCtx )
   LOCAL cBuf := HIX_RandBytes( 32 )
   HixTU_Check( hCtx, HB_ISSTRING( cBuf ) .AND. Len( cBuf ) == 32, ;
      "A11.2 HIX_RandBytes(32) → 32 bytes", "32", ;
      hb_NToS( iif( cBuf == NIL, -1, Len( cBuf ) ) ) )
RETURN

// ============================================================
// 3. Entropy sanity — bit count over 1024 bytes within ~30% of 4096.
// ============================================================
STATIC PROCEDURE _TestRandBytesEntropy( hCtx )
   LOCAL cBuf := HIX_RandBytes( 1024 )
   LOCAL n := _BitCount( cBuf )
   LOCAL lOk := ( n >= 3200 .AND. n <= 5000 )   // expected ~4096, wide margin
   HixTU_Check( hCtx, lOk, ;
      "A11.3 bit count in [3200,5000] for 1024-byte draw", ;
      "3200..5000", hb_NToS( n ) )
RETURN

// ============================================================
// 4. Out-of-range request returns NIL.
// ============================================================
STATIC PROCEDURE _TestRandBytesRange( hCtx )
   HixTU_Check( hCtx, HIX_RandBytes( 0 )    == NIL, "A11.4a RandBytes(0)   → NIL",   "NIL", hb_ValToExp( HIX_RandBytes( 0 ) ) )
   HixTU_Check( hCtx, HIX_RandBytes( 2000 ) == NIL, "A11.4b RandBytes(2000)→ NIL",   "NIL", hb_ValToExp( HIX_RandBytes( 2000 ) ) )
   HixTU_Check( hCtx, HIX_RandBytes( -1 )   == NIL, "A11.4c RandBytes(-1)  → NIL",   "NIL", hb_ValToExp( HIX_RandBytes( -1 ) ) )
   HixTU_Check( hCtx, HIX_RandBytes( "x" )  == NIL, "A11.4d RandBytes('x') → NIL",   "NIL", hb_ValToExp( HIX_RandBytes( "x" ) ) )
RETURN

// ============================================================
// 5. HIX_RandHex returns 2n lowercase hex chars.
// ============================================================
STATIC PROCEDURE _TestRandHexLowerHex( hCtx )
   LOCAL cHex := HIX_RandHex( 16 )
   LOCAL lLen := HB_ISSTRING( cHex ) .AND. Len( cHex ) == 32
   LOCAL lHex := cHex == Lower( cHex ) .AND. ;
                 ! ( "G" $ Upper( cHex ) )   // only 0-9a-f
   HixTU_Check( hCtx, lLen .AND. lHex, ;
      "A11.5 HIX_RandHex(16) → 32 lowercase hex chars", ;
      "32 hex", iif( cHex == NIL, "NIL", hb_NToS( Len( cHex ) ) + " " + cHex ) )
RETURN

// ============================================================
// 6. Two _HixGenKey calls back-to-back produce distinct 64-hex keys.
//    Pre-A11 they would share hb_DateTime+hb_MilliSeconds → linked.
// ============================================================
STATIC PROCEDURE _TestGenKeyDistinct( hCtx )
   LOCAL hBefore, cA, cB
   _ResetKeys()
   HIX_KeysLoadFromAppConfig()
   hBefore := hb_HClone( HIX_KeysSources() )
   cA := HIX_KeyGet( "csrf" )
   _ResetKeys()
   HIX_KeysLoadFromAppConfig()
   cB := HIX_KeyGet( "csrf" )
   HixTU_Check( hCtx, Len( cA ) == 64 .AND. Len( cB ) == 64 .AND. cA != cB, ;
      "A11.6 two _HixGenKey() → distinct 64-hex keys", ;
      "distinct 64-hex", hb_NToS( Len( cA ) ) + "/" + hb_NToS( Len( cB ) ) + " eq=" + hb_ValToExp( cA == cB ) )
RETURN

// ============================================================
// 7. The five core slots differ pairwise after cold generation.
// ============================================================
STATIC PROCEDURE _TestFiveCoreSlotsDiffer( hCtx )
   LOCAL aSlots := { "csrf", "jwt", "session", "token", "resource" }
   LOCAL i, j, lAllDiff := .T., cPair := ""
   _ResetKeys()
   HIX_KeysLoadFromAppConfig()
   FOR i := 1 TO Len( aSlots ) - 1
      FOR j := i + 1 TO Len( aSlots )
         IF HIX_KeyGet( aSlots[ i ] ) == HIX_KeyGet( aSlots[ j ] )
            lAllDiff := .F.
            cPair    := aSlots[ i ] + "==" + aSlots[ j ]
         ENDIF
      NEXT
   NEXT
   HixTU_Check( hCtx, lAllDiff, ;
      "A11.7 csrf/jwt/session/token/resource all distinct", ;
      "all distinct", iif( lAllDiff, "all distinct", cPair ) )
RETURN

// ============================================================
// 8. After cold generation, .hix-keys.json exists on disk.
// ============================================================
STATIC PROCEDURE _TestPersistence( hCtx )
   LOCAL cFile, cData, hDisk
   _ResetKeys()
   HIX_KeysLoadFromAppConfig()
   cFile := HIX_KeysFileForTest()
   HixTU_Check( hCtx, File( cFile ), ;
      "A11.8a persistence: file exists after generation", "exists", ;
      iif( File( cFile ), "exists", "MISSING" ) )

   cData := hb_MemoRead( cFile )
   hDisk := hb_jsonDecode( cData )
   HixTU_Check( hCtx, HB_ISHASH( hDisk ) .AND. Len( hb_HGetDef( hDisk, "csrf", "" ) ) == 64, ;
      "A11.8b persistence: csrf key saved as 64 hex", "H+64hex", ;
      hb_ValToExp( ValType( hDisk ) ) )
RETURN

// ============================================================
// 9. After reset+reload, keys come from disk (same values).
// ============================================================
STATIC PROCEDURE _TestReloadFromDisk( hCtx )
   LOCAL cOrigCsrf, cOrigJwt, hSrcAfter
   _ResetKeys()
   HIX_KeysLoadFromAppConfig()
   cOrigCsrf := HIX_KeyGet( "csrf" )
   cOrigJwt  := HIX_KeyGet( "jwt"  )

   // Only clear in-memory state — leave the file.
   HIX_KeysReset()
   HIX_KeysLoadFromAppConfig()

   hSrcAfter := HIX_KeysSources()

   HixTU_Check( hCtx, HIX_KeyGet( "csrf" ) == cOrigCsrf, ;
      "A11.9a reload: csrf same value from disk", cOrigCsrf, HIX_KeyGet( "csrf" ) )
   HixTU_Check( hCtx, HIX_KeyGet( "jwt"  ) == cOrigJwt, ;
      "A11.9b reload: jwt same value from disk",  cOrigJwt,  HIX_KeyGet( "jwt"  ) )
   HixTU_Check( hCtx, hb_HGetDef( hSrcAfter, "csrf", "" ) == "disk", ;
      "A11.9c reload: source tag == disk", "disk", hb_HGetDef( hSrcAfter, "csrf", "?" ) )
RETURN

// ============================================================
// 10. Tampered file → loader warns and regenerates.
// ============================================================
STATIC PROCEDURE _TestTamperedFile( hCtx )
   LOCAL cFile
   _ResetKeys()
   cFile := HIX_KeysFileForTest()
   hb_MemoWrit( cFile, "{ this is not valid json" )

   HIX_KeysLoadFromAppConfig()

   HixTU_Check( hCtx, Len( HIX_KeyGet( "csrf" ) ) == 64, ;
      "A11.10 tampered file → regenerated csrf 64 hex", "64", ;
      hb_NToS( Len( HIX_KeyGet( "csrf" ) ) ) )
   HixTU_Check( hCtx, hb_HGetDef( HIX_KeysSources(), "csrf", "" ) == "generated", ;
      "A11.10b tampered file → source == generated", "generated", ;
      hb_HGetDef( HIX_KeysSources(), "csrf", "?" ) )
RETURN

// ============================================================
// 11. HIX_KeySet beats disk.
// ============================================================
STATIC PROCEDURE _TestUserSetBeatsDisk( hCtx )
   _ResetKeys()
   HIX_KeysLoadFromAppConfig()   // populate disk

   HIX_KeysReset()
   HIX_KeySet( "jwt", "MANUAL-USER-KEY-ABCDEF0123456789" )
   HIX_KeysLoadFromAppConfig()

   HixTU_Check( hCtx, HIX_KeyGet( "jwt" ) == "MANUAL-USER-KEY-ABCDEF0123456789", ;
      "A11.11 HIX_KeySet wins over disk", "MANUAL-USER-KEY-ABCDEF0123456789", ;
      HIX_KeyGet( "jwt" ) )
   HixTU_Check( hCtx, hb_HGetDef( HIX_KeysSources(), "jwt", "" ) == "user", ;
      "A11.11b source tag == user", "user", ;
      hb_HGetDef( HIX_KeysSources(), "jwt", "?" ) )
RETURN

// ============================================================
// 12. config.json > keys beats disk.
// ============================================================
STATIC PROCEDURE _TestConfigBeatsDisk( hCtx )
   LOCAL xKeysSave := HIX_ConfigApp( "keys", NIL )
   _ResetKeys()
   HIX_KeysLoadFromAppConfig()   // populate disk

   HIX_KeysReset()
   HIX_ConfigAppSet( "keys", { "jwt" => "CONFIG-JSON-JWT-0123456789ABCDEF" } )
   HIX_KeysLoadFromAppConfig()

   HixTU_Check( hCtx, HIX_KeyGet( "jwt" ) == "CONFIG-JSON-JWT-0123456789ABCDEF", ;
      "A11.12 config.json wins over disk", "CONFIG-JSON-JWT-0123456789ABCDEF", ;
      HIX_KeyGet( "jwt" ) )
   HixTU_Check( hCtx, hb_HGetDef( HIX_KeysSources(), "jwt", "" ) == "config", ;
      "A11.12b source tag == config", "config", ;
      hb_HGetDef( HIX_KeysSources(), "jwt", "?" ) )

   // Restore previous keys section (may be NIL → set an empty hash to
   // avoid lingering fake value; subsequent tests re-populate anyway).
   HIX_ConfigAppSet( "keys", iif( xKeysSave == NIL, { => }, xKeysSave ) )
RETURN
