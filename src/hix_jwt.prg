/*-----------------------------------------------------------
  File ......: hix_jwt.prg
  Author.....: Charly 9000
  Created....: 2026-07-14
  Modified...: 2026-07-14
  Version....: 1.0.0
  Description: JWT HS256 engine — token encode/validate and shared
               config (signing key + default expiry). Pure functions,
               no router or middleware dependencies.
  Usage      : HIX_MwJwtSetup( "my-secret", 3600 )
               cToken := HIX_JwtEncode( { "user_id" => "42" } )
               hPayload := HIX_JwtValidate( cToken )
  Notes      : The MW layer (src/mw/hix_mw_jwt.prg) consumes this
               engine. Getters HIX_JwtDefaultKey/Exp expose the
               STATIC config to callers outside this file.
  License....: This Source Code Form is subject to the terms of the
               Mozilla Public License, v. 2.0. (https://mozilla.org/MPL/2.0/).
               Copyright (c) 2026 Carles Aubia Floresví - HIX Server Project
 -----------------------------------------------------------*/

#DEFINE HIX_LOG_MODULE HIX_MOD_APP

#INCLUDE "hix_logger.ch"
#INCLUDE "hix_const.ch"

STATIC s_nJwtExpSec  := 3600
STATIC s_cJwtAud    := ""
STATIC s_nJwtLeeway := 0
// [H2] Hard cap on exp distance from iat. Default 24h — a JWT that claims
// exp=iat+10y would otherwise never expire. Pass 0 via HIX_MwJwtSetup to
// disable the cap (not recommended; used by legacy tests that forge
// long-lived tokens).
STATIC s_nJwtMaxExp := 86400
// [Instinct #3] Flag used by the startup guard to know if this engine
// is wired up (Setup called at least once).
STATIC s_lJwtConfigured := .F.

// ============================================================
// HIX_MwJwtSetup — set signing key and default expiry seconds.
// Call before oSrv:Start(). Key goes through the shared HIX_Keys
// store ("jwt") so any deployment style (hixstyle / standalone)
// can override it.
// ============================================================
PROCEDURE HIX_MwJwtSetup( cKey, nExpSecs, cAud, nLeeway, nMaxExp )

   IF ValType( cKey     ) == "C" .AND. ! Empty( cKey     ) ; HIX_KeySet( "jwt", cKey ) ; ENDIF

   IF ValType( nExpSecs ) == "N" .AND. nExpSecs > 0        ; s_nJwtExpSec  := nExpSecs  ; ENDIF

   IF ValType( cAud     ) == "C"                           ; s_cJwtAud    := cAud       ; ENDIF

   IF ValType( nLeeway  ) == "N" .AND. nLeeway  >= 0       ; s_nJwtLeeway := nLeeway    ; ENDIF

   IF ValType( nMaxExp  ) == "N" .AND. nMaxExp  >= 0       ; s_nJwtMaxExp := nMaxExp    ; ENDIF

   s_lJwtConfigured := .T.

RETURN

// [Instinct #3] HIX_MwJwtConfigured — .T. if HIX_MwJwtSetup was called
// at least once in this process. Used by the startup guard.
FUNCTION HIX_MwJwtConfigured()
RETURN s_lJwtConfigured

// ============================================================
// HIX_JwtDefaultKey / HIX_JwtDefaultExp — used by the MW layer.
// Key is delegated to the shared store; expiry stays module-local.
// ============================================================
// [C2] No fallback — a published default lets anyone sign HS256 tokens
// for a misconfigured instance. Return "" so HIX_JwtEncode/Validate
// surface the misconfiguration instead of silently signing with a
// public secret.
FUNCTION HIX_JwtDefaultKey()
RETURN HIX_KeyGet( "jwt", "" )

FUNCTION HIX_JwtDefaultExp()
RETURN s_nJwtExpSec

FUNCTION HIX_JwtAud()
RETURN s_cJwtAud

FUNCTION HIX_JwtLeeway()
RETURN s_nJwtLeeway

FUNCTION HIX_JwtMaxExp()
RETURN s_nJwtMaxExp

// ============================================================
// HIX_MwJwtConfig -- returns current JWT configuration hash.
// Used by tests and diagnostics.
// ============================================================
// [C2] Never surface the raw key. Diagnostics get a boolean telling
// the operator whether a key is wired up — enough to detect a missing
// HIX_KeySet() in the deployment, zero exfil surface.
FUNCTION HIX_MwJwtConfig()
RETURN { ;
   "exp"     => s_nJwtExpSec,                    ;
   "key_set" => ! Empty( HIX_JwtDefaultKey() ),  ;
   "aud"     => s_cJwtAud,                       ;
   "leeway"  => s_nJwtLeeway,                    ;
   "max_exp" => s_nJwtMaxExp }

