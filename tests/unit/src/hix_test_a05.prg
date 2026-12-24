/*-----------------------------------------------------------
  File .......: hix_test_a05.prg
  Author.....: Charly 9000
  Created....: 2026-12-12
  Description: Unit test for security audit finding A-05 — corrupt
               hix.json silently overwritten with defaults.

               Root cause: hix_config.prg:145-154

                 IF ! hb_IsHash( hCfg )
                   le( "HIX_LoadConfig: JSON invalido en '" + cFile + "'" )
                   lw( "HIX_LoadConfig: restaurando defaults y sobreescribiendo '" + cFile + "'" )
                   hCfg := HIX_InitDefault()
                   HIX_SetConfig( hCfg )
                   HIX_SaveConfig( hCfg, cFile )   // <-- destroys evidence
                   RETURN hCfg
                 ENDIF

               LoadConfig sobrescribe el fichero con defaults y no
               deja copia .corrupt-* ni para el arranque. Un error
               de edición, un disco con fallo o una corrupción
               parcial destruye la única copia de la config.

               Invariantes (post-fix):
                 1) Tras LoadConfig sobre un fichero corrupto, el
                    fichero original debe preservarse (opción A:
                    renombrarlo a `.corrupt-<ts>`, opción B: no
                    tocarlo y abortar).
                 2) El contenido corrupto original sigue siendo
                    recuperable byte a byte.

               Bug actual: el fichero queda sobrescrito con JSON
               de defaults; el contenido original se pierde.

  Usage      : ./app.exe --cli A05
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestA05_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL cTmpDir, cTmpFile

   HIX_MetricsInit()

   cTmpDir  := hb_DirBase() + "tmp_a05" + hb_ps()
   cTmpFile := cTmpDir + "hix.json"

   hb_DirCreate( cTmpDir )

   TRY
      _SafeA05( hCtx, "A05.preserves_corrupt",  {|| _A05_PreservesCorrupt( hCtx, cTmpFile, cTmpDir ) } )
      _SafeA05( hCtx, "A05.recoverable_bytes",  {|| _A05_RecoverableBytes( hCtx, cTmpFile, cTmpDir ) } )
      _SafeA05( hCtx, "A05.flag_raised",        {|| _A05_FlagRaised( hCtx, cTmpFile, cTmpDir ) } )
      _SafeA05( hCtx, "A05.flag_reset_on_ok",   {|| _A05_FlagResetOnOk( hCtx, cTmpFile, cTmpDir ) } )
      _SafeA05( hCtx, "A05.test_hook_roundtrip",{|| _A05_TestHookRoundtrip( hCtx ) } )
      _SafeA05( hCtx, "A05.gate_condition",     {|| _A05_GateCondition( hCtx ) } )
   FINALLY
      IF File( cTmpFile )          ; FErase( cTmpFile )          ; ENDIF
      IF File( cTmpFile + ".tmp" ) ; FErase( cTmpFile + ".tmp" ) ; ENDIF
      _CleanupCorrupt( cTmpDir )
      hb_DirRemoveAll( cTmpDir )

      HIX_MetricsClose()
   END

RETURN hCtx


STATIC PROCEDURE _SafeA05( hCtx, cTag, bTest )

   LOCAL oError, cDetail

   TRY
      Eval( bTest )
   CATCH oError
      cDetail := oError:description
      HixTU_Check( hCtx, .F., cTag + " threw: " + cDetail, "no throw", cDetail )
   END

RETURN


STATIC PROCEDURE _CleanupCorrupt( cDir )

   LOCAL aFiles, aFile

   aFiles := hb_Directory( cDir + "hix.json.corrupt-*" )
   FOR EACH aFile IN aFiles
      FErase( cDir + aFile[ 1 ] )
   NEXT

RETURN


// ============================================================
// (1) JSON corrupto: el fichero NO debe sobrescribirse con los
// defaults. Opciones aceptables post-fix:
//   - El fichero original queda intacto; o
//   - El original se renombra a hix.json.corrupt-<ts>.
// En ambos casos, el contenido original ("not json at all")
// sigue siendo recuperable desde disco.
// ============================================================
STATIC PROCEDURE _A05_PreservesCorrupt( hCtx, cTmpFile, cTmpDir )

   LOCAL cOriginal := "This is {{ not json at all }} — only garbage"
   LOCAL cOnDisk, lPreserved, aCorruptCopies

   hb_MemoWrit( cTmpFile, cOriginal )

   HIX_LoadConfig( cTmpFile, .T. )

   cOnDisk := hb_MemoRead( cTmpFile )
   aCorruptCopies := hb_Directory( cTmpDir + "hix.json.corrupt-*" )

   // Preservado si: (a) el original sigue en su sitio, o (b)
   // existe al menos una copia renombrada .corrupt-*.
   lPreserved := ( cOnDisk == cOriginal ) .OR. ( Len( aCorruptCopies ) > 0 )

   HixTU_Check( hCtx, lPreserved, ;
      "A05: fichero corrupto preservado (no overwrite silencioso)", ;
      "preserved or .corrupt-* copy", ;
      iif( lPreserved, "preserved", "overwritten with defaults" ) )

RETURN


// ============================================================
// (2) Contenido original recuperable byte a byte desde alguna
// ubicación (original o .corrupt-*).
// ============================================================
STATIC PROCEDURE _A05_RecoverableBytes( hCtx, cTmpFile, cTmpDir )

   LOCAL cOriginal := "garbage-A05-recovery-marker-" + hb_NToS( hb_MilliSeconds() )
   LOCAL cOnDisk, aCorruptCopies, lFound, aFile, cCorruptPath

   hb_MemoWrit( cTmpFile, cOriginal )

   HIX_LoadConfig( cTmpFile, .T. )

   lFound := .F.

   cOnDisk := hb_MemoRead( cTmpFile )
   IF cOnDisk == cOriginal
      lFound := .T.
   ELSE
      aCorruptCopies := hb_Directory( cTmpDir + "hix.json.corrupt-*" )
      FOR EACH aFile IN aCorruptCopies
         cCorruptPath := cTmpDir + aFile[ 1 ]
         IF hb_MemoRead( cCorruptPath ) == cOriginal
            lFound := .T.
            EXIT
         ENDIF
      NEXT
   ENDIF

   HixTU_Check( hCtx, lFound, ;
      "A05: bytes originales recuperables desde disco", ;
      "original bytes present somewhere", ;
      iif( lFound, "recovered", "lost" ) )

RETURN


// ============================================================
// (3) Segunda pasada: tras LoadConfig sobre un JSON corrupto,
// HIX_ConfigLoadedCorrupt() debe ser .T. El boot gate en
// THixServer:Start lo lee para rechazar el bind en env=prod.
// ============================================================
STATIC PROCEDURE _A05_FlagRaised( hCtx, cTmpFile, cTmpDir )

   LOCAL cOriginal := "not json {{{{ at all"
   LOCAL lFlag

   HB_SYMBOL_UNUSED( cTmpDir )

   hb_MemoWrit( cTmpFile, cOriginal )
   HIX_LoadConfig( cTmpFile, .T. )

   lFlag := HIX_ConfigLoadedCorrupt()

   HixTU_Check( hCtx, lFlag, ;
      "A05: HIX_ConfigLoadedCorrupt .T. tras cargar JSON invalido", ;
      ".T.", hb_ValToStr( lFlag ) )

RETURN


// ============================================================
// (4) Una carga posterior válida debe limpiar el flag — no
// queremos que un corrupt antiguo bloquee el arranque tras una
// reparación del fichero.
// ============================================================
STATIC PROCEDURE _A05_FlagResetOnOk( hCtx, cTmpFile, cTmpDir )

   LOCAL lFlag

   HB_SYMBOL_UNUSED( cTmpDir )

   // Primero: corrupto → flag .T.
   hb_MemoWrit( cTmpFile, "not-json" )
   HIX_LoadConfig( cTmpFile, .T. )

   // Luego: válido → flag debe volver a .F.
   hb_MemoWrit( cTmpFile, "{}" )
   HIX_LoadConfig( cTmpFile, .T. )

   lFlag := HIX_ConfigLoadedCorrupt()

   HixTU_Check( hCtx, ! lFlag, ;
      "A05: HIX_ConfigLoadedCorrupt .F. tras recarga valida", ;
      ".F.", hb_ValToStr( lFlag ) )

RETURN


// ============================================================
// (5) Hook de test roundtrip — HIX_ConfigSetCorruptForTest
// permite ejercer el gate sin corromper un fichero real.
// Devuelve el valor previo para restauración en FINALLY.
// ============================================================
STATIC PROCEDURE _A05_TestHookRoundtrip( hCtx )

   LOCAL lPrev1, lPrev2, lFinal

   lPrev1 := HIX_ConfigSetCorruptForTest( .T. )    // devuelve estado previo
   lPrev2 := HIX_ConfigSetCorruptForTest( .F. )    // debería devolver .T.
   lFinal := HIX_ConfigLoadedCorrupt()             // debería ser .F.

   HB_SYMBOL_UNUSED( lPrev1 )

   HixTU_Check( hCtx, lPrev2 .AND. ! lFinal, ;
      "A05: hook de test roundtrip OK", ;
      "prev=.T. final=.F.", "prev=" + hb_ValToStr( lPrev2 ) + " final=" + hb_ValToStr( lFinal ) )

RETURN


// ============================================================
// (6) Condición compuesta del boot gate: (env=prod .AND.
// HIX_ConfigLoadedCorrupt()). Simulamos con el hook de test
// sin tocar disco ni arrancar un servidor real.
// ============================================================
STATIC PROCEDURE _A05_GateCondition( hCtx )

   LOCAL lPrev, lGateProd, lGateDev

   lPrev := HIX_ConfigSetCorruptForTest( .T. )

   TRY
      lGateProd := ( Lower( "PROD" ) == "prod" ) .AND. HIX_ConfigLoadedCorrupt()
      lGateDev  := ( Lower( "dev"  ) == "prod" ) .AND. HIX_ConfigLoadedCorrupt()
   FINALLY
      HIX_ConfigSetCorruptForTest( lPrev )
   END

   HixTU_Check( hCtx, lGateProd .AND. ! lGateDev, ;
      "A05: gate dispara en prod, no en dev", ;
      "prod=.T. dev=.F.", "prod=" + hb_ValToStr( lGateProd ) + " dev=" + hb_ValToStr( lGateDev ) )

RETURN
