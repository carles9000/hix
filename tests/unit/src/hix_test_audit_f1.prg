/*-----------------------------------------------------------
  File ......: hix_test_audit_f1.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding F1 — "Cache de vistas
               en disco: hash de contenido (no fecha) + tmp+rename
               atomico".

               Fix v2.5.55:
                 - `_HixViewCacheStale` compara SHA1 del source actual
                   con el sidecar `.sha1`; si el source no tiene
                   sidecar => stale; si no coinciden => stale.
                 - `_HixViewCacheWrite` escribe `.tmp` + rename
                   atomico tanto del .hrb como del sidecar `.sha1`.

               Invariantes:
                 1) Primera escritura crea .hrb + .sha1 ambos.
                 2) Mismo contenido => _HixViewCacheStale == .F.
                 3) Cambio de contenido con MISMO mtime => stale == .T.
                 4) Sidecar borrado => stale == .T.
                 5) Source inexistente => stale == .F. (conservador).
                 6) El sidecar contiene exactamente el SHA1 del source.
                 7) Write con destino ya existente sobreescribe limpio.

  Usage      : ./app.exe --cli Audit/F1
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditF1_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL cTmpDir := hb_DirTemp() + "hix_f1_" + hb_NToS( hb_MilliSeconds() ) + hb_ps()

   HIX_MetricsInit()

   hb_DirBuild( cTmpDir )

   TRY
      _SafeF1( hCtx, "F1.write.creates.both",    {|| _F1_WriteCreatesBoth( hCtx, cTmpDir )    } )
      _SafeF1( hCtx, "F1.stale.same.content",    {|| _F1_StaleSameContent( hCtx, cTmpDir )    } )
      _SafeF1( hCtx, "F1.stale.diff.content",    {|| _F1_StaleDiffContent( hCtx, cTmpDir )    } )
      _SafeF1( hCtx, "F1.stale.missing.sidecar", {|| _F1_StaleMissingSidecar( hCtx, cTmpDir ) } )
      _SafeF1( hCtx, "F1.stale.missing.source",  {|| _F1_StaleMissingSource( hCtx, cTmpDir )  } )
      _SafeF1( hCtx, "F1.sidecar.is.sha1",       {|| _F1_SidecarIsSha1( hCtx, cTmpDir )       } )
      _SafeF1( hCtx, "F1.write.overwrites",      {|| _F1_WriteOverwrites( hCtx, cTmpDir )     } )
   FINALLY
      _CleanupDir( cTmpDir )
      HIX_MetricsClose()
   END

RETURN hCtx


STATIC PROCEDURE _SafeF1( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


STATIC PROCEDURE _CleanupDir( cDir )

   LOCAL aFiles, aFile

   IF ! hb_DirExists( hb_StrShrink( cDir, 1 ) )
      RETURN
   ENDIF

   aFiles := Directory( cDir + "*" )

   FOR EACH aFile IN aFiles
      FErase( cDir + aFile[ 1 ] )
   NEXT

   hb_DirRemoveAll( hb_StrShrink( cDir, 1 ) )

RETURN


// ============================================================
// _F1_WriteCreatesBoth — tras Write, .hrb y .sha1 existen.
// ============================================================
STATIC PROCEDURE _F1_WriteCreatesBoth( hCtx, cDir )

   LOCAL cSrc := cDir + "view.html"
   LOCAL cHrb := cDir + "view.hrb"

   hb_MemoWrit( cSrc, "<p>Hello {{ cName }}</p>" )

   HIX_ViewCacheWrite( cHrb, "HRB-BYTES-v1", cSrc )

   HixTU_Check( hCtx, File( cHrb ), "F1: .hrb creado tras Write", .T., File( cHrb ) )
   HixTU_Check( hCtx, File( cHrb + ".sha1" ), "F1: .sha1 sidecar creado", .T., File( cHrb + ".sha1" ) )
   HixTU_Check( hCtx, hb_MemoRead( cHrb ) == "HRB-BYTES-v1", ;
      "F1: .hrb contiene bytes correctos", "HRB-BYTES-v1", hb_MemoRead( cHrb ) )

RETURN


// ============================================================
// _F1_StaleSameContent — mismo source => no stale.
// ============================================================
STATIC PROCEDURE _F1_StaleSameContent( hCtx, cDir )

   LOCAL cSrc := cDir + "same.html"
   LOCAL cHrb := cDir + "same.hrb"

   hb_MemoWrit( cSrc, "<p>Same content</p>" )
   HIX_ViewCacheWrite( cHrb, "HRB-SAME", cSrc )

   HixTU_Check( hCtx, ! HIX_ViewCacheStale( cHrb, cSrc ), ;
      "F1: mismo contenido => no stale", .F., HIX_ViewCacheStale( cHrb, cSrc ) )

RETURN


// ============================================================
// _F1_StaleDiffContent — contenido distinto SIN tocar mtime
// (fichero sobreescrito en el mismo milisegundo) => stale .T.
// ============================================================
STATIC PROCEDURE _F1_StaleDiffContent( hCtx, cDir )

   LOCAL cSrc := cDir + "diff.html"
   LOCAL cHrb := cDir + "diff.hrb"

   hb_MemoWrit( cSrc, "<p>Version 1</p>" )
   HIX_ViewCacheWrite( cHrb, "HRB-v1", cSrc )

   // Sobrescribir el source — mtime puede coincidir o no, pero el
   // SHA1 es distinto. El test prueba que el hash es lo que manda.
   hb_MemoWrit( cSrc, "<p>Version 2 (malicious edit)</p>" )

   HixTU_Check( hCtx, HIX_ViewCacheStale( cHrb, cSrc ), ;
      "F1: source con contenido distinto => stale", .T., HIX_ViewCacheStale( cHrb, cSrc ) )

RETURN


// ============================================================
// _F1_StaleMissingSidecar — sin .sha1 => stale .T.
// ============================================================
STATIC PROCEDURE _F1_StaleMissingSidecar( hCtx, cDir )

   LOCAL cSrc := cDir + "nosidecar.html"
   LOCAL cHrb := cDir + "nosidecar.hrb"

   hb_MemoWrit( cSrc, "<p>Orphan</p>" )
   hb_MemoWrit( cHrb, "HRB-ORPHAN" )   // write WITHOUT sidecar

   HixTU_Check( hCtx, HIX_ViewCacheStale( cHrb, cSrc ), ;
      "F1: .hrb sin .sha1 => stale (fuerza recompile)", .T., ;
      HIX_ViewCacheStale( cHrb, cSrc ) )

RETURN


// ============================================================
// _F1_StaleMissingSource — source inexistente => .F. (conservador)
// No deberia invalidar la cache: puede ser lIscode (inline).
// ============================================================
STATIC PROCEDURE _F1_StaleMissingSource( hCtx, cDir )

   LOCAL cHrb := cDir + "codeonly.hrb"
   LOCAL cNoSrc := cDir + "does_not_exist.html"

   hb_MemoWrit( cHrb, "HRB-INLINE" )
   hb_MemoWrit( cHrb + ".sha1", "aaaaaaaaaaaaaaaaaaaa" )

   HixTU_Check( hCtx, ! HIX_ViewCacheStale( cHrb, cNoSrc ), ;
      "F1: source ausente => no stale (conservador)", .F., ;
      HIX_ViewCacheStale( cHrb, cNoSrc ) )

RETURN


// ============================================================
// _F1_SidecarIsSha1 — el sidecar debe contener exactamente el
// SHA1 del source raw.
// ============================================================
STATIC PROCEDURE _F1_SidecarIsSha1( hCtx, cDir )

   LOCAL cSrc := cDir + "sha.html"
   LOCAL cHrb := cDir + "sha.hrb"
   LOCAL cRaw := "<p>SHA test</p>"
   LOCAL cExpected, cGot

   hb_MemoWrit( cSrc, cRaw )
   HIX_ViewCacheWrite( cHrb, "HRB-SHA", cSrc )

   cExpected := hb_SHA1( cRaw )
   cGot      := hb_MemoRead( cHrb + ".sha1" )

   HixTU_Check( hCtx, cGot == cExpected, ;
      "F1: sidecar == hb_SHA1(source)", cExpected, cGot )

RETURN


// ============================================================
// _F1_WriteOverwrites — segundo Write sobreescribe limpio.
// ============================================================
STATIC PROCEDURE _F1_WriteOverwrites( hCtx, cDir )

   LOCAL cSrc := cDir + "ovr.html"
   LOCAL cHrb := cDir + "ovr.hrb"

   hb_MemoWrit( cSrc, "<p>v1</p>" )
   HIX_ViewCacheWrite( cHrb, "HRB-v1", cSrc )

   hb_MemoWrit( cSrc, "<p>v2</p>" )
   HIX_ViewCacheWrite( cHrb, "HRB-v2", cSrc )

   HixTU_Check( hCtx, hb_MemoRead( cHrb ) == "HRB-v2", ;
      "F1: segundo Write publica HRB-v2", "HRB-v2", hb_MemoRead( cHrb ) )
   HixTU_Check( hCtx, hb_MemoRead( cHrb + ".sha1" ) == hb_SHA1( "<p>v2</p>" ), ;
      "F1: segundo Write actualiza .sha1 al nuevo hash", ;
      hb_SHA1( "<p>v2</p>" ), hb_MemoRead( cHrb + ".sha1" ) )

RETURN