// ============================================================
// HIX_JwtEncode — builds a signed JWT from a data hash.
// hData   : payload fields (will be merged with iss/iat/exp)
// cKey    : signing key (default: global key from Setup)
// nExpSecs: expiry in seconds (default: global from Setup)
// ============================================================
FUNCTION HIX_JwtEncode( hData, cKey, nExpSecs )

   LOCAL cHeader, cPayload, cSign, nNow, hPayload

   // [Instinct #3] Resolve default only when the argument was omitted
   // (NIL). Any explicit value — including "" — reaches HIX_KeyUsable()
   // for validation. hb_default replaced NIL only, so "" would have
   // slipped through to HMAC.
   IF cKey == NIL ; cKey := HIX_JwtDefaultKey() ; ENDIF

   IF ! HIX_KeyUsable( cKey )
      le( "HIX_JwtEncode: JWT signing key absent, empty or invalid" )
      RETURN NIL
   ENDIF

   hb_default( @nExpSecs, s_nJwtExpSec        )

   nNow    := Int( hb_TToSec( hb_DateTime() ) )
   cHeader := _HixB64Url( hb_jsonEncode( { "typ" => "JWT", "alg" => "HS256" } ) )

   hPayload        := iif( ValType( hData ) == "H", hb_HClone( hData ), { => } )
   hPayload[ "iss" ] := "HIX"
   hPayload[ "iat" ] := nNow
   hPayload[ "exp" ] := iif( nExpSecs > 0, nNow + nExpSecs, nNow - 1 )

   cPayload := _HixB64Url( hb_jsonEncode( hPayload ) )
   cSign    := _HixJwtSign( cHeader, cPayload, cKey )

RETURN cHeader + "." + cPayload + "." + cSign

// ============================================================
// HIX_JwtEncodeCustom — signs hClaims as-is (no iss/iat/exp injected).
// For tests that need valid-signature tokens with controlled claims.
// Not intended for production use.
// ============================================================
FUNCTION HIX_JwtEncodeCustom( hClaims, cKey )

   LOCAL cHeader, cPayload, cSign

   // [Instinct #3] Default only when omitted; validate explicitly.
   IF cKey == NIL ; cKey := HIX_JwtDefaultKey() ; ENDIF

   IF ! HIX_KeyUsable( cKey )
      le( "HIX_JwtEncodeCustom: JWT signing key absent, empty or invalid" )
      RETURN NIL
   ENDIF

   cHeader  := _HixB64Url( hb_jsonEncode( { "typ" => "JWT", "alg" => "HS256" } ) )
   cPayload := _HixB64Url( hb_jsonEncode( iif( ValType( hClaims ) == "H", hClaims, { => } ) ) )
   cSign    := _HixJwtSign( cHeader, cPayload, cKey )

RETURN cHeader + "." + cPayload + "." + cSign

