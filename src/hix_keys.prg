/*-----------------------------------------------------------
  File ......: hix_keys.prg
  Author.....: Carles Aubia Floresvi (Charly 9000)
  Created....: 2026-05-29
  Modified...: 2026-07-14
  Description: In-memory named key store — single source for every
               HIX engine that needs a secret (JWT, session, token,
               CSRF, resource, future DB creds).

               Loads keys from config.json > "keys" section (hixstyle)
               or from user code via HIX_KeySet (standalone).
               Engines read via HIX_KeyGet — never care about origin.
  License....: This Source Code Form is subject to the terms of the
               Mozilla Public License, v. 2.0. (https://mozilla.org/MPL/2.0/).
               Copyright (c) 2026 Carles Aubia Floresví - HIX Server Project
 -----------------------------------------------------------*/

#DEFINE HIX_LOG_MODULE HIX_MOD_CONFIG

#INCLUDE "hix_logger.ch"

STATIC s_hKeys    := { => }
// [A11] Source tag per slot: "user" | "config" | "disk" | "generated".
// Parallel hash to keep HIX_KeysAsHash() return shape stable.
STATIC s_hSources := { => }
// [A11] Override for the persistence file path. Used by HIX_KeysFileForTest
// to isolate tests from the real .hix-keys.json in cwd.
STATIC s_cFileOverride := ""
// [A11] Core slots that are auto-generated and persisted to disk.
STATIC s_aCoreSlots := { "csrf", "jwt", "session", "token", "resource" }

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

   IF nGen > 0

      _HixKeysPersistToDisk()

      lw( "HIX_Keys: " + hb_ntos( nGen ) + " key(s) generated and saved to " + ;
          _HixKeysFilePath() + " — add it to .gitignore and back up before " + ;
          "redeploying" )

   ENDIF

   l( "HIX_Keys: " + hb_ntos( nCount ) + " from config.json, " + ;
      hb_ntos( nDisk  ) + " from disk, " + ;
      hb_ntos( nGen   ) + " generated, " + ;
      hb_ntos( Len( s_hKeys ) ) + " in store" )

RETURN nCount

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

STATIC FUNCTION _HixKeysLoadFromDisk()

   LOCAL cFile, cData, hDisk, cName, cVal, nCount := 0, oErr

   cFile := _HixKeysFilePath()

   IF ! File( cFile )
      RETURN 0
   ENDIF

   BEGIN SEQUENCE WITH {| oE | Break( oE ) }

      cData := hb_MemoRead( cFile )
      hDisk := hb_jsonDecode( cData )

   RECOVER USING oErr

      lw( "HIX_Keys: unable to read '" + cFile + "' — " + oErr:description + ;
          " — will regenerate" )
      RETURN 0

   END SEQUENCE

   IF ! HB_ISHASH( hDisk )
      lw( "HIX_Keys: '" + cFile + "' is not a JSON object — will regenerate" )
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

   LOCAL cFile, cTmp, hOut, cName, cJson, oErr
   LOCAL lOk := .F.

   cFile := _HixKeysFilePath()
   cTmp  := cFile + ".tmp"

   hOut := { => }
   hb_HSet( hOut, "_generated_at", hb_TSToStr( hb_DateTime() ) )
   hb_HSet( hOut, "_version",      1 )

   FOR EACH cName IN s_aCoreSlots
      IF ! Empty( hb_HGetDef( s_hKeys, cName, "" ) )
         hOut[ cName ] := s_hKeys[ cName ]
      ENDIF
   NEXT

   BEGIN SEQUENCE WITH {| oE | Break( oE ) }

      cJson := hb_jsonEncode( hOut, .T. )
      hb_MemoWrit( cTmp, cJson )

      IF File( cFile )
         FErase( cFile )
      ENDIF

      FRename( cTmp, cFile )
      lOk := .T.

   RECOVER USING oErr

      le( "HIX_Keys: persist failed — " + oErr:description )

   END SEQUENCE

   IF ! lOk .AND. File( cTmp )
      FErase( cTmp )
      RETURN NIL
   ENDIF

   // Owner-only on POSIX. hb_FSetAttr maps numeric mode → chmod on Unix.
   // On Windows it maps to attributes (R/H/S/A) which don't mirror 0600;
   // skip with a warn so the operator knows ACLs are their responsibility.
#ifdef __PLATFORM__WINDOWS
   // no-op — Windows ACL not forced by v1
#else
   hb_FSetAttr( cFile, 0600 )
#endif

RETURN NIL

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
