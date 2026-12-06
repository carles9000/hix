/*-----------------------------------------------------------
  File ......: hix_test_audit_c5.prg
  Author.....: Charly 9000
  Created....: 2026-11-25
  Description: Regression test for audit finding C5 — HRB cache
               servido sin verificar. El loader cargaba cualquier
               .hrb presente en .cached/loaders/ sin validar que
               tuviera un .prg de origen ni que su contenido no
               hubiera sido alterado. Un attacker con write en
               .cached/ podia inyectar codigo ejecutable sin dejar
               fuente visible en www/loaders/.
               El fix introduce un sidecar .hrb.hash con el formato
               "sha256(prg)|sha256(hrb)" validado en HIX_Loaders.
  Usage      : ./app.exe --cli Audit/C05
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "fileio.ch"
#include "hix_logger.ch"

STATIC FUNCTION _TmpDirC5()
   LOCAL cDir := hb_DirTemp() + "hix_tm_c5" + hb_ps()
   IF ! hb_DirExists( cDir ) ; hb_DirCreate( cDir ) ; ENDIF
RETURN cDir

STATIC PROCEDURE _CleanC5( cDir )
   LOCAL aFiles, aEntry
   IF ! hb_DirExists( cDir ) ; RETURN ; ENDIF
   aFiles := Directory( cDir + "*.*", "D" )
   FOR EACH aEntry IN aFiles
      IF aEntry[1] != "." .AND. aEntry[1] != ".."
         IF ! ( "D" $ aEntry[5] )
            HIX_SafeErase( cDir + aEntry[1] )
         ENDIF
      ENDIF
   NEXT
RETURN

FUNCTION HIX_TestAuditC5_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL cDir, cPrg, cHrb, cHash, hCmp, oHrb

   cDir := _TmpDirC5()
   cPrg  := cDir + "good.prg"
   cHrb  := cDir + "good.hrb"
   cHash := cDir + "good.hrb.hash"

   // Fuente valida y compilada
   hb_MemoWrit( cPrg, "FUNCTION HixTestC5Good()" + hb_eol() + "RETURN 'ok'" + hb_eol() )
   hCmp := HIX_CompileCodeFromFile( cPrg )

   HixTU_Check( hCtx, hCmp[ "ok" ] == .T., ;
      "C5: compile prg ok", ".T.", iif( hCmp[ "ok" ], ".T.", ".F." ) )

   IF ! hCmp[ "ok" ]
      _CleanC5( cDir )
      HIX_SafeDirDelete( cDir )
      RETURN hCtx
   ENDIF

   oHrb := hCmp[ "hrb" ]

   // 1. Write + sidecar presente
   HIX_HrbCacheWrite( cPrg, cHrb, oHrb )
   HixTU_Check( hCtx, hb_FileExists( cHrb ), ;
      "C5: .hrb escrito", "exists", iif( hb_FileExists( cHrb ), "exists", "missing" ) )
   HixTU_Check( hCtx, hb_FileExists( cHash ), ;
      "C5: sidecar .hash escrito", "exists", iif( hb_FileExists( cHash ), "exists", "missing" ) )

   // 2. Cache valido tras write
   HixTU_Check( hCtx, HIX_HrbCacheValid( cPrg, cHrb ), ;
      "C5: cache valido tras write", ".T.", ;
      iif( HIX_HrbCacheValid( cPrg, cHrb ), ".T.", ".F." ) )

   // 3. Tamper del .hrb (in-cache) -> invalida
   hb_MemoWrit( cHrb, hb_MemoRead( cHrb ) + Chr( 0xDE ) + Chr( 0xAD ) )
   HixTU_Check( hCtx, ! HIX_HrbCacheValid( cPrg, cHrb ), ;
      "C5: tamper .hrb detectado", ".F.", ;
      iif( HIX_HrbCacheValid( cPrg, cHrb ), ".T.", ".F." ) )

   // Restaurar el .hrb legitimo
   HIX_HrbCacheWrite( cPrg, cHrb, oHrb )

   // 4. Modificar el .prg sin recompilar -> invalida (cache stale)
   hb_MemoWrit( cPrg, "FUNCTION HixTestC5Good()" + hb_eol() + "RETURN 'evil'" + hb_eol() )
   HixTU_Check( hCtx, ! HIX_HrbCacheValid( cPrg, cHrb ), ;
      "C5: prg modificado detecta cache stale", ".F.", ;
      iif( HIX_HrbCacheValid( cPrg, cHrb ), ".T.", ".F." ) )

   // 5. .hrb huerfano (sin .prg) -> invalida
   hb_MemoWrit( cPrg, "FUNCTION HixTestC5Good()" + hb_eol() + "RETURN 'ok'" + hb_eol() )
   HIX_HrbCacheWrite( cPrg, cHrb, oHrb )
   HIX_SafeErase( cPrg )
   HixTU_Check( hCtx, ! HIX_HrbCacheValid( cPrg, cHrb ), ;
      "C5: .hrb huerfano (sin prg) rechazado", ".F.", ;
      iif( HIX_HrbCacheValid( cPrg, cHrb ), ".T.", ".F." ) )

   // 6. Sidecar borrado -> invalida (no fallback a confiar en mtime)
   hb_MemoWrit( cPrg, "FUNCTION HixTestC5Good()" + hb_eol() + "RETURN 'ok'" + hb_eol() )
   HIX_HrbCacheWrite( cPrg, cHrb, oHrb )
   HIX_SafeErase( cHash )
   HixTU_Check( hCtx, ! HIX_HrbCacheValid( cPrg, cHrb ), ;
      "C5: sidecar borrado rechaza cache", ".F.", ;
      iif( HIX_HrbCacheValid( cPrg, cHrb ), ".T.", ".F." ) )

   // 7. Sidecar malformado (sin separador |) -> invalida
   HIX_HrbCacheWrite( cPrg, cHrb, oHrb )
   hb_MemoWrit( cHash, "short-trash-no-pipe" )
   HixTU_Check( hCtx, ! HIX_HrbCacheValid( cPrg, cHrb ), ;
      "C5: sidecar malformado rechaza cache", ".F.", ;
      iif( HIX_HrbCacheValid( cPrg, cHrb ), ".T.", ".F." ) )

   // 8. Sidecar con solo prg-hash correcto pero hrb-hash falso -> invalida
   HIX_HrbCacheWrite( cPrg, cHrb, oHrb )
   hb_MemoWrit( cHash, hb_SHA256( hb_MemoRead( cPrg ) ) + "|" + Replicate( "0", 64 ) )
   HixTU_Check( hCtx, ! HIX_HrbCacheValid( cPrg, cHrb ), ;
      "C5: sidecar con hrb-hash falso rechazado", ".F.", ;
      iif( HIX_HrbCacheValid( cPrg, cHrb ), ".T.", ".F." ) )

   _CleanC5( cDir )
   HIX_SafeDirDelete( cDir )

RETURN hCtx
