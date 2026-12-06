/*-----------------------------------------------------------
  File ......: hix_test_audit_c4.prg
  Author.....: Charly 9000
  Created....: 2026-11-25
  Description: Regression test for audit finding C4 — dispatcher
               classic mode (sin hixstyle / sin AllowDir) no
               ejecuta los checks _HixPathHasDotfile ni
               _HixExtBlacklisted. Un GET a /.env, /.htaccess,
               /data.dbf o /key.pem desde una instancia clasica
               sirve el fichero. Tras el fix los dos checks viven
               fuera del IF aAllowDirs != NIL y aplican siempre.
  Usage      : ./app.exe --cli Audit/C04
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "fileio.ch"
#include "hix_logger.ch"

STATIC FUNCTION _DispatchC4( oDisp, cPath )
   LOCAL oReq := TMockRequest():New( cPath, "GET" )
   LOCAL oErr
   TRY
      oDisp:Dispatch( oReq )
   CATCH oErr
      IF ! oReq:lResponded
         oReq:nStatus    := iif( ValType( oErr:subCode ) == "N" .AND. oErr:subCode > 0, oErr:subCode, 500 )
         oReq:lResponded := .T.
         oReq:cBody      := oErr:description
      ENDIF
   END
RETURN oReq

STATIC FUNCTION _TmpRootC4()
   LOCAL cRoot := hb_DirTemp() + "hix_tm_c4" + hb_ps()
   IF ! hb_DirExists( cRoot ) ; hb_DirCreate( cRoot ) ; ENDIF
   IF ! hb_DirExists( cRoot + ".git" ) ; hb_DirCreate( cRoot + ".git" ) ; ENDIF

   // Ficheros sensibles en el root
   hb_MemoWrit( cRoot + ".env",        "SECRET=leaked" )
   hb_MemoWrit( cRoot + ".htaccess",   "Deny from all" )
   hb_MemoWrit( cRoot + ".gitignore",  "ignore" )
   hb_MemoWrit( cRoot + ".git" + hb_ps() + "config", "[core]" )
   hb_MemoWrit( cRoot + "data.dbf",    "DBF-content-leaked" )
   hb_MemoWrit( cRoot + "key.pem",     "-----BEGIN KEY-----" )
   hb_MemoWrit( cRoot + "backup.bak",  "backup-leaked" )
   hb_MemoWrit( cRoot + "project.hbp", "-mt" )

   // Fichero inocente — debe seguir sirviendo en modo clasico
   hb_MemoWrit( cRoot + "ok.html",     "<h1>ok</h1>" )
RETURN cRoot

STATIC PROCEDURE _CleanTmpC4( cRoot )
   LOCAL aFiles, aEntry
   IF ! hb_DirExists( cRoot ) ; RETURN ; ENDIF
   aFiles := Directory( cRoot + "*.*", "D" )
   FOR EACH aEntry IN aFiles
      IF aEntry[1] != "." .AND. aEntry[1] != ".."
         IF "D" $ aEntry[5]
            _CleanTmpC4( cRoot + aEntry[1] + hb_ps() )
            HIX_SafeDirDelete( cRoot + aEntry[1] )
         ELSE
            HIX_SafeErase( cRoot + aEntry[1] )
         ENDIF
      ENDIF
   NEXT
RETURN

FUNCTION HIX_TestAuditC4_Run()
   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL cRoot

   HIX_MetricsInit()
   HIX_ZombieInit()
   cRoot := _TmpRootC4()

   _ClassicDotfiles( hCtx, cRoot )
   _ClassicDangerousExts( hCtx, cRoot )
   _ClassicInnocentServed( hCtx, cRoot )

   _CleanTmpC4( cRoot )
   HIX_SafeDirDelete( cRoot )
RETURN hCtx

// ------------------------------------------------------------
// Modo clasico (sin AllowDir) — dotfiles deben devolver 403
// ------------------------------------------------------------
STATIC PROCEDURE _ClassicDotfiles( hCtx, cRoot )
   LOCAL oDisp := THixDispatcher():New( cRoot )
   LOCAL oReq

   // Ningun AllowDir → aAllowDirs queda NIL (modo clasico)
   HixTU_Check( hCtx, oDisp:aAllowDirs == NIL, ;
      "C4: modo clasico (aAllowDirs==NIL)", "NIL", ;
      iif( oDisp:aAllowDirs == NIL, "NIL", "A" ) )

   oReq := _DispatchC4( oDisp, "/.env" )
   HixTU_Check( hCtx, oReq:nStatus == 403, ;
      "C4: clasico /.env debe 403", "403", hb_NToS( oReq:nStatus ) )

   oReq := _DispatchC4( oDisp, "/.htaccess" )
   HixTU_Check( hCtx, oReq:nStatus == 403, ;
      "C4: clasico /.htaccess debe 403", "403", hb_NToS( oReq:nStatus ) )

   oReq := _DispatchC4( oDisp, "/.gitignore" )
   HixTU_Check( hCtx, oReq:nStatus == 403, ;
      "C4: clasico /.gitignore debe 403", "403", hb_NToS( oReq:nStatus ) )

   oReq := _DispatchC4( oDisp, "/.git/config" )
   HixTU_Check( hCtx, oReq:nStatus == 403, ;
      "C4: clasico /.git/config (dotdir) debe 403", "403", hb_NToS( oReq:nStatus ) )
RETURN

// ------------------------------------------------------------
// Modo clasico — extensiones peligrosas deben devolver 403
// ------------------------------------------------------------
STATIC PROCEDURE _ClassicDangerousExts( hCtx, cRoot )
   LOCAL oDisp := THixDispatcher():New( cRoot )
   LOCAL oReq

   oReq := _DispatchC4( oDisp, "/data.dbf" )
   HixTU_Check( hCtx, oReq:nStatus == 403, ;
      "C4: clasico /data.dbf debe 403", "403", hb_NToS( oReq:nStatus ) )

   oReq := _DispatchC4( oDisp, "/key.pem" )
   HixTU_Check( hCtx, oReq:nStatus == 403, ;
      "C4: clasico /key.pem debe 403", "403", hb_NToS( oReq:nStatus ) )

   oReq := _DispatchC4( oDisp, "/backup.bak" )
   HixTU_Check( hCtx, oReq:nStatus == 403, ;
      "C4: clasico /backup.bak debe 403", "403", hb_NToS( oReq:nStatus ) )

   oReq := _DispatchC4( oDisp, "/project.hbp" )
   HixTU_Check( hCtx, oReq:nStatus == 403, ;
      "C4: clasico /project.hbp debe 403", "403", hb_NToS( oReq:nStatus ) )
RETURN

// ------------------------------------------------------------
// Modo clasico — ficheros inocentes siguen sirviendo (no regresion)
// ------------------------------------------------------------
STATIC PROCEDURE _ClassicInnocentServed( hCtx, cRoot )
   LOCAL oDisp := THixDispatcher():New( cRoot )
   LOCAL oReq

   oReq := _DispatchC4( oDisp, "/ok.html" )
   HixTU_Check( hCtx, oReq:nStatus == 200, ;
      "C4: clasico /ok.html sigue sirviendo", "200", hb_NToS( oReq:nStatus ) )
RETURN
