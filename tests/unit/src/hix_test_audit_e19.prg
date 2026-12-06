/*-----------------------------------------------------------
  File ......: hix_test_audit_e19.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding E19 — "SafeFS fail-open
               fuera de raiz (hix_dispatcher.prg:_HixIsSafePath).
               Denegar por defecto".

               Fix v2.5.49:
                 - _HixIsSafePath cambia el early-return cuando el path
                   fisico cae fuera del root: antes .T. (fail-open),
                   ahora .F. (fail-closed).
                 - Semantica: si el fisico no esta bajo el sandbox del
                   root declarado, la respuesta es "no se puede servir
                   con seguridad" — no "no se" delegado al caller.
                 - lAllowLinks=.T. sigue bypasseando toda la validacion
                   (opt-in explicito del admin).

               Invariantes:
                 1) Path bajo el root, sin reparse points -> .T.
                 2) Path fuera del root -> .F. (antes: .T.).
                 3) Path vacio o root vacio -> .T. (no hay nada que
                    proteger; no hay fail-open real).
                 4) lAllowLinks=.T. siempre retorna .T.

  Usage      : ./app.exe --cli Audit/E19
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_const.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditE19_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL cTmp

   HIX_MetricsInit()

   cTmp := _E19_MkTmpRoot()

   TRY
      _SafeE19( hCtx, "E19.inside.root",     {|| _E19_InsideRoot( hCtx, cTmp )     } )
      _SafeE19( hCtx, "E19.outside.root",    {|| _E19_OutsideRoot( hCtx, cTmp )    } )
      _SafeE19( hCtx, "E19.allow.links",     {|| _E19_AllowLinks( hCtx, cTmp )     } )
      _SafeE19( hCtx, "E19.empty.inputs",    {|| _E19_Empty( hCtx )                } )
      _SafeE19( hCtx, "E19.prefix.ambiguity",{|| _E19_PrefixAmbiguity( hCtx, cTmp )} )
   FINALLY
      _E19_RmTmpRoot( cTmp )
      HIX_MetricsClose()
   END

RETURN hCtx


STATIC PROCEDURE _SafeE19( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


STATIC FUNCTION _E19_MkTmpRoot()

   LOCAL cTmp := hb_DirTemp() + "hix_e19_" + hb_NToS( hb_randomInt( 1, 999999 ) )

   hb_vfDirMake( cTmp )
   hb_MemoWrit( cTmp + hb_ps() + "ok.txt", "legit" )

RETURN cTmp


STATIC PROCEDURE _E19_RmTmpRoot( cDir )

   IF ! hb_vfDirExists( cDir ) ; RETURN ; ENDIF

   hb_vfErase( cDir + hb_ps() + "ok.txt" )
   hb_vfDirRemove( cDir )

RETURN


// ============================================================
// _E19_InsideRoot — path legit bajo root sin reparse points
// ============================================================
STATIC PROCEDURE _E19_InsideRoot( hCtx, cTmp )

   LOCAL cFile := cTmp + hb_ps() + "ok.txt"
   LOCAL lSafe := HIX_IsSafePath( cFile, cTmp, .F. )

   HixTU_Check( hCtx, lSafe, ;
      "E19: path bajo root -> safe", .T., lSafe )

RETURN


// ============================================================
// _E19_OutsideRoot — el core del fix: fuera de root -> .F.
// ============================================================
STATIC PROCEDURE _E19_OutsideRoot( hCtx, cTmp )

   LOCAL cOutside := "C:" + hb_ps() + "Windows" + hb_ps() + "system32" + hb_ps() + "drivers" + hb_ps() + "etc" + hb_ps() + "hosts"
   LOCAL cSibling := hb_DirTemp() + "hix_e19_sibling_" + hb_NToS( hb_randomInt( 1, 999999 ) ) + hb_ps() + "foo"
   LOCAL lSafe    := HIX_IsSafePath( cOutside, cTmp, .F. )

   HixTU_Check( hCtx, ! lSafe, ;
      "E19: path fuera de root -> NOT safe (fail-closed)", .F., lSafe )

   lSafe := HIX_IsSafePath( cSibling, cTmp, .F. )

   HixTU_Check( hCtx, ! lSafe, ;
      "E19: sibling dir fuera de root -> NOT safe", .F., lSafe )

RETURN


// ============================================================
// _E19_AllowLinks — opt-in explicito bypassa toda validacion
// ============================================================
STATIC PROCEDURE _E19_AllowLinks( hCtx, cTmp )

   LOCAL cOutside := "C:" + hb_ps() + "Windows" + hb_ps() + "system32" + hb_ps() + "cmd.exe"
   LOCAL lSafe    := HIX_IsSafePath( cOutside, cTmp, .T. )

   HixTU_Check( hCtx, lSafe, ;
      "E19: lAllowLinks=.T. bypassa validacion", .T., lSafe )

RETURN


// ============================================================
// _E19_Empty — path o root vacios: contrato previo preservado
// ============================================================
STATIC PROCEDURE _E19_Empty( hCtx )

   HixTU_Check( hCtx, HIX_IsSafePath( "", "c:\\www", .F. ), ;
      "E19: cPhysical vacio -> .T.", .T., HIX_IsSafePath( "", "c:\\www", .F. ) )

   HixTU_Check( hCtx, HIX_IsSafePath( "c:\\www\\x.html", "", .F. ), ;
      "E19: cRoot vacio -> .T.", .T., HIX_IsSafePath( "c:\\www\\x.html", "", .F. ) )

RETURN


// ============================================================
// _E19_PrefixAmbiguity — "C:\www2\x" vs root "C:\www"
// (ambos empiezan por "C:\www" en comparacion naive — pero
// la logica usa el root con trailing hb_ps(), asi que "www2"
// NO cae bajo root "www")
// ============================================================
STATIC PROCEDURE _E19_PrefixAmbiguity( hCtx, cTmp )

   // cTmp + "_evil" comparte prefijo con cTmp pero NO esta bajo.
   LOCAL cEvil := cTmp + "_evil" + hb_ps() + "stolen.txt"
   LOCAL lSafe := HIX_IsSafePath( cEvil, cTmp, .F. )

   HixTU_Check( hCtx, ! lSafe, ;
      "E19: prefix-ambiguous path -> NOT safe", .F., lSafe )

RETURN
