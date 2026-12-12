/*-----------------------------------------------------------
  File ......: hix_keys.prg
  Author.....: Carles Aubia Floresvi (Charly 9000)
  Created....: 2026-05-29
  Modified...: 2026-12-11
  Version....: 1.2.0
  Description: In-memory named key store — single source for every
               HIX engine that needs a secret (JWT, session, token,
               CSRF, resource, future DB creds).

               Loads keys from config.json > "keys" section (hixstyle)
               or from user code via HIX_KeySet (standalone).
               Engines read via HIX_KeyGet — never care about origin.

               v1.2.0 (2026-12-11) — Instinct 2.6.4 #1 hardening:
                 - HIX_KeysChmod600() replaces hb_FSetAttr(x,0600) — the
                   latter treats its 2nd arg as HB_FA_* flags, not POSIX
                   mode. chmod(2) is called directly via BEGINDUMP.
                 - hb_MemoWrit return is now checked. On failure the
                   original store is preserved (no rename, no erase).
                 - Webroot check adds a 3rd root: config.json > paths.root.
                   Catches custom public dirs (e.g. "public/", "/var/www/…").

               v1.1.0 (2026-12-11) — Instinct #2 hardening:
                 - Persist only slots where source ∈ {generated,disk}.
                   Never dumps user/config-injected secrets to disk.
                 - POSIX 0600 applied to the .tmp BEFORE rename, so
                   there is no window where the file is world-readable.
                 - Atomic rename-replace (MoveFileExA on Windows,
                   rename() on POSIX) removes the FErase+FRename gap.
                 - Refuses persist paths that fall under <cwd>/www.
                 - Corrupt .hix-keys.json surfaces as HIX_KeysDiskCorrupt()
                   and is honoured by HIX_KEYS_ON_CORRUPT=abort to
                   fail-closed on prod boot.
                 - _HixKeysPersistToDisk() returns .T./.F. and the
                   caller logs truthfully (HIX_KeysPersistOk()).
  License....: This Source Code Form is subject to the terms of the
               Mozilla Public License, v. 2.0. (https://mozilla.org/MPL/2.0/).
               Copyright (c) 2026 Carles Aubia Floresví - HIX Server Project
 -----------------------------------------------------------*/

#DEFINE HIX_LOG_MODULE HIX_MOD_CONFIG

#INCLUDE "hix_logger.ch"
#INCLUDE "hbdyn.ch"

STATIC s_hKeys    := { => }
// [A11] Source tag per slot: "user" | "config" | "disk" | "generated".
// Parallel hash to keep HIX_KeysAsHash() return shape stable.
STATIC s_hSources := { => }
// [A11] Override for the persistence file path. Used by HIX_KeysFileForTest
// to isolate tests from the real .hix-keys.json in cwd.
STATIC s_cFileOverride := ""
// [A11] Core slots that are auto-generated and persisted to disk.
STATIC s_aCoreSlots := { "csrf", "jwt", "session", "token", "resource" }
// [Instinct #2] Last persist outcome. .T. after a successful write, .F. if
// aborted (path in webroot, filter emptied the hash, IO failure…). Readable
// via HIX_KeysPersistOk() so callers log the truth, not the intent.
STATIC s_lPersistOk  := .T.
// [Instinct #2] Set when _HixKeysLoadFromDisk sees a file that exists but
// fails to parse. Unlike a missing file this must NOT silently regenerate
// in production: HIX_KEYS_ON_CORRUPT=abort honours it as fail-closed.
STATIC s_lDiskCorrupt := .F.
// [Instinct #2] One-shot warning on Windows that the file sits with
// inherited ACL. Emitted once per process to avoid spamming the log.
STATIC s_lWinAclWarned := .F.
// [Instinct #2] Cached handle to kernel32.dll for atomic rename on Win.
STATIC s_pKernel32    := NIL

#define MOVEFILE_REPLACE_EXISTING  0x1
#define MOVEFILE_WRITE_THROUGH     0x8

INIT PROCEDURE _HixKeysGlobalInit()
#if defined( __PLATFORM__WINDOWS )
   s_pKernel32 := hb_LibLoad( "kernel32.dll" )