// ============================================================
// HIX_JwtValidate — parses and verifies a JWT string.
// Returns the payload hash on success, NIL if invalid/expired.
// ============================================================
FUNCTION HIX_JwtValidate( cToken, cKey )

   LOCAL aPartes, cHeader, cPayload, cSign, cNewSign
   LOCAL hPayload, nExp, nIat, nNow

   // [Instinct #3] Default only when omitted; reject empty/invalid.
   IF cKey == NIL ; cKey := HIX_JwtDefaultKey() ; ENDIF

   IF ! HIX_KeyUsable( cKey )
      le( "HIX_JwtValidate: JWT signing key absent, empty or invalid" )
      RETURN NIL
   ENDIF

   IF ValType( cToken ) <> "C" .OR. Empty( cToken )

      RETURN NIL

   ENDIF

   aPartes := hb_ATokens( cToken, "." )

   IF Len( aPartes ) <> 3

      RETURN NIL

   ENDIF

   cHeader  := aPartes[ 1 ]
   cPayload := aPartes[ 2 ]
   cSign    := aPartes[ 3 ]

   // Reject any token whose header declares an algorithm other than HS256.
   // Closes alg=none and algorithm-confusion attacks (A1.09).
   IF ! _HixJwtAlgAllowed( cHeader )

      RETURN NIL

   ENDIF

   cNewSign := _HixJwtSign( cHeader, cPayload, cKey )

   IF ! _HixConstantEq( cSign, cNewSign )

      RETURN NIL

   ENDIF

   hPayload := hb_jsonDecode( _HixB64UrlDecode( cPayload ) )

   IF ValType( hPayload ) <> "H"

      RETURN NIL

   ENDIF

   // iss must be "HIX" (A1.10).
   IF hb_HGetDef( hPayload, "iss", "" ) != "HIX"

      RETURN NIL

   ENDIF

   nNow := Int( hb_TToSec( hb_DateTime() ) )

   // iat must be present, numeric, non-negative, and not in the future beyond leeway (A1.10).
   nIat := hb_HGetDef( hPayload, "iat", -1 )

   IF ValType( nIat ) != "N" .OR. nIat < 0 .OR. nIat > nNow + s_nJwtLeeway

      RETURN NIL

   ENDIF

   // [H2] exp must be present, numeric and > 0. Missing / zero / negative
   // previously fell into "no expiry check" — accepting eternal tokens.
   nExp := hb_HGetDef( hPayload, "exp", NIL )

   IF ValType( nExp ) != "N" .OR. nExp <= 0

      RETURN NIL

   ENDIF

   // Expiry window — reject if expired beyond leeway (A1.10 adds leeway window).
   IF nNow > nExp + s_nJwtLeeway

      RETURN NIL

   ENDIF

   // [H2] Hard cap: reject tokens that claim exp far beyond iat. Prevents
   // a leaked token from being valid for years. s_nJwtMaxExp == 0 disables
   // the cap (opt-out for legacy forged tokens in tests).
   IF s_nJwtMaxExp > 0 .AND. nExp - nIat > s_nJwtMaxExp + s_nJwtLeeway

      RETURN NIL

   ENDIF

   // aud: only enforced when configured (A1.10).
   IF ! Empty( s_cJwtAud ) .AND. hb_HGetDef( hPayload, "aud", "" ) != s_cJwtAud

      RETURN NIL

   ENDIF

RETURN hPayload

// ---- private helpers ----

// Returns .T. only when the decoded header declares alg=HS256 (exact,
// case-insensitive). Rejects alg=none, alg=RS256, missing alg field,
// or headers that cannot be decoded/parsed as JSON (A1.09).
STATIC FUNCTION _HixJwtAlgAllowed( cHeader )

   LOCAL hHdr := hb_jsonDecode( _HixB64UrlDecode( cHeader ) )

RETURN ValType( hHdr ) == "H" .AND. ;
       Upper( hb_HGetDef( hHdr, "alg", "" ) ) == "HS256"

// Public wrapper — test hook only. Not part of the public API.
FUNCTION HIX_JwtAlgAllowed( cHeader )
RETURN _HixJwtAlgAllowed( cHeader )

// [A4.14] Delegación a HIX_ConstantEq (hix_helpers.prg) — implementación
// compartida con hix_token.prg. La función local queda como alias interno
// por si algún inline futuro la referencia desde este módulo.
STATIC FUNCTION _HixConstantEq( cA, cB )
RETURN HIX_ConstantEq( cA, cB )

// Public wrapper — kept for backward-compat and unit tests.
FUNCTION HIX_JwtConstantEq( cA, cB )
RETURN HIX_ConstantEq( cA, cB )

STATIC FUNCTION _HixB64Url( cStr )

   LOCAL c := hb_base64Encode( cStr )

RETURN hb_StrReplace( c, "+/=", { "-", "_", "" } )

STATIC FUNCTION _HixB64UrlDecode( cStr )

   LOCAL c := hb_StrReplace( cStr, "-_", "+/" )

   DO CASE

      CASE Len( c ) % 4 == 2 ; c += "=="
      CASE Len( c ) % 4 == 3 ; c += "="

   ENDCASE

RETURN hb_base64Decode( c )

STATIC FUNCTION _HixJwtSign( cHeader, cPayload, cKey )

   LOCAL cHex, cRaw, nX, nN

   // [Instinct #3] Defensive — callers already validate but a future
   // caller must never reach HMAC with an unusable key.
   IF ! HIX_KeyUsable( cKey )
      le( "_HixJwtSign: empty/invalid key — signature aborted" )
      RETURN ""
   ENDIF

   cHex := Upper( hb_HMAC_SHA256( cHeader + "." + cPayload, cKey ) )
   cRaw := ""

   FOR nX := 1 TO Len( cHex ) STEP 2

      nN   := ( At( SubStr( cHex, nX, 1 ), "0123456789ABCDEF" ) - 1 ) * 16
      nN   += At( SubStr( cHex, nX + 1, 1 ), "0123456789ABCDEF" ) - 1
      cRaw += Chr( nN )

   NEXT

RETURN _HixB64Url( cRaw )
