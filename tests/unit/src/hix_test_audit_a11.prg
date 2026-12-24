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
      // Instinct #2 (2026-12-11) hardening regression tests.
      _TestN1_UserNotPersisted(   hCtx )
      _TestN2_ConfigNotPersisted( hCtx )
      _TestN3_GeneratedPerms(     hCtx )
      _TestN4_CorruptFailClosed(  hCtx )
      _TestN5_RefuseWebroot(      hCtx )
      _TestN6_PersistOkFlag(      hCtx )

      // Instinct #3 (2026-12-11) empty/invalid key rejection.
      _TestN7_JwtRejectsEmpty(     hCtx )
      _TestN8_JwtRejectsWhitespace(hCtx )
      _TestN9_JwtRejectsAbsent(    hCtx )
      _TestN10_TokenRejectsEmpty(  hCtx )
      _TestN11_GenRandomEmpty(     hCtx )
      _TestN12_StartupGuard(       hCtx )

      // Instinct 2.6.4 #1 (2026-12-11) — keys perm + webroot hardening.
      _TestN13_PathsRootWebroot(   hCtx )
      _TestN14_Chmod600Callable(   hCtx )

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

// ============================================================
// [Instinct #2] Helper — read disk store as hash, NIL if missing.
// ============================================================
STATIC FUNCTION _DiskHash()
   LOCAL cFile := HIX_KeysFileForTest()
   LOCAL cData, hDisk
   IF ! File( cFile )
      RETURN NIL
   ENDIF
   cData := hb_MemoRead( cFile )
   hDisk := hb_jsonDecode( cData )
   IF ! HB_ISHASH( hDisk )
      RETURN NIL
   ENDIF
RETURN hDisk

// ============================================================
// N1. HIX_KeySet('jwt',…) must not leak to disk. Other slots that
// ARE generated this run keep being persisted alongside.
// ============================================================
STATIC PROCEDURE _TestN1_UserNotPersisted( hCtx )

   LOCAL hDisk

   _ResetKeys()
   HIX_KeySet( "jwt", "INJECTED-USER-SECRET-NEVER-LEAVES-RAM" )
   HIX_ConfigAppSet( "keys", NIL )
   HIX_KeysLoadFromAppConfig()   // generates csrf/session/token/resource

   hDisk := _DiskHash()

   HixTU_Check( hCtx, hDisk != NIL, ;
      "A11.N1a file created for generated slots", "hash", hb_ValToExp( hDisk ) )

   HixTU_Check( hCtx, ! hb_HHasKey( hDisk, "jwt" ), ;
      "A11.N1b user-injected jwt does NOT leak to disk", ".F.", ;
      iif( hb_HHasKey( hDisk, "jwt" ), ".T.", ".F." ) )

   HixTU_Check( hCtx, hb_HHasKey( hDisk, "csrf" ), ;
      "A11.N1c generated csrf still persisted", ".T.", ;
      iif( hb_HHasKey( hDisk, "csrf" ), ".T.", ".F." ) )

RETURN

// ============================================================
// N2. config.json > keys values must not be echoed to disk —
// they already live in config.json.
// ============================================================
STATIC PROCEDURE _TestN2_ConfigNotPersisted( hCtx )

   LOCAL hDisk

   _ResetKeys()
   HIX_ConfigAppSet( "keys", { "jwt" => "FROM-CONFIG-JSON-DONT-MIRROR" } )
   HIX_KeysLoadFromAppConfig()

   hDisk := _DiskHash()

   HixTU_Check( hCtx, hDisk != NIL, ;
      "A11.N2a disk store exists (generated slots)", "hash", hb_ValToExp( hDisk ) )

   HixTU_Check( hCtx, ! hb_HHasKey( hDisk, "jwt" ), ;
      "A11.N2b config-sourced jwt does NOT leak to disk", ".F.", ;
      iif( hb_HHasKey( hDisk, "jwt" ), ".T.", ".F." ) )

   HIX_ConfigAppSet( "keys", NIL )

RETURN

// ============================================================
// N3. Generated-only run writes every core slot and (POSIX) the
// file is mode 0600. On Windows the attribute is not enforced;
// assert the file exists and that no extra attributes block
// read/write for the owner.
// ============================================================
STATIC PROCEDURE _TestN3_GeneratedPerms( hCtx )

   LOCAL cFile