#endif
RETURN

// ============================================================
// [Instinct 2.6.4 #1] Apply POSIX 0600 to a file. Harbour's
// hb_FSetAttr interprets its second argument as HB_FA_* flags,
// not a raw POSIX mode — passing literal 0600 (= decimal 600)
// generates a bogus mode on Linux. This wrapper calls chmod(2)
// directly with S_IRUSR | S_IWUSR. On Windows it is a no-op
// returning .T. (the directory ACL governs readability; see
// one-shot warning in _HixKeysPersistToDisk).
// ============================================================
#pragma BEGINDUMP
#include "hbapi.h"
#if ! defined( HB_OS_WIN )
#include <sys/stat.h>
#endif

HB_FUNC( HIX_KEYSCHMOD600 )
{
#if defined( HB_OS_WIN )
   hb_retl( HB_TRUE );
#else
   const char * pszFile = hb_parc( 1 );
   if( pszFile == NULL )
   {
      hb_retl( HB_FALSE );
      return;
   }
   hb_retl( chmod( pszFile, S_IRUSR | S_IWUSR ) == 0 );
#endif
}
#pragma ENDDUMP

// ============================================================
// HIX_KeySet — store or override a named key.
// Call from Main() before oSrv:Start() in standalone deployments.
// ============================================================
FUNCTION HIX_KeySet( cName, cVal )

   s_hKeys[ cName ]    := cVal
   s_hSources[ cName ] := "user"

RETURN NIL

// ============================================================
// HIX_KeyGet — read a named key. Returns cDefault when absent.
// ============================================================
FUNCTION HIX_KeyGet( cName, cDefault )

   hb_default( @cDefault, "" )

RETURN hb_HGetDef( s_hKeys, cName, cDefault )

// ============================================================
// HIX_KeyExists — .T. if a key is in the store.
// ============================================================
FUNCTION HIX_KeyExists( cName )
RETURN hb_HHasKey( s_hKeys, cName )

