/*-----------------------------------------------------------
  File ......: hix_rand.prg
  Author.....: Charly 9000
  Created....: 2026-11-26
  Modified...: 2026-11-26
  Version....: 1.0.0
  Description: Crypto-strong random source for HIX. Bridges to
               OpenSSL RAND_bytes via _HIX_RANDBYTES (resolved at
               runtime in hix_password.prg). Returns NIL when
               libcrypto is unavailable — no weak fallback.
  Usage      : HIX_RandBytes( n )    -> n raw bytes | NIL
               HIX_RandHex( n )      -> 2n hex chars | NIL
               HIX_RandAvailable()   -> .T./.F.
  Notes      : Added for A11 (key entropy). Also the single random
               primitive H13 will adopt when it sweeps hb_Random*
               remnants across the codebase.
 -----------------------------------------------------------*/

// [H13] One-shot flag to avoid log spam when libcrypto is missing
// and HIX_EntropyChunk falls back to hb_RandomInt.
STATIC s_lRandFallbackWarned := .F.

// ============================================================
// HIX_RandBytes — n crypto-strong bytes from OS CSPRNG.
// Range: 1..1024. Larger requests return NIL (caller loops).
// ============================================================
FUNCTION HIX_RandBytes( n )

   LOCAL cBuf

   IF ! HB_ISNUMERIC( n ) .OR. n < 1 .OR. n > 1024 .OR. n != Int( n )
      RETURN NIL
   ENDIF

   cBuf := _HIX_RANDBYTES( Int( n ) )

   IF ! HB_ISSTRING( cBuf ) .OR. Len( cBuf ) != n
      RETURN NIL
   ENDIF

RETURN cBuf

// ============================================================
// HIX_RandHex — HIX_RandBytes(n) encoded as 2n lowercase hex chars.
// ============================================================
FUNCTION HIX_RandHex( n )

   LOCAL cBin := HIX_RandBytes( n )

   IF cBin == NIL
      RETURN NIL
   ENDIF

RETURN Lower( hb_StrToHex( cBin ) )

// ============================================================
// HIX_RandAvailable — .T. if the OS CSPRNG bridge is usable.
// Probes with a 1-byte draw; cached result would hide a late
// DLL load (hb_LibLoad happens on first _HIX_PASSWORDSALT call
// in some test paths), so we re-probe on every call. Cost: ~1 µs.
// ============================================================
FUNCTION HIX_RandAvailable()
RETURN HIX_RandBytes( 1 ) != NIL

// ============================================================
// [H13] HIX_EntropyChunk — unified random component for callers
// that previously mixed hb_Random / hb_RandomInt into HMAC input
// strings (session SID, CSRF/token, flash form id, admin JTI).
// Prefer 16 bytes (32 hex chars) from the OS CSPRNG; fall back
// to hb_RandomInt only when libcrypto is unavailable, logging
// once so operators notice the degradation.
// ============================================================
FUNCTION HIX_EntropyChunk()

   LOCAL c := HIX_RandHex( 16 )

   IF c != NIL
      RETURN c
   ENDIF

   // libcrypto missing — degraded path. Previously these call sites
   // used only hb_RandomInt; we keep that so behavior is never worse
   // than the legacy code, but we flag it so the operator knows.
   IF ! s_lRandFallbackWarned
      s_lRandFallbackWarned := .T.
      _HixEntropyWarn()
   ENDIF

RETURN hb_NToS( hb_RandomInt( 0, 2147483647 ) ) + ":" + ;
       hb_NToS( hb_MilliSeconds() )

STATIC PROCEDURE _HixEntropyWarn()
   // Hand-rolled Write to avoid pulling hix_logger macros into this
   // module's include graph.
   OutErr( hb_eol() + ;
      "[HIX WARN] OS CSPRNG unavailable — entropy chunks fall back " + ;
      "to hb_RandomInt. Install OpenSSL (libcrypto) for strong randomness." + ;
      hb_eol() )
RETURN

// Test hook — resets the one-shot warn flag so unit tests that force
// the fallback path can assert the warning path is reachable without
// polluting other tests.
FUNCTION HIX_EntropyResetWarnForTest()
   s_lRandFallbackWarned := .F.
RETURN NIL