#if ! defined( __PLATFORM__WINDOWS )
   LOCAL nMode
#endif

   _ResetKeys()
   HIX_ConfigAppSet( "keys", NIL )
   HIX_KeysLoadFromAppConfig()

   cFile := HIX_KeysFileForTest()

   HixTU_Check( hCtx, File( cFile ), ;
      "A11.N3a disk store written", "exists", iif( File( cFile ), "exists", "MISSING" ) )

#if ! defined( __PLATFORM__WINDOWS )
   // [2a pasada A-11.N3b] hb_vfAttrGet lee atributos Harbour (HB_FA_*),
   // no modo POSIX: en Linux devuelve 0 para ficheros regulares y el assert
   // 0 == 0600 falla aunque chmod(2) sea correcto. HIX_KeysPosixMode llama
   // a stat(2) y devuelve st_mode & 0777.
   // OJO: en Harbour 0600 se parsea como decimal (seiscientos), no octal.
   // Comparar contra 0x180 (= 384 = 0o600 real).
   nMode := HIX_KeysPosixMode( cFile )
   HixTU_Check( hCtx, nMode == 0x180, ;
      "A11.N3b POSIX permissions == 0600 (oct)", "384 (0o600)", hb_NToS( nMode ) )
#else
   // On Windows the file-level ACL is not touched by Harbour. We can
   // still prove the write succeeded and the file is both readable and
   // not accidentally marked read-only (which would block the next
   // atomic rename).
   HixTU_Check( hCtx, HB_ISSTRING( hb_MemoRead( cFile ) ), ;
      "A11.N3b Windows: file is readable by owner", "string", ;
      ValType( hb_MemoRead( cFile ) ) )
#endif

RETURN

// ============================================================
// N4. Corrupt file + HIX_KEYS_ON_CORRUPT=abort → fail-closed: no
// regeneration, flag surfaces to callers.
// ============================================================
STATIC PROCEDURE _TestN4_CorruptFailClosed( hCtx )

   LOCAL cPrev := hb_GetEnv( "HIX_KEYS_ON_CORRUPT" )
   LOCAL cFile

   _ResetKeys()
   cFile := HIX_KeysFileForTest()
   hb_MemoWrit( cFile, "{ this is not json" )

   hb_SetEnv( "HIX_KEYS_ON_CORRUPT", "abort" )

   HIX_KeysLoadFromAppConfig()

   HixTU_Check( hCtx, HIX_KeysDiskCorrupt(), ;
      "A11.N4a corrupt flag surfaces via HIX_KeysDiskCorrupt()", ".T.", ;
      iif( HIX_KeysDiskCorrupt(), ".T.", ".F." ) )

   HixTU_Check( hCtx, Empty( HIX_KeyGet( "csrf" ) ), ;
      "A11.N4b abort mode: csrf NOT regenerated (stays empty)", ;
      "empty", iif( Empty( HIX_KeyGet( "csrf" ) ), "empty", HIX_KeyGet( "csrf" ) ) )

   // Flip back to fail-open and reload — now it should regenerate.
   hb_SetEnv( "HIX_KEYS_ON_CORRUPT", "" )
   _ResetKeys()
   hb_MemoWrit( cFile, "{ still broken" )
   HIX_KeysLoadFromAppConfig()

   HixTU_Check( hCtx, Len( HIX_KeyGet( "csrf" ) ) == 64, ;
      "A11.N4c default (fail-open): corrupt → regenerate", "64", ;
      hb_NToS( Len( HIX_KeyGet( "csrf" ) ) ) )

   // Restore the previous env value so the rest of the suite is unaffected.
   hb_SetEnv( "HIX_KEYS_ON_CORRUPT", iif( cPrev == NIL, "", cPrev ) )

RETURN