// ============================================================
// HIX_KeysLoadFromAppConfig — resolve the key store.
//
// v2.5.6 precedence (A11 — disk persistence added):
//   1. HIX_KeySet()         -- call from Main() before Start()
//   2. config.json > "keys" -- loaded here, only when slot empty
//   3. .hix-keys.json       -- persistent store, slots not yet filled
//   4. generated in memory  -- CSPRNG (OpenSSL RAND_bytes); persisted
//                              to disk so restart keeps tokens valid.
//
// Returns the number of keys imported from config.json (not the
// total in the store — kept for backward compat with existing tests).
// ============================================================
FUNCTION HIX_KeysLoadFromAppConfig()

   LOCAL hKeys, cName, nCount := 0, nGen := 0, nDisk := 0

   hKeys := HIX_ConfigApp( "keys", NIL )

   IF HB_ISHASH( hKeys )

      FOR EACH cName IN hb_HKeys( hKeys )

         // v2.4.3 — never overwrite a key already set by HIX_KeySet.
         // Previously bootstrap pisaba el valor del usuario; eso convertía
         // config.json en autoridad (y arrastraba defaults publicados).
         IF hb_HHasKey( s_hKeys, cName ) .AND. ! Empty( s_hKeys[ cName ] )

            lw( "HIX_Keys: '" + cName + "' already set by HIX_KeySet — " + ;
                "config.json value ignored" )
            LOOP

         ENDIF

         s_hKeys[ cName ]    := hKeys[ cName ]
         s_hSources[ cName ] := "config"
         nCount++

         // Warn loudly when a key still carries the published default pattern.
         IF ValType( hKeys[ cName ] ) == "C" .AND. "H!x@" $ hKeys[ cName ]

            lw( "SECURITY: key '" + cName + "' uses a published default — " + ;
                "replace it in config.json > keys before deploying to production" )

         ENDIF

      NEXT

   ENDIF

   // [A11] Step 3 — pull any still-empty core slot from .hix-keys.json.
   nDisk := _HixKeysLoadFromDisk()

   // [Instinct #2 §3.4] If the file was found corrupt, fail-closed when
   // the operator asked for it. Default stays fail-open so dev loops
   // after `rm .hix-keys.json` keep working.
   IF s_lDiskCorrupt .AND. _HixKeysOnCorruptAbort()
      le( "HIX_Keys: corrupt store detected and HIX_KEYS_ON_CORRUPT=abort — " + ;
          "aborting key resolution. Core slots remain empty; engines refuse " + ;
          "to mint tokens until the file is fixed or removed." )
      RETURN nCount
   ENDIF

   // [A11] Step 4 — CSPRNG for any remaining empty core slot. Keys are
   // 256-bit (64 hex) from OpenSSL RAND_bytes, not time-based HMAC. After
   // generating, persist the full set so a restart keeps tokens valid.
   FOR EACH cName IN s_aCoreSlots

      IF Empty( hb_HGetDef( s_hKeys, cName, "" ) )

         s_hKeys[ cName ]    := _HixGenKey()
         s_hSources[ cName ] := "generated"
         nGen++

      ENDIF

   NEXT

   // [Instinct #2 §3.6] Persist returns .T./.F.; log the truth. Persist
   // also when nothing was generated but the disk had keys we re-loaded
   // — the file already exists, no rewrite needed in that case.
   IF nGen > 0

      IF _HixKeysPersistToDisk()
         lw( "HIX_Keys: " + hb_ntos( nGen ) + " key(s) generated and saved to " + ;
             _HixKeysFilePath() + " — add it to .gitignore and back up before " + ;
             "redeploying" )
      ELSE
         le( "HIX_Keys: " + hb_ntos( nGen ) + " key(s) generated but NOT persisted — " + ;
             "store is in-memory only; engines will mint tokens that die on restart. " + ;
             "Check HIX_KEYS_FILE is outside www/ and writable." )
      ENDIF

   ELSE
      // Nothing generated → persist step is a no-op but we still want
      // HIX_KeysPersistOk() to report truthfully. The flag defaults to
      // .T. so first-call-without-generation (common path when keys all
      // come from config.json) still reads as "ok, nothing to do".
      s_lPersistOk := .T.
   ENDIF

   l( "HIX_Keys: " + hb_ntos( nCount ) + " from config.json, " + ;
      hb_ntos( nDisk  ) + " from disk, " + ;
      hb_ntos( nGen   ) + " generated, " + ;
      hb_ntos( Len( s_hKeys ) ) + " in store" )

RETURN nCount

// ============================================================
// [Instinct #2 §3.4] Reads the operator preference: env takes
// priority over config.json > keys._on_corrupt. Default: fail-open
// (regenerate) so dev convenience is preserved.
// ============================================================
STATIC FUNCTION _HixKeysOnCorruptAbort()

   LOCAL cEnv := hb_GetEnv( "HIX_KEYS_ON_CORRUPT" )
   LOCAL hKeys, cPolicy

   IF ! Empty( cEnv )
      RETURN Lower( AllTrim( cEnv ) ) == "abort"
   ENDIF

   hKeys := HIX_ConfigApp( "keys", NIL )
   IF HB_ISHASH( hKeys )
      cPolicy := hb_HGetDef( hKeys, "_on_corrupt", "" )
      IF HB_ISSTRING( cPolicy )
         RETURN Lower( AllTrim( cPolicy ) ) == "abort"
      ENDIF
   ENDIF

RETURN .F.

// ============================================================
// _HixGenKey — 256-bit crypto-strong key (64 hex). Uses OpenSSL
// RAND_bytes via HIX_RandHex. Returns "" if libcrypto unavailable
// — caller keeps the slot empty, engines refuse to mint tokens.
// NEVER falls back to a time-based HMAC (that was the A11 bug).
// ============================================================
STATIC FUNCTION _HixGenKey()

   LOCAL cKey := HIX_RandHex( 32 )

   IF cKey == NIL
      le( "HIX_Keys: CSPRNG unavailable (libcrypto not loaded) — cannot " + ;
          "mint secure key. Install OpenSSL or populate config.json > keys" )
      RETURN ""
   ENDIF

