/*-----------------------------------------------------------
  File ......: hix_test_audit_f10.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding F10 — "Cache
               colision por basename — incluir ruta relativa /
               hash en clave".

               Fix v2.5.56:
                 - `InitPaths()` incluye un hash SHA1 corto (8 chars)
                   del path absoluto en `cFileCached`, evitando
                   colisiones por basename cuando cPathViewRelative
                   queda vacio.
                 - `UView_Exec` usa el path fisico absoluto como
                   clave del RAM cache en lugar del `cView` del
                   usuario, evitando cross-cache entre monturas
                   distintas.

               Invariantes:
                 1) Dos ficheros con mismo basename en subdirs
                    distintos producen `cFileCached` distintos.
                 2) El filename de cache contiene un sufijo _XXXXXXXX
                    (hash hex de 8 chars) entre cFileNoExt y .hrb.
                 3) El hash depende del path absoluto (case-insensitive):
                    cambiar la ruta cambia el hash.

  Usage      : ./app.exe --cli Audit/F10
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditF10_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL cTmpBase := hb_DirTemp() + "hix_f10_" + hb_NToS( hb_MilliSeconds() ) + hb_ps()

   HIX_MetricsInit()

   hb_DirBuild( cTmpBase + "admin" )
   hb_DirBuild( cTmpBase + "user" )

   TRY
      _SafeF10( hCtx, "F10.cached.has.hash.suffix",      {|| _F10_HasHashSuffix( hCtx, cTmpBase )      } )
      _SafeF10( hCtx, "F10.cached.diff.on.path",         {|| _F10_DiffCachedPaths( hCtx, cTmpBase )    } )
      _SafeF10( hCtx, "F10.cached.stable.for.same.file", {|| _F10_StableForSameFile( hCtx, cTmpBase )  } )
      _SafeF10( hCtx, "F10.cached.hash.is.lowercase",    {|| _F10_HashCaseInsensitive( hCtx, cTmpBase )} )
   FINALLY
      _CleanupF10( cTmpBase )
      HIX_MetricsClose()
   END

RETURN hCtx


STATIC PROCEDURE _SafeF10( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


STATIC PROCEDURE _CleanupF10( cBase )

   LOCAL aFiles, aFile, cSub

   IF ! hb_DirExists( hb_StrShrink( cBase, 1 ) )
      RETURN
   ENDIF

   FOR EACH cSub IN { "admin" + hb_ps(), "user" + hb_ps(), "" }
      aFiles := Directory( cBase + cSub + "*" )
      FOR EACH aFile IN aFiles
         IF ! ( "D" $ aFile[ 5 ] )
            FErase( cBase + cSub + aFile[ 1 ] )
         ENDIF
      NEXT
   NEXT

   hb_DirRemoveAll( hb_StrShrink( cBase, 1 ) )

RETURN


// ============================================================
// _F10_HasHashSuffix — cFileCached debe contener "_XXXXXXXX.hrb"
// (8 chars hex) entre cFileNoExt y la extension .hrb.
// ============================================================
STATIC PROCEDURE _F10_HasHashSuffix( hCtx, cBase )

   LOCAL cFile  := cBase + "admin" + hb_ps() + "edit.view.html"
   LOCAL oView, cBasename, lMatches, cRegex

   hb_MemoWrit( cFile, "<p>admin edit</p>" )

   oView := HIX_View_Viewer():New()
   oView:SetPathView( cBase )
   oView:cFile := cFile
   oView:InitPaths()

   cBasename := hb_FNameNameExt( oView:cFileCached )

   // Esperamos "edit.view_XXXXXXXX.hrb" — 8 chars hex + .hrb
   cRegex   := "^edit\.view_[0-9a-f]{8}\.hrb$"
   lMatches := hb_regexHas( cRegex, cBasename )

   HixTU_Check( hCtx, lMatches, ;
      "F10: cFileCached basename tiene sufijo hash", ;
      "match " + cRegex, cBasename )

RETURN


// ============================================================
// _F10_DiffCachedPaths — dos vistas con el mismo basename en
// subdirectorios distintos producen cFileCached distintos.
// ============================================================
STATIC PROCEDURE _F10_DiffCachedPaths( hCtx, cBase )

   LOCAL cFileAdmin := cBase + "admin" + hb_ps() + "edit.view.html"
   LOCAL cFileUser  := cBase + "user"  + hb_ps() + "edit.view.html"
   LOCAL oAdm, oUsr, cCachedAdm, cCachedUsr

   hb_MemoWrit( cFileAdmin, "<p>admin</p>" )
   hb_MemoWrit( cFileUser,  "<p>user</p>" )

   oAdm := HIX_View_Viewer():New()
   oAdm:SetPathView( cBase )
   oAdm:cFile := cFileAdmin
   oAdm:InitPaths()
   cCachedAdm := oAdm:cFileCached

   oUsr := HIX_View_Viewer():New()
   oUsr:SetPathView( cBase )
   oUsr:cFile := cFileUser
   oUsr:InitPaths()
   cCachedUsr := oUsr:cFileCached

   HixTU_Check( hCtx, cCachedAdm != cCachedUsr, ;
      "F10: mismo basename distintos subdirs => distinto cFileCached", ;
      "different", "adm=" + cCachedAdm + " usr=" + cCachedUsr )

   // Ademas los sufijos hash deben diferir: aunque el subdir se
   // preserve en cPathViewRelative, el hash debe ser distinto.
   HixTU_Check( hCtx, ;
      hb_FNameNameExt( cCachedAdm ) != hb_FNameNameExt( cCachedUsr ), ;
      "F10: basenames cached tambien difieren (hash divergente)", ;
      "different basenames", ;
      hb_FNameNameExt( cCachedAdm ) + " vs " + hb_FNameNameExt( cCachedUsr ) )

RETURN


// ============================================================
// _F10_StableForSameFile — la misma ruta absoluta siempre
// produce el mismo cFileCached. Determinista.
// ============================================================
STATIC PROCEDURE _F10_StableForSameFile( hCtx, cBase )

   LOCAL cFile := cBase + "admin" + hb_ps() + "stable.view.html"
   LOCAL o1, o2

   hb_MemoWrit( cFile, "<p>stable</p>" )

   o1 := HIX_View_Viewer():New()
   o1:SetPathView( cBase )
   o1:cFile := cFile
   o1:InitPaths()

   o2 := HIX_View_Viewer():New()
   o2:SetPathView( cBase )
   o2:cFile := cFile
   o2:InitPaths()

   HixTU_Check( hCtx, o1:cFileCached == o2:cFileCached, ;
      "F10: misma ruta => mismo cFileCached (determinista)", ;
      o1:cFileCached, o2:cFileCached )

RETURN


// ============================================================
// _F10_HashCaseInsensitive — el hash se calcula sobre
// Lower(cFile) para que paths equivalentes en Windows
// (case-insensitive FS) produzcan la misma cache.
// ============================================================
STATIC PROCEDURE _F10_HashCaseInsensitive( hCtx, cBase )

   LOCAL cFileLow := cBase + "admin" + hb_ps() + "caseins.view.html"
   LOCAL oLo, oUp, cUpperName, cNoExtLo, cNoExtUp

   hb_MemoWrit( cFileLow, "<p>case</p>" )

   oLo := HIX_View_Viewer():New()
   oLo:SetPathView( cBase )
   oLo:cFile := cFileLow
   oLo:InitPaths()

   oUp := HIX_View_Viewer():New()
   oUp:SetPathView( cBase )
   oUp:cFile := Upper( cFileLow )
   oUp:InitPaths()

   // Los basenames (cFileNoExt) pueden diferir en case, pero el
   // HASH debe ser identico porque se calcula sobre Lower(cFile).
   cNoExtLo := _ExtractHash( hb_FNameNameExt( oLo:cFileCached ) )
   cNoExtUp := _ExtractHash( hb_FNameNameExt( oUp:cFileCached ) )

   HixTU_Check( hCtx, cNoExtLo == cNoExtUp, ;
      "F10: hash es case-insensitive (Lower)", ;
      cNoExtLo, cNoExtUp )

RETURN


STATIC FUNCTION _ExtractHash( cBasename )

   LOCAL nUnderscore, cRest

   // Esperado: "foo.view_XXXXXXXX.hrb" — extraer "XXXXXXXX"
   nUnderscore := RAt( "_", cBasename )
   IF nUnderscore == 0 ; RETURN "" ; ENDIF
   cRest := SubStr( cBasename, nUnderscore + 1 )

   // strip ".hrb"
   IF Lower( Right( cRest, 4 ) ) == ".hrb"
      cRest := SubStr( cRest, 1, Len( cRest ) - 4 )
   ENDIF

RETURN cRest