// ============================================================
// N5. Persist path under www/ must be rejected: no file is
// written and HIX_KeysPersistOk() reports .F.
// ============================================================
STATIC PROCEDURE _TestN5_RefuseWebroot( hCtx )

   LOCAL cPrev := HIX_KeysFileForTest()
   LOCAL cBad, cWww

   // Build a www/ directory under cwd and target a file inside it.
   cWww := "www" + hb_ps() + "_hix_test_a11_n5" + hb_ps()
   IF ! hb_DirExists( "www" ) ; hb_DirCreate( "www" ) ; ENDIF
   IF ! hb_DirExists( cWww )  ; hb_DirCreate( cWww )  ; ENDIF

   cBad := cWww + "keys.json"
   HIX_KeysFileForTest( cBad )

   _ResetKeys()
   HIX_ConfigAppSet( "keys", NIL )
   HIX_KeysLoadFromAppConfig()

   HixTU_Check( hCtx, ! File( cBad ), ;
      "A11.N5a keys file inside www/ NOT written", "missing", ;
      iif( File( cBad ), "EXISTS", "missing" ) )

   HixTU_Check( hCtx, ! HIX_KeysPersistOk(), ;
      "A11.N5b HIX_KeysPersistOk() == .F. after refusal", ".F.", ;
      iif( HIX_KeysPersistOk(), ".T.", ".F." ) )

   // Cleanup: remove the test dir (best-effort) and restore override.
   IF File( cBad ) ; FErase( cBad ) ; ENDIF
   DirRemove( cWww )
   HIX_KeysFileForTest( cPrev )

RETURN

// ============================================================
// N6. Happy path: generated-only run → HIX_KeysPersistOk() == .T.
// Nothing-generated run → still .T. (no-op honoured as success).
// ============================================================
STATIC PROCEDURE _TestN6_PersistOkFlag( hCtx )

   _ResetKeys()
   HIX_ConfigAppSet( "keys", NIL )
   HIX_KeysLoadFromAppConfig()

   HixTU_Check( hCtx, HIX_KeysPersistOk(), ;
      "A11.N6a generated+persisted → HIX_KeysPersistOk() == .T.", ".T.", ;
      iif( HIX_KeysPersistOk(), ".T.", ".F." ) )

   // Reset in-memory only; reload reads from disk (no new generation).
   HIX_KeysReset()
   HIX_KeysLoadFromAppConfig()

   HixTU_Check( hCtx, HIX_KeysPersistOk(), ;
      "A11.N6b reload-from-disk → HIX_KeysPersistOk() stays .T.", ".T.", ;
      iif( HIX_KeysPersistOk(), ".T.", ".F." ) )

RETURN

// ============================================================
// N7. HIX_JwtEncode({...}, "") → NIL. Empty explicit key must never
// reach HMAC. Regression for the pre-#3 gap where hb_default did
// not replace "" and the engine signed with HMAC_SHA256(msg,"").
// ============================================================
STATIC PROCEDURE _TestN7_JwtRejectsEmpty( hCtx )

   LOCAL xRet

   _ResetKeys()
   HIX_KeySet( "jwt", "a-real-usable-jwt-key" )

   xRet := HIX_JwtEncode( { "uid" => 42 }, "" )

   HixTU_Check( hCtx, xRet == NIL, ;
      "A11.N7 HIX_JwtEncode(hData, '') → NIL (empty key rejected)", ;
      "NIL", iif( xRet == NIL, "NIL", "token" ) )

RETURN

// ============================================================
// N8. Whitespace-only key must also be rejected. AllTrim-empty
// strings have the same security profile as "".
// ============================================================
STATIC PROCEDURE _TestN8_JwtRejectsWhitespace( hCtx )

   LOCAL xEnc, xDec

   _ResetKeys()
   HIX_KeySet( "jwt", "a-real-usable-jwt-key" )

   xEnc := HIX_JwtEncode( { "uid" => 42 }, "   " + Chr(9) )

   HixTU_Check( hCtx, xEnc == NIL, ;
      "A11.N8a HIX_JwtEncode(hData, '   \t') → NIL", ;
      "NIL", iif( xEnc == NIL, "NIL", "token" ) )

   xDec := HIX_JwtValidate( "x.y.z", "   " )

   HixTU_Check( hCtx, xDec == NIL, ;
      "A11.N8b HIX_JwtValidate('x.y.z', '   ') → NIL", ;
      "NIL", iif( xDec == NIL, "NIL", "payload" ) )

RETURN