RETURN cKey

// ============================================================
// [A11] Persistence — .hix-keys.json in cwd (or env/test override).
// Format: JSON hash with _generated_at, _version and the five core
// slots (csrf, jwt, session, token, resource). Never placed inside
// www/ — the audit mitigation requires "outside the web root".
// ============================================================
STATIC FUNCTION _HixKeysFilePath()

   LOCAL cEnv

   IF ! Empty( s_cFileOverride )
      RETURN s_cFileOverride
   ENDIF

   cEnv := hb_GetEnv( "HIX_KEYS_FILE" )
   IF ! Empty( cEnv )
      RETURN cEnv
   ENDIF

RETURN ".hix-keys.json"

// ============================================================
// [Instinct #2] Returns .T. if cFile resolves under <cwd>/www or
// <hb_DirBase>/www — the server's public root. Keys MUST NOT live
// there (they would be served over HTTP by a missing route or by a
// future static-root misconfig).
// ============================================================
STATIC FUNCTION _HixKeysPathInsideWebroot( cFile )

   LOCAL cAbs, cRootCwd, cRootBase, cRootCfg, cCwd, cConfigRoot

   IF Empty( cFile )
      RETURN .F.
   ENDIF

   // Build an absolute path for cFile. If it's already absolute (contains
   // ':' on Windows or starts with '/' on POSIX), use it as-is; otherwise
   // anchor it to the current working directory.
   IF _HixKeysIsAbsolute( cFile )
      cAbs := cFile
   ELSE
      cCwd := hb_cwd()
      IF Right( cCwd, 1 ) != hb_ps()
         cCwd += hb_ps()
      ENDIF
      cAbs := cCwd + cFile
   ENDIF

   cAbs      := hb_PathNormalize( hb_DirSepToOS( cAbs ) )
   cRootCwd  := hb_PathNormalize( hb_DirSepToOS( ;
                   iif( Empty( cCwd ), hb_cwd() + hb_ps(), cCwd ) + "www" + hb_ps() ) )
   cRootBase := hb_PathNormalize( hb_DirSepToOS( hb_DirBase() + "www" + hb_ps() ) )

   // [Instinct 2.6.4 #1] Third root: config.json > paths.root. The two
   // hardcoded "www" roots miss custom public dirs ("public/", "/var/www/...").
   // Guard against UConfig not being loaded yet (returns default "www").
   cConfigRoot := UConfig( "paths", "root", "www" )
   IF HB_ISSTRING( cConfigRoot ) .AND. ! Empty( cConfigRoot )
      IF ! _HixKeysIsAbsolute( cConfigRoot )
         cConfigRoot := iif( Empty( cCwd ), hb_cwd() + hb_ps(), cCwd ) + cConfigRoot
      ENDIF
      cRootCfg := hb_PathNormalize( hb_DirSepToOS( cConfigRoot + hb_ps() ) )
   ELSE
      cRootCfg := ""
   ENDIF

#if defined( __PLATFORM__WINDOWS )
   cAbs      := Lower( cAbs )
   cRootCwd  := Lower( cRootCwd  )
   cRootBase := Lower( cRootBase )
   cRootCfg  := Lower( cRootCfg  )
#endif

   IF Left( cAbs, Len( cRootCwd ) ) == cRootCwd .OR. ;
      Left( cAbs, Len( cRootBase ) ) == cRootBase
      RETURN .T.
   ENDIF

   IF ! Empty( cRootCfg ) .AND. Left( cAbs, Len( cRootCfg ) ) == cRootCfg
      RETURN .T.
   ENDIF

RETURN .F.

