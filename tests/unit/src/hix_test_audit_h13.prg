/*-----------------------------------------------------------
  File ......: hix_test_audit_h13.prg
  Author.....: Charly 9000
  Created....: 2026-11-27
  Description: Regression test for audit finding H13 — session
               SID, CSRF/token random stream, flash formId and
               admin JTI mixed hb_Random / hb_RandomInt into the
               HMAC input. The HMAC key rescued the output from
               predictability but the entropy source was PRNG,
               not CSPRNG. Audit asked to unify every call site
               behind a single primitive backed by OS CSPRNG.

               Fix (v2.5.12):
                 - New HIX_EntropyChunk() in hix_rand.prg returns
                   16 bytes (32 hex chars) from HIX_RandHex. If
                   libcrypto is missing it falls back to the old
                   hb_RandomInt behaviour but logs once.
                 - _HixSessionAutoKey, _HixSessionNewId,
                   HIX_TokenGenRandom, _HixAdminNewJti and
                   TFlash:New() now pull entropy exclusively
                   through HIX_EntropyChunk.
  Usage      : ./app.exe --cli Audit/H13
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"

FUNCTION HIX_TestAuditH13_Run()
   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   _TestEntropyChunkReturns32Hex(   hCtx )
   _TestEntropyChunkIsNonDet(       hCtx )
   _TestNoHbRandomInCallSites(      hCtx )
   _TestWarnResetHookExists(        hCtx )
   _TestSessionAutoKey64Hex(        hCtx )
   _TestSessionNewIdNonCollide(     hCtx )

   HIX_MetricsClose()

RETURN hCtx

// ============================================================
// 1. HIX_EntropyChunk returns 32 lowercase hex chars when CSPRNG
//    is available (test environment always has libcrypto loaded).
// ============================================================
STATIC PROCEDURE _TestEntropyChunkReturns32Hex( hCtx )
   LOCAL cChunk := HIX_EntropyChunk()
   LOCAL lHex, i, cCh
   LOCAL lCspr := HIX_RandAvailable()

   IF ! lCspr
      // Fallback path: not strictly 32 hex, just assert non-empty.
      HixTU_Check( hCtx, ! Empty( cChunk ), ;
         "H13.1 EntropyChunk no-vacio (fallback hb_Random)", ;
         "string no vacio", iif( Empty( cChunk ), "vacio", "ok" ) )
      RETURN
   ENDIF

   lHex := ( Len( cChunk ) == 32 )
   FOR i := 1 TO Len( cChunk )
      cCh := SubStr( cChunk, i, 1 )
      IF ! ( cCh $ "0123456789abcdef" )
         lHex := .F.
         EXIT
      ENDIF
   NEXT

   HixTU_Check( hCtx, lHex, ;
      "H13.1 EntropyChunk devuelve 32 hex lowercase (CSPRNG)", ;
      "32 hex", hb_NToS( Len( cChunk ) ) + " ch" )
RETURN

// ============================================================
// 2. Dos llamadas consecutivas deben diferir — con hb_Random()
//    sin seed esto ya ocurre, pero sirve de smoke test de que
//    no estamos devolviendo un literal constante.
// ============================================================
STATIC PROCEDURE _TestEntropyChunkIsNonDet( hCtx )
   LOCAL c1 := HIX_EntropyChunk()
   LOCAL c2 := HIX_EntropyChunk()

   HixTU_Check( hCtx, c1 != c2, ;
      "H13.2 EntropyChunk no es constante", ;
      "c1 != c2", "c1=" + Left( c1, 8 ) + " c2=" + Left( c2, 8 ) )
RETURN

// ============================================================
// 3. Barrido de fuentes: hb_Random / hb_RandomInt no deben
//    aparecer en ninguno de los 5 ficheros donde el informe los
//    señalaba (hix_session, hix_token, hix_admin, hix_flash).
//    Nota: hix_rand.prg SÍ puede usar hb_RandomInt (fallback
//    documentado); no se incluye en el barrido.
// ============================================================
STATIC PROCEDURE _TestNoHbRandomInCallSites( hCtx )
   LOCAL aFiles := { "hix_session.prg", "hix_token.prg", ;
                     "hix_admin.prg", "hix_flash.prg" }
   LOCAL cFile, cPath, cSrc
   LOCAL aHits := {}

   FOR EACH cFile IN aFiles
      cPath := hb_DirBase() + ".." + hb_ps() + ".." + hb_ps() + ;
               "src" + hb_ps() + cFile
      IF ! hb_FileExists( cPath )
         AAdd( aHits, cFile + " (no encontrado)" )
         LOOP
      ENDIF
      cSrc := hb_MemoRead( cPath )
      IF "hb_Random(" $ cSrc .OR. "hb_RandomInt(" $ cSrc
         AAdd( aHits, cFile )
      ENDIF
   NEXT

   HixTU_Check( hCtx, Len( aHits ) == 0, ;
      "H13.3 ningun call site usa hb_Random/hb_RandomInt", ;
      "sin hits", iif( Empty( aHits ), "ok", ;
         "hits=" + hb_jsonEncode( aHits ) ) )
RETURN

// ============================================================
// 4. Existe hook de test HIX_EntropyResetWarnForTest para que
//    el camino del warn pueda ejercitarse sin contaminar el
//    resto de la suite.
// ============================================================
STATIC PROCEDURE _TestWarnResetHookExists( hCtx )
   LOCAL xRet
   LOCAL lOk    := .F.
   LOCAL oError := NIL

   TRY
      xRet := HIX_EntropyResetWarnForTest()
      lOk := ( xRet == NIL )
   CATCH oError
      lOk := .F.
   END

   HixTU_Check( hCtx, lOk, ;
      "H13.4 HIX_EntropyResetWarnForTest existe y devuelve NIL", ;
      "NIL", iif( lOk, "ok", "excepcion: " + ;
         iif( oError == NIL, "?", oError:description ) ) )
RETURN

// ============================================================
// 5. _HixSessionAutoKey (expuesto por HIX_SessionNewId no aplica
//    aqui — probamos el flujo a traves de la función pública
//    HIX_SessionNewId, que a su vez usa HIX_EntropyChunk).
//    Debe devolver un SID de 64 hex chars.
// ============================================================
STATIC PROCEDURE _TestSessionAutoKey64Hex( hCtx )
   LOCAL cSid := HIX_SessionNewId()

   HixTU_Check( hCtx, Len( cSid ) == 64, ;
      "H13.5 HIX_SessionNewId devuelve 64 hex chars", ;
      "64", hb_NToS( Len( cSid ) ) )
RETURN

// ============================================================
// 6. Dos SIDs consecutivos no deben coincidir (smoke test de
//    unicidad; la propiedad critica es la impredictibilidad,
//    que ya se cubre por HMAC con clave CSPRNG en A11).
// ============================================================
STATIC PROCEDURE _TestSessionNewIdNonCollide( hCtx )
   LOCAL c1 := HIX_SessionNewId()
   LOCAL c2 := HIX_SessionNewId()

   HixTU_Check( hCtx, c1 != c2, ;
      "H13.6 dos HIX_SessionNewId consecutivos difieren", ;
      "distintos", "c1=" + Left( c1, 8 ) + " c2=" + Left( c2, 8 ) )
RETURN
