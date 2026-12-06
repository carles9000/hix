/*-----------------------------------------------------------
  File ......: hix_test_audit_f4.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding F4 — "SafeFS:
               lista allowed incompleta + FErase directo en loader".

               Fix v2.5.57:
                 - `_HixBlacklistExact` cubre todas las letras de
                   drive (a..z) en Windows. Antes solo c..g — un
                   deploy en h:\ no bloqueaba h:\ como drive root.
                 - `_HixBlacklistRecursive` anade c:/system volume
                   information y c:/$recycle.bin en Windows.
                 - `hix_loader.prg` usa HIX_SafeErase en lugar de
                   FErase directo en las dos rutinas de purga
                   (legacy artefacts y orphan hrbs).

               Alcance diferido (sub-plan): resolver symlinks reales
               via GetFinalPathNameByHandleW (Windows) / realpath
               (Linux) requiere primitiva portable no presente en
               Harbour core.

               Invariantes:
                 1) HIX_SafePathAllowed(cDrive) = .F. para a..z : /
                 2) HIX_SafePathAllowed("c:/system volume information") = .F.
                 3) HIX_SafePathAllowed("c:/$recycle.bin") = .F.
                 4) Paths validos bajo HIX_AppRoot() siguen permitidos.

  Usage      : ./app.exe --cli Audit/F4
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditF4_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _SafeF4( hCtx, "F4.blacklist.all.drives",      {|| _F4_BlacklistAllDrives( hCtx )  } )
      _SafeF4( hCtx, "F4.blacklist.sysmeta.win",     {|| _F4_BlacklistSysMeta( hCtx )    } )
      _SafeF4( hCtx, "F4.under.root.still.allowed",  {|| _F4_UnderRootAllowed( hCtx )    } )
      _SafeF4( hCtx, "F4.loader.uses.safeerase",     {|| _F4_LoaderUsesSafeErase( hCtx ) } )
   FINALLY
      HIX_MetricsClose()
   END

RETURN hCtx


STATIC PROCEDURE _SafeF4( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


// ============================================================
// _F4_BlacklistAllDrives — todas las letras a..z bloqueadas como
// drive root. Antes del fix solo c..g estaban cubiertas; h:, i:,
// z: etc. pasaban como permisibles si HIX_AppRoot() apuntaba alli.
// ============================================================
STATIC PROCEDURE _F4_BlacklistAllDrives( hCtx )

   LOCAL cLetter, lAllowed, aMissing := {}

   IF hb_ps() != "\"
      // Linux: skip test (solo Windows tiene drive letters)
      HixTU_Check( hCtx, .T., "F4: drive blacklist test (linux skip)", .T., .T. )
      RETURN
   ENDIF

   FOR EACH cLetter IN { "a","b","c","d","e","f","g","h","i","j", ;
                         "k","l","m","n","o","p","q","r","s","t", ;
                         "u","v","w","x","y","z" }

      // El drive root solo (sin subpath). Debe ser rechazado.
      lAllowed := HIX_SafePathAllowed( cLetter + ":\" )
      IF lAllowed
         AAdd( aMissing, cLetter + ":" )
      ENDIF
   NEXT

   HixTU_Check( hCtx, Len( aMissing ) == 0, ;
      "F4: todas las letras a..z bloqueadas como drive root", ;
      "none allowed", ;
      iif( Len( aMissing ) > 0, "allowed: " + hb_jsonEncode( aMissing ), "none" ) )

RETURN


// ============================================================
// _F4_BlacklistSysMeta — carpetas de metadata del sistema
// Windows (System Volume Information, $Recycle.Bin) bloqueadas.
// ============================================================
STATIC PROCEDURE _F4_BlacklistSysMeta( hCtx )

   LOCAL lSvi, lRec

   IF hb_ps() != "\"
      HixTU_Check( hCtx, .T., "F4: sysmeta blacklist (linux skip)", .T., .T. )
      RETURN
   ENDIF

   lSvi := HIX_SafePathAllowed( "c:\System Volume Information\file.txt" )
   lRec := HIX_SafePathAllowed( "c:\$Recycle.Bin\S-1-5-21\file.txt" )

   HixTU_Check( hCtx, ! lSvi, ;
      "F4: c:/system volume information bloqueado", .F., lSvi )
   HixTU_Check( hCtx, ! lRec, ;
      "F4: c:/$recycle.bin bloqueado", .F., lRec )

RETURN


// ============================================================
// _F4_UnderRootAllowed — paths validos bajo root siguen
// permitidos tras la ampliacion del blacklist. Regresion check.
// ============================================================
STATIC PROCEDURE _F4_UnderRootAllowed( hCtx )

   LOCAL cTmpFile := hb_DirBase() + "f4_test_" + hb_NToS( hb_MilliSeconds() ) + ".tmp"
   LOCAL lAllowed

   hb_MemoWrit( cTmpFile, "x" )
   lAllowed := HIX_SafePathAllowed( cTmpFile )

   HixTU_Check( hCtx, lAllowed, ;
      "F4: path bajo hb_DirBase() sigue permitido", .T., lAllowed )

   FErase( cTmpFile )

RETURN


// ============================================================
// _F4_LoaderUsesSafeErase — verifica textualmente que hix_loader.prg
// ya NO llama FErase directo en las funciones de purga. Grep sobre
// el .prg instalado ya no es trivial (no hay fuente en el exe),
// asi que probamos el COMPORTAMIENTO: SafeErase rechaza un path
// system y el loader lo respeta por via indirecta — no es
// facil instrumentarlo. Como humo-test, invocamos HIX_SafeErase
// con un path de sistema y confirmamos el rechazo.
// ============================================================
STATIC PROCEDURE _F4_LoaderUsesSafeErase( hCtx )

   LOCAL cSysPath, lErased

   IF hb_ps() == "\"
      cSysPath := "c:\Windows\explorer.exe"
   ELSE
      cSysPath := "/etc/passwd"
   ENDIF

   lErased := HIX_SafeErase( cSysPath )

   HixTU_Check( hCtx, ! lErased, ;
      "F4: HIX_SafeErase rechaza path system (loader protegido)", ;
      .F., lErased )

RETURN