// ============================================================
// [Instinct #2] Lightweight "is cPath absolute?" check so we can
// avoid pulling hb_PathAbsolute (not available on every build).
// ============================================================
STATIC FUNCTION _HixKeysIsAbsolute( cPath )
#if defined( __PLATFORM__WINDOWS )
   // Drive-letter root (C:\…) or UNC (\\host\…).
   IF Len( cPath ) >= 3 .AND. SubStr( cPath, 2, 1 ) == ":" .AND. ;
      ( SubStr( cPath, 3, 1 ) == "\" .OR. SubStr( cPath, 3, 1 ) == "/" )
      RETURN .T.
   ENDIF
   IF Left( cPath, 2 ) == "\\" .OR. Left( cPath, 2 ) == "//"
      RETURN .T.
   ENDIF
RETURN .F.
#else
RETURN Left( cPath, 1 ) == "/"
#endif

STATIC FUNCTION _HixKeysLoadFromDisk()

   LOCAL cFile, cData, hDisk, cName, cVal, nCount := 0, oErr

   // Fresh load — clear any previous corruption flag so a reboot after
   // fixing the file is observable.
   s_lDiskCorrupt := .F.

   cFile := _HixKeysFilePath()

   IF ! File( cFile )
      RETURN 0
   ENDIF

   BEGIN SEQUENCE WITH {| oE | Break( oE ) }

      cData := hb_MemoRead( cFile )
      hDisk := hb_jsonDecode( cData )

   RECOVER USING oErr

      s_lDiskCorrupt := .T.
      le( "HIX_Keys: corrupt store '" + cFile + "' — " + oErr:description + ;
          " — HIX_KEYS_ON_CORRUPT=abort to fail-closed, otherwise will regenerate" )
      RETURN 0

   END SEQUENCE

   // [Instinct #2] hb_jsonDecode is lenient — it returns {=>} for things
   // like "{ garbage" or a plain non-hash scalar for primitive JSON. Treat
   // anything that doesn't look like a proper key store as corruption:
   //  - not a hash                → garbage
   //  - hash missing _version AND _generated_at → wrong shape (stale/trunc)
   IF ! HB_ISHASH( hDisk ) .OR. ;
      ( ! hb_HHasKey( hDisk, "_version" ) .AND. ;
        ! hb_HHasKey( hDisk, "_generated_at" ) )
      s_lDiskCorrupt := .T.
      le( "HIX_Keys: '" + cFile + "' is not a recognizable key store — " + ;
          "HIX_KEYS_ON_CORRUPT=abort to fail-closed, otherwise will regenerate" )
      RETURN 0
   ENDIF

   FOR EACH cName IN s_aCoreSlots

      IF ! Empty( hb_HGetDef( s_hKeys, cName, "" ) )
         LOOP   // already set by HIX_KeySet or config.json
      ENDIF

      cVal := hb_HGetDef( hDisk, cName, "" )

      IF HB_ISSTRING( cVal ) .AND. ! Empty( cVal )

         IF Len( cVal ) < 32
            lw( "HIX_Keys: '" + cName + "' from disk is shorter than 32 " + ;
                "chars — consider regenerating by deleting " + cFile )
         ENDIF

         s_hKeys[ cName ]    := cVal
         s_hSources[ cName ] := "disk"
         nCount++

      ENDIF

   NEXT

RETURN nCount

STATIC FUNCTION _HixKeysPersistToDisk()

   LOCAL cFile, cTmp, hOut, cName, cJson, cSrc, oErr
   LOCAL nSlots := 0
   LOCAL lOk    := .F.

   s_lPersistOk := .F.

   cFile := _HixKeysFilePath()
   cTmp  := cFile + ".tmp"

   // [Instinct #2 §3.5] Refuse to drop secrets inside the web root.
   IF _HixKeysPathInsideWebroot( cFile )
      le( "HIX_Keys: refusing to persist inside webroot — '" + cFile + ;
          "'. Move HIX_KEYS_FILE outside www/ or unset the override." )
      RETURN .F.
   ENDIF

   hOut := { => }
   hb_HSet( hOut, "_generated_at", hb_TSToStr( hb_DateTime() ) )
   hb_HSet( hOut, "_version",      1 )

   // [Instinct #2 §3.1] Only persist keys THIS process generated or
   // keys we already loaded from disk. Never leak user-injected secrets
   // (HIX_KeySet) or config.json values to disk — they already live in
   // the operator's secret store / config file.
   FOR EACH cName IN s_aCoreSlots
      IF Empty( hb_HGetDef( s_hKeys, cName, "" ) )
         LOOP
      ENDIF
      cSrc := hb_HGetDef( s_hSources, cName, "" )
      IF cSrc == "generated" .OR. cSrc == "disk"
         hOut[ cName ] := s_hKeys[ cName ]
         nSlots++
      ENDIF
   NEXT

   // Nothing worth writing — don't create the file at all.
   IF nSlots == 0
      l( "HIX_Keys: nothing to persist (all slots come from user/config)" )
      RETURN .F.
   ENDIF

   BEGIN SEQUENCE WITH {| oE | Break( oE ) }

      cJson := hb_jsonEncode( hOut, .T. )

      // [Instinct 2.6.4 #1] Check hb_MemoWrit return. On failure (disk
      // full, permission denied, path invalid), leave the existing cFile
      // untouched — do NOT proceed to rename, do NOT erase anything.
      IF ! hb_MemoWrit( cTmp, cJson )
         Break( ErrorNew( "HIX_Keys", 0, 0, "hb_MemoWrit", ;
                          "write failed for '" + cTmp + "' — original store preserved" ) )
      ENDIF

      // [Instinct #2 §3.2 / 2.6.4 #1] Apply POSIX 0600 to the TEMP file
      // before rename. Uses chmod(2) directly (not hb_FSetAttr which takes
      // HB_FA_* flags, not a POSIX mode). On Windows the call is a no-op.
      HIX_KeysChmod600( cTmp )

      // [Instinct #2 §3.3] Atomic rename-replace — no FErase window.
      IF ! _HixKeysAtomicRename( cTmp, cFile )
         Break( ErrorNew( "HIX_Keys", 0, 0, "_HixKeysAtomicRename", ;
                          "rename '" + cTmp + "' → '" + cFile + "' failed" ) )
      ENDIF

      lOk := .T.

   RECOVER USING oErr

      le( "HIX_Keys: persist failed — " + oErr:description )

   END SEQUENCE

   IF ! lOk
      IF File( cTmp )
         FErase( cTmp )
      ENDIF
      RETURN .F.
   ENDIF

#if ! defined( __PLATFORM__WINDOWS )
   // Belt-and-braces: some filesystems reset perms on rename across
   // mountpoints. Re-apply on the final name.
   HIX_KeysChmod600( cFile )
#else
   // Windows: file-level ACL is not changed from Harbour (no bindings).
   // Warn once per process so the operator knows the directory ACL
   // governs readability.
   IF ! s_lWinAclWarned
      lw( "HIX_Keys: '" + cFile + "' permissions follow parent directory " + ;
          "ACL on Windows. Restrict the directory or move the file to a " + ;
          "location only the service account can read." )
      s_lWinAclWarned := .T.
   ENDIF
#endif

   s_lPersistOk := .T.

RETURN .T.

// ============================================================
// [Instinct #2 §3.3] Atomic rename-replace cross-platform.
//   Windows: MoveFileExA(src, dst, REPLACE_EXISTING|WRITE_THROUGH)
//   POSIX:   rename(2) replaces atomically.
// Separate helper (not shared with _HixAtomicRename in hix_config.prg
// because that one is file-static). Keep this one close to the only
// caller that needs it.
// ============================================================
STATIC FUNCTION _HixKeysAtomicRename( cSrc, cDst )

#if defined( __PLATFORM__WINDOWS )
   LOCAL nRc

   IF s_pKernel32 != NIL
      nRc := hb_DynCall( { "MoveFileExA", s_pKernel32, ;
                           hb_bitOr( HB_DYN_CTYPE_INT, HB_DYN_CALLCONV_STDCALL ), ;
                           HB_DYN_CTYPE_CHAR_PTR, HB_DYN_CTYPE_CHAR_PTR, HB_DYN_CTYPE_INT }, ;
                         cSrc, cDst, ;
                         hb_bitOr( MOVEFILE_REPLACE_EXISTING, MOVEFILE_WRITE_THROUGH ) )
      RETURN hb_bitAnd( nRc, 0xFF ) != 0
   ENDIF

   // Fallback for environments without kernel32 (should not happen on
   // Windows but keeps the function total): best-effort delete+rename.
   IF File( cDst ) ; FErase( cDst ) ; ENDIF
RETURN FRename( cSrc, cDst ) == 0
#else
RETURN FRename( cSrc, cDst ) == 0
#endif

// ============================================================
// HIX_KeysAsHash — returns a hash with the key NAMES only
// (values masked). Safe for logging / monitor endpoints.
// ============================================================
FUNCTION HIX_KeysAsHash()

   LOCAL hOut := { => }
   LOCAL cName, cVal

   FOR EACH cName IN hb_HKeys( s_hKeys )

      cVal := s_hKeys[ cName ]

      IF ValType( cVal ) == "C" .AND. Len( cVal ) > 4

         hOut[ cName ] := Left( cVal, 2 ) + "***" + Right( cVal, 2 )
      ELSE
         hOut[ cName ] := "***"

      ENDIF

   NEXT

RETURN hOut

// ============================================================
// HIX_KeysReset — clear the store. Test-only helper.
// ============================================================
FUNCTION HIX_KeysReset()

   s_hKeys    := { => }
   s_hSources := { => }

RETURN NIL

// ============================================================
// [A11] HIX_KeysSources — source tag per slot (user | config | disk |
// generated). Safe for logs and monitor endpoints: tells you WHERE a
// key came from without revealing the value.
// ============================================================
FUNCTION HIX_KeysSources()
RETURN hb_HClone( s_hSources )

// ============================================================
// [Instinct #2 §3.6] HIX_KeysPersistOk — .T. iff the last
// HIX_KeysLoadFromAppConfig() successfully persisted every key it
// generated (or had nothing to persist). .F. means the in-memory
// store contains secrets that WILL die on restart.
// ============================================================
FUNCTION HIX_KeysPersistOk()
RETURN s_lPersistOk

// ============================================================
// [Instinct #2 §3.4] HIX_KeysDiskCorrupt — .T. iff the last load
// found an existing .hix-keys.json that failed to parse. Combine
// with HIX_KEYS_ON_CORRUPT=abort to fail-closed on prod boot.
// ============================================================
FUNCTION HIX_KeysDiskCorrupt()
RETURN s_lDiskCorrupt

// ============================================================
// [A11] HIX_KeysFileForTest — override the persistence file path.
// Pass "" to clear the override. Test-only helper.
// ============================================================
FUNCTION HIX_KeysFileForTest( cPath )

   IF HB_ISSTRING( cPath )
      s_cFileOverride := cPath
   ENDIF

RETURN s_cFileOverride

// [A4] Test hook — snapshot/restore completo del store para que los tests
// que llaman HIX_KeysReset no contaminen a los que vienen después.
FUNCTION HIX_KeysSnapshotForTest()
RETURN { "keys" => hb_HClone( s_hKeys ), "sources" => hb_HClone( s_hSources ) }

FUNCTION HIX_KeysRestoreForTest( hSnapshot )
   IF HB_ISHASH( hSnapshot )
      // v2.5.6 — hashes with "keys"/"sources" OR legacy flat-hash snapshots.
      IF hb_HHasKey( hSnapshot, "keys" ) .AND. hb_HHasKey( hSnapshot, "sources" )
         s_hKeys    := hb_HClone( hSnapshot[ "keys"    ] )
         s_hSources := hb_HClone( hSnapshot[ "sources" ] )
      ELSE
         s_hKeys    := hb_HClone( hSnapshot )
         s_hSources := { => }
      ENDIF
   ENDIF
RETURN NIL

// ============================================================
// [Instinct #3] HIX_KeyUsable — predicate used by JWT, Token and
// CSRF engines before any HMAC call. Rejects NIL, non-strings,
// empty strings and whitespace-only strings. Never logs; pure.
// Centralises the rule so a new engine cannot forget it.
// ============================================================
FUNCTION HIX_KeyUsable( cKey )
RETURN HB_ISSTRING( cKey ) .AND. Len( AllTrim( cKey ) ) > 0