// ============================================================
// N9. Default-resolved key is empty → still rejected. Caller omits
// the arg, the store returns "" and the engine must NIL out.
// ============================================================
STATIC PROCEDURE _TestN9_JwtRejectsAbsent( hCtx )

   LOCAL xRet, xCustom

   _ResetKeys()
   HIX_KeySet( "jwt", "" )

   xRet := HIX_JwtEncode( { "uid" => 42 } )

   HixTU_Check( hCtx, xRet == NIL, ;
      "A11.N9a HIX_JwtEncode(hData) with jwt='' → NIL", ;
      "NIL", iif( xRet == NIL, "NIL", "token" ) )

   xCustom := HIX_JwtEncodeCustom( { "uid" => 42 } )

   HixTU_Check( hCtx, xCustom == NIL, ;
      "A11.N9b HIX_JwtEncodeCustom(hClaims) with jwt='' → NIL", ;
      "NIL", iif( xCustom == NIL, "NIL", "token" ) )

RETURN

// ============================================================
// N10. HIX_TokenMake(data, "") → "" and HIX_TokenValid rejects.
// ============================================================
STATIC PROCEDURE _TestN10_TokenRejectsEmpty( hCtx )

   LOCAL cTok, lVal

   _ResetKeys()
   HIX_KeySet( "token", "a-real-usable-token-secret" )

   cTok := HIX_TokenMake( "payload", "" )

   HixTU_Check( hCtx, cTok == "", ;
      "A11.N10a HIX_TokenMake(data, '') → ''", ;
      "''", "len=" + hb_NToS( Len( cTok ) ) )

   lVal := HIX_TokenValid( "anything.whatever", 0, "" )

   HixTU_Check( hCtx, ! lVal, ;
      "A11.N10b HIX_TokenValid(tok, 0, '') → .F.", ;
      ".F.", iif( lVal, ".T.", ".F." ) )

RETURN

// ============================================================
// N11. Token slot empty → HIX_TokenGenRandom() degrades to pure OS
// CSPRNG (length + alphabet contract preserved, no HMAC mixing —
// still unpredictable). Signing paths (HIX_TokenMake/Valid) still
// reject empty secrets; this helper is a random-blob generator.
// ============================================================
STATIC PROCEDURE _TestN11_GenRandomEmpty( hCtx )

   LOCAL cRand, cRand2, nX, lAlnum

   _ResetKeys()
   HIX_KeySet( "token", "" )

   cRand  := HIX_TokenGenRandom( 32 )
   cRand2 := HIX_TokenGenRandom( 32 )

   HixTU_Check( hCtx, Len( cRand ) == 32, ;
      "A11.N11a HIX_TokenGenRandom(32) length preserved under empty secret", ;
      "32", hb_NToS( Len( cRand ) ) )

   lAlnum := .T.
   FOR nX := 1 TO Len( cRand )
      IF ! IsAlpha( SubStr( cRand, nX, 1 ) ) .AND. ! IsDigit( SubStr( cRand, nX, 1 ) )
         lAlnum := .F. ; EXIT
      ENDIF
   NEXT

   HixTU_Check( hCtx, lAlnum, ;
      "A11.N11b HIX_TokenGenRandom degraded output is alphanumeric", ;
      ".T.", iif( lAlnum, ".T.", ".F." ) )

   HixTU_Check( hCtx, cRand != cRand2, ;
      "A11.N11c degraded path still produces distinct outputs", ;
      "distinct", iif( cRand == cRand2, "same", "distinct" ) )

RETURN

