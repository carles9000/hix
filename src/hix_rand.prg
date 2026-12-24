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

// [A-09] Hook de test: fuerza HIX_RandAvailable() a .F. para
// comprobar el camino fail-closed sin desinstalar libcrypto. NIL = modo
// normal; .T./.F. = override explicito. Nunca tocar en produccion.
STATIC s_xRandForceState := NIL

// ============================================================
// HIX_RandBytes — n crypto-strong bytes from OS CSPRNG.
// Range: 1..1024. Larger requests return NIL (caller loops).
// ============================================================
FUNCTION HIX_RandBytes( n )

   LOCAL cBuf

   IF ! HB_ISNUMERIC( n ) .OR. n < 1 .OR. n > 1024 .OR. n != Int( n )
      RETURN NIL
   ENDIF

   // [A-09] El hook de test fuerza NIL para simular ausencia de CSPRNG
   // sin desinstalar libcrypto. Solo activo cuando el hook es .F. (NIL =
   // sin override, .T. = fuerza disponible → camino real).
   IF ValType( s_xRandForceState ) == "L" .AND. ! s_xRandForceState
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

   IF ValType( s_xRandForceState ) == "L"
      RETURN s_xRandForceState
   ENDIF

RETURN HIX_RandBytes( 1 ) != NIL

// ============================================================
// [A-09] Test hook — fuerza el estado de disponibilidad del
// CSPRNG. Pasa NIL para restaurar comportamiento real. Devuelve
// el valor previo para que los tests puedan restaurarlo en FINALLY.
// ============================================================
FUNCTION HIX_RandForceUnavailableForTest( xNewState )

   LOCAL xPrev := s_xRandForceState

   IF HB_ISLOGICAL( xNewState ) .OR. xNewState == NIL
      s_xRandForceState := xNewState
   ENDIF

RETURN xPrev

// ============================================================
// [H13] HIX_EntropyChunk — unified random component for callers
// that previously mixed hb_Random / hb_RandomInt into HMAC input
// strings (session SID, CSRF/token, flash form id, admin JTI).
//
// Prefer 16 bytes (32 hex chars) from the OS CSPRNG. If libcrypto
// is unavailable, behaviour depends on `app.env`:
//
//   env=prod — return NIL. Callers MUST abort (no SID / token /
//              JTI / formId). This is the A-09 fail-closed
//              contract: predictable identifiers would compromise
//              session, CSRF and admin impersonation in the clear.
//
//   env=dev  — fall back to hb_RandomInt + millis for legacy test
//              paths that don't have a CSPRNG wired. One-shot
//              warning to stderr so the degradation is visible.
// ============================================================
FUNCTION HIX_EntropyChunk()

   LOCAL c := HIX_RandHex( 16 )
   LOCAL cEnv

   IF c != NIL
      RETURN c
   ENDIF

   // [A-09] CSPRNG missing: in prod return NIL and let the caller
   // refuse to emit an identifier. In dev keep the legacy fallback so
   // local test harnesses without libcrypto can still run.
   cEnv := Lower( AllTrim( UConfig( "app", "env", "prod" ) ) )

   IF cEnv == "prod"
      IF ! s_lRandFallbackWarned
         s_lRandFallbackWarned := .T.
         _HixEntropyFailClosed()
      ENDIF
      RETURN NIL
   ENDIF

   IF ! s_lRandFallbackWarned
      s_lRandFallbackWarned := .T.
      _HixEntropyWarn()
   ENDIF

RETURN hb_NToS( hb_RandomInt( 0, 2147483647 ) ) + ":" + ;
       hb_NToS( hb_MilliSeconds() )

STATIC PROCEDURE _HixEntropyWarn()
   // Suprimido cuando el hook de test fuerza el estado — evita ruido en
   // la consola de la suite. En runtime real (s_xRandForceState == NIL)
   // el operador sigue viendo el aviso.
   IF s_xRandForceState != NIL
      RETURN
   ENDIF
   OutErr( hb_eol() + ;
      "[HIX WARN] OS CSPRNG unavailable — entropy chunks fall back " + ;
      "to hb_RandomInt. Install OpenSSL (libcrypto) for strong randomness." + ;
      hb_eol() )
RETURN

// [A-09] Emite el aviso fail-closed en prod. Callers que vean
// NIL no deben emitir SID/token/JTI/formId.
STATIC PROCEDURE _HixEntropyFailClosed()
   IF s_xRandForceState != NIL
      RETURN
   ENDIF
   OutErr( hb_eol() + ;
      "[HIX FATAL] OS CSPRNG unavailable in env=prod — refusing to emit " + ;
      "session/token/CSRF/JTI identifiers (A-09 fail-closed). " + ;
      "Install libcrypto or switch env=dev." + ;
      hb_eol() )
RETURN

// Test hook — resets the one-shot warn flag so unit tests that force
// the fallback path can assert the warning path is reachable without
// polluting other tests.
FUNCTION HIX_EntropyResetWarnForTest()
   s_lRandFallbackWarned := .F.
RETURN NIL
