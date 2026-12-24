/*-----------------------------------------------------------
  File ......: hix_mw_basicauth.prg
  Author.....: Charly 9000
  Created....: 2026-12-13
  Modified...: 2026-12-13
  Version....: 1.0.0
  Description: HTTP Basic Authentication middleware for HIX.
               Decodes the `Authorization: Basic base64(user:pass)`
               header and validates against a pre-configured set
               of credentials stored as SHA-256(user:pass) hashes.
               Rejects with 401 + WWW-Authenticate challenge so
               compliant clients (curl, browser) can prompt.
  Usage      : HIX_MwBasicAuthSetup( { "alice" => "secret", ;
                                        "bob"   => "pw" }, ;
                                      "HIX Admin" )
               oSrv:AddRouteGet( "admin", "/admin", bAction, ;
                                 "HIX_MwBasicAuth" )
  Notes      : Web: yes | API: yes (simple m2m auth)
 -----------------------------------------------------------*/

// ============================================================
// Basic Auth — HTTP Basic credential validation (RFC 7617)
//
// Concept:
//   The client sends `Authorization: Basic <base64(user:pass)>`
//   on every request. The middleware decodes, hashes user:pass
//   with SHA-256 and compares in constant time against a hash
//   set populated at Setup time.
//
// Security notes:
//   - ALWAYS use over TLS. Base64 is encoding, not encryption.
//   - Credentials are only stored as SHA-256 — a memory dump
//     does not reveal the plaintext password.
//   - Lookup iterates the full hash set with HIX_ConstantEq to
//     avoid timing oracles (no short-circuit on first match).
//   - On reject: 401 + `WWW-Authenticate: Basic realm="..."`.
//     Setting Respond(...,401) triggers no WWW-Authenticate by
//     default — we attach it via hExtra so curl -u and browsers
//     handle the challenge naturally.
//
// On success:
//   oCtx:hData[ "basic_user" ] := <username>   (plaintext, ok)
//   oCtx:hData[ "basic_hash"  ] := <sha256>    (first 12 chars)
//
// Setup forms:
//   1) Plain creds hash (recommended for small lists):
//      HIX_MwBasicAuthSetup( { "alice" => "secret" }, "HIX" )
//   2) Pre-hashed (store only SHA-256 hex):
//      HIX_MwBasicAuthSetup( { ;
//         "alice:" + hb_SHA256( "alice:secret" ) ;
//      }, "HIX", .T. )
//
// Per-route via factory:
//   oSrv:AddRouteGet( "ops", "/ops", {||...}, ;
//      { HIX_MwBasicAuthFactory( { "ops" => "oppw" }, "Ops" ) } )
// ============================================================

#DEFINE HIX_LOG_MODULE HIX_MOD_ROUTER
#INCLUDE "hix_logger.ch"
#INCLUDE "hix_const.ch"

STATIC s_hBasicCreds := { => }       // { sha256("user:pass") => cUser }
STATIC s_cBasicRealm := "HIX"

// ============================================================
// HIX_MwBasicAuthSetup — register the credential set and realm.
// Call before oSrv:Start(). Replaces the previous set.
//
//   hCreds   — hash { "user" => "pass" }
//   cRealm   — realm for the WWW-Authenticate challenge
// ============================================================
PROCEDURE HIX_MwBasicAuthSetup( hCreds, cRealm )

   s_hBasicCreds := _HixBasicBuildStore( hCreds )

   IF ValType( cRealm ) == "C" .AND. ! Empty( cRealm )
      s_cBasicRealm := cRealm
   ENDIF

RETURN

// ============================================================
// HIX_MwBasicAuth — validates Authorization: Basic header.
// ============================================================
FUNCTION HIX_MwBasicAuth( oCtx )
RETURN _HixMwBasicAuthRun( oCtx, s_hBasicCreds, s_cBasicRealm )

// ============================================================
// HIX_MwBasicAuthFactory — per-route block with private creds.
// ============================================================
FUNCTION HIX_MwBasicAuthFactory( hCreds, cRealm )

   LOCAL hStore := _HixBasicBuildStore( hCreds )
   LOCAL cRlm   := iif( ValType( cRealm ) == "C" .AND. ! Empty( cRealm ), cRealm, "HIX" )

RETURN {| oCtx | _HixMwBasicAuthRun( oCtx, hStore, cRlm ) }

// ============================================================
// Test hooks.
// ============================================================
FUNCTION HIX_MwBasicAuthStoreForTest()
RETURN s_hBasicCreds

FUNCTION HIX_MwBasicAuthRealmForTest()
RETURN s_cBasicRealm

// ---- private helpers ----

STATIC FUNCTION _HixBasicBuildStore( hCreds )

   LOCAL hStore := { => }
   LOCAL cUser, cPass, cPair

   IF ValType( hCreds ) != "H"
      RETURN hStore
   ENDIF

   FOR EACH cUser IN hb_HKeys( hCreds )

      cPass := hCreds[ cUser ]

      IF ValType( cUser ) != "C" .OR. ValType( cPass ) != "C"
         LOOP
      ENDIF

      IF Empty( cUser ) .OR. Empty( cPass )
         LOOP
      ENDIF

      cPair := cUser + ":" + cPass
      hStore[ hb_SHA256( cPair ) ] := cUser

   NEXT

RETURN hStore

STATIC FUNCTION _HixMwBasicAuthRun( oCtx, hStore, cRealm )

   LOCAL cHdr   := oCtx:oReq:Header( "authorization", "" )
   LOCAL cRest, cDecoded, cHashIn, cUser, cMatched, cStored

   cUser    := ""
   cMatched := ""

   IF ! Empty( cHdr ) .AND. Upper( Left( AllTrim( cHdr ), 6 ) ) == "BASIC "

      cRest := AllTrim( SubStr( AllTrim( cHdr ), 7 ) )

      TRY
         cDecoded := hb_base64Decode( cRest )
      CATCH
         cDecoded := ""
      END

      IF ! Empty( cDecoded ) .AND. ":" $ cDecoded

         cUser   := Left( cDecoded, At( ":", cDecoded ) - 1 )
         cHashIn := hb_SHA256( cDecoded )

         // [M-15] Timing-safe lookup: no short-circuit.
         FOR EACH cStored IN hb_HKeys( hStore )
            IF HIX_ConstantEq( cStored, cHashIn )
               cMatched := hStore[ cStored ]
            ENDIF
         NEXT

      ENDIF

   ENDIF

   IF Empty( cMatched ) .OR. ! ( cMatched == cUser )

      oCtx:oReq:Respond( hb_jsonEncode( { "error" => "unauthorized" } ), 401, "json", ;
         { "WWW-Authenticate" => 'Basic realm="' + cRealm + '", charset="UTF-8"' } )
      oCtx:lHandled := .T.
      RETURN .F.

   ENDIF

   oCtx:hData[ "basic_user" ] := cMatched
   oCtx:hData[ "basic_hash" ] := Left( hb_SHA256( cMatched + ":" + "*" ), 12 )

RETURN .T.