// ============================================================
// N12. Startup guard — HIX_ServerCheckRequiredKeys() reports .T.
// when fail-open (default) even if slots are missing, and .F. when
// HIX_KEYS_REQUIRED=abort AND at least one required slot is empty.
// ============================================================
STATIC PROCEDURE _TestN12_StartupGuard( hCtx )

   LOCAL lFailOpen, lFailClosed

   _ResetKeys()

   // Pretend JWT middleware was wired up but no key configured.
   HIX_MwJwtSetup( "", 3600 )
   HIX_KeySet( "jwt", "" )

   hb_SetEnv( "HIX_KEYS_REQUIRED", "" )
   lFailOpen := HIX_ServerCheckRequiredKeys()

   HixTU_Check( hCtx, lFailOpen, ;
      "A11.N12a fail-open default → HIX_ServerCheckRequiredKeys() == .T.", ;
      ".T.", iif( lFailOpen, ".T.", ".F." ) )

   hb_SetEnv( "HIX_KEYS_REQUIRED", "abort" )
   lFailClosed := HIX_ServerCheckRequiredKeys()
   hb_SetEnv( "HIX_KEYS_REQUIRED", "" )

   HixTU_Check( hCtx, ! lFailClosed, ;
      "A11.N12b HIX_KEYS_REQUIRED=abort + missing jwt → .F.", ;
      ".F.", iif( lFailClosed, ".T.", ".F." ) )

RETURN

// ============================================================
// N13. Webroot check honours config.json > paths.root. Before 2.6.4 the
// refusal only covered <cwd>/www and <hb_DirBase>/www, so a custom
// paths.root ("public/", "/var/www/app/") let secrets slip into the
// public tree. The new path.root entry must be rejected too.
// ============================================================
STATIC PROCEDURE _TestN13_PathsRootWebroot( hCtx )

   LOCAL cPrevOverride := HIX_KeysFileForTest()
   LOCAL hSrvCfg       := HIX_GetConfig()
   LOCAL cPrevRoot     := iif( hb_HHasKey( hSrvCfg, "paths" ) .AND. ;
                               hb_HHasKey( hSrvCfg[ "paths" ], "root" ), ;
                               hSrvCfg[ "paths" ][ "root" ], NIL )
   LOCAL cBad, cCustom

   // Build a non-"www" custom root under cwd and target a file inside it.
   cCustom := "_hix_test_a11_n13_root" + hb_ps()
   IF ! hb_DirExists( cCustom ) ; hb_DirCreate( cCustom ) ; ENDIF

   // Override server config paths.root (what UConfig reads).
   IF ! hb_HHasKey( hSrvCfg, "paths" ) ; hSrvCfg[ "paths" ] := { => } ; ENDIF
   hSrvCfg[ "paths" ][ "root" ] := Left( cCustom, Len( cCustom ) - 1 )

   cBad := cCustom + "keys.json"
   HIX_KeysFileForTest( cBad )

   _ResetKeys()
   HIX_ConfigAppSet( "keys", NIL )
   HIX_KeysLoadFromAppConfig()

   HixTU_Check( hCtx, ! File( cBad ), ;
      "A11.N13a keys file under paths.root custom dir NOT written", ;
      "missing", iif( File( cBad ), "EXISTS", "missing" ) )

   HixTU_Check( hCtx, ! HIX_KeysPersistOk(), ;
      "A11.N13b HIX_KeysPersistOk() == .F. after custom-root refusal", ".F.", ;
      iif( HIX_KeysPersistOk(), ".T.", ".F." ) )

   // Cleanup
   IF File( cBad ) ; FErase( cBad ) ; ENDIF
   DirRemove( cCustom )
   IF cPrevRoot == NIL
      hb_HDel( hSrvCfg[ "paths" ], "root" )
   ELSE
      hSrvCfg[ "paths" ][ "root" ] := cPrevRoot
   ENDIF
   HIX_KeysFileForTest( cPrevOverride )

RETURN

// ============================================================
// N14. HIX_KeysChmod600 exists, is callable from PRG, and returns .T.
// against a real file. The POSIX branch is validated by N3b (which
// asserts the on-disk mode is exactly 0600); this test ensures the C
// symbol is exported on both platforms and does not raise an error.
// ============================================================
STATIC PROCEDURE _TestN14_Chmod600Callable( hCtx )

   LOCAL cTmp := hb_DirTemp() + "hix_n14_" + hb_NToS( hb_MilliSeconds() ) + ".bin"
   LOCAL lRc

   hb_MemoWrit( cTmp, "x" )
   lRc := HIX_KeysChmod600( cTmp )

   HixTU_Check( hCtx, lRc, ;
      "A11.N14 HIX_KeysChmod600 callable and returns .T.", ".T.", ;
      iif( lRc, ".T.", ".F." ) )

   IF File( cTmp ) ; FErase( cTmp ) ; ENDIF

RETURN
