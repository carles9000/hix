/*-----------------------------------------------------------
  File ......: hix_test_audit_a4.prg
  Author.....: Charly 9000
  Created....: 2026-11-25
  Description: Regression test for audit finding A4 — sesiones
               arrancadas fuera de hixstyle con clave vacía. Sin
               hixstyle, el operador podía llamar HIX_MwSessionSetup
               directamente sin poblar HIX_Keys("session"). En ese
               caso s_cSeed quedaba "" y el HMAC del SID + firma de
               fichero se calculaban con clave vacía.

               Fix: HIX_MwSessionSetup detecta ahora el caso y
               genera una clave fuerte on-the-fly (HMAC-SHA256
               sobre reloj+millis+random), la publica en
               HIX_Keys("session") para el resto de motores y
               loguea WARN indicando que no persiste.
  Usage      : ./app.exe --cli Audit/A04
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"

FUNCTION HIX_TestAuditA4_Run()
   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL hKeysSave, cSeedSave

   HIX_MetricsInit()

   // Snapshot del estado global para no contaminar al resto de tests.
   hKeysSave := HIX_KeysSnapshotForTest()
   cSeedSave := HIX_SessionSeedForTest()

   TRY
      _TestAutoGenWhenKeysEmpty( hCtx )
      _TestExplicitCSeedWins(    hCtx )
      _TestPreSetKeyWins(        hCtx )
      _TestGeneratedKeyIsStrong( hCtx )
   FINALLY
      HIX_KeysRestoreForTest( hKeysSave )
      HIX_SessionResetSetupForTest()
      IF ! Empty( cSeedSave )
         HIX_MwSessionSetup( "HIXSID", 3600, 500, "memory", , , , cSeedSave )
      ENDIF
   END

RETURN hCtx

STATIC PROCEDURE _TestAutoGenWhenKeysEmpty( hCtx )
   LOCAL cSeed

   HIX_KeysReset()
   HIX_SessionResetSetupForTest()

   HIX_MwSessionSetup( "HIXSID", 3600, 500, "memory" )

   cSeed := HIX_SessionSeedForTest()

   HixTU_Check( hCtx, ! Empty( cSeed ), ;
      "A4: setup sin keys genera semilla no vacía", ".T.", ;
      hb_ValToStr( ! Empty( cSeed ) ) )

   HixTU_Check( hCtx, Len( cSeed ) == 64, ;
      "A4: semilla auto-generada mide 64 hex", "64", hb_NToS( Len( cSeed ) ) )

   HixTU_Check( hCtx, HIX_KeyGet( "session", "" ) == cSeed, ;
      "A4: HIX_Keys('session') refleja la semilla generada", ;
      "igual a seed", ;
      iif( HIX_KeyGet( "session", "" ) == cSeed, "igual a seed", "distinta" ) )

RETURN

STATIC PROCEDURE _TestExplicitCSeedWins( hCtx )
   LOCAL cExplicit := "explicit-user-key-xyz"

   HIX_KeysReset()
   HIX_SessionResetSetupForTest()

   HIX_MwSessionSetup( "HIXSID", 3600, 500, "memory", , , , cExplicit )

   HixTU_Check( hCtx, HIX_SessionSeedForTest() == cExplicit, ;
      "A4: cSeed explícito gana sobre HIX_Keys", cExplicit, ;
      HIX_SessionSeedForTest() )

RETURN

STATIC PROCEDURE _TestPreSetKeyWins( hCtx )
   LOCAL cPreset := "preset-from-keyset-abc123"

   HIX_KeysReset()
   HIX_SessionResetSetupForTest()
   HIX_KeySet( "session", cPreset )

   HIX_MwSessionSetup( "HIXSID", 3600, 500, "memory" )

   HixTU_Check( hCtx, HIX_SessionSeedForTest() == cPreset, ;
      "A4: HIX_KeySet previo gana sobre auto-gen", cPreset, ;
      HIX_SessionSeedForTest() )

RETURN

STATIC PROCEDURE _TestGeneratedKeyIsStrong( hCtx )
   LOCAL cSeed1, cSeed2

   HIX_KeysReset()
   HIX_SessionResetSetupForTest()
   HIX_MwSessionSetup( "HIXSID", 3600, 500, "memory" )
   cSeed1 := HIX_SessionSeedForTest()

   HIX_KeysReset()
   HIX_SessionResetSetupForTest()
   HIX_MwSessionSetup( "HIXSID", 3600, 500, "memory" )
   cSeed2 := HIX_SessionSeedForTest()

   HixTU_Check( hCtx, cSeed1 != cSeed2, ;
      "A4: dos auto-gen producen semillas distintas", ;
      "seeds distintas", iif( cSeed1 == cSeed2, "IGUALES !!", "distintas" ) )

   HixTU_Check( hCtx, _IsHex( cSeed1 ) .AND. _IsHex( cSeed2 ), ;
      "A4: semillas auto-gen son hex puras", ".T.", ;
      hb_ValToStr( _IsHex( cSeed1 ) .AND. _IsHex( cSeed2 ) ) )

RETURN

STATIC FUNCTION _IsHex( cStr )
   LOCAL i, c
   IF Empty( cStr ) ; RETURN .F. ; ENDIF
   FOR i := 1 TO Len( cStr )
      c := SubStr( cStr, i, 1 )
      IF ! ( IsDigit( c ) .OR. ( c >= "a" .AND. c <= "f" ) .OR. ;
             ( c >= "A" .AND. c <= "F" ) )
         RETURN .F.
      ENDIF
   NEXT
RETURN .T.
