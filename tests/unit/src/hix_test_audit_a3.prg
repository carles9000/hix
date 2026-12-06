/*-----------------------------------------------------------
  File ......: hix_test_audit_a3.prg
  Author.....: Charly 9000
  Created....: 2026-11-25
  Description: Regression test for audit finding A3 — login no
               rotaba el SID (session fixation). Quien conocía el
               SID pre-login seguía dentro con ese mismo SID tras
               autenticarse.

               Fix: _HixAuthDoLogin llama HIX_SessionRotate tras
               validar credenciales, antes de HIX_SessionSave. El
               SID antiguo queda tombstoneado (file mode) o
               eliminado (memory mode).
  Usage      : ./app.exe --cli Audit/A03
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"

FUNCTION HIX_TestAuditA3_Run()
   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL cDir

   HIX_MetricsInit()

   HIX_MwAuthSetup( { ;
      "bValidate" => {|cU, cP| iif( cU == "alice" .AND. cP == "pw123", ;
                                    { "id" => "1", "name" => "Alice" }, NIL ) }, ;
      "cLoginRoute"  => "/login", ;
      "cLogoutRoute" => "/logout", ;
      "cRedirectOk"  => "", ;
      "cUserField"   => "username", ;
      "cPassField"   => "password"  ;
   } )

   _TestLoginRotatesSidMemory( hCtx )

   cDir := hb_DirTemp() + "hix_a3_sess_" + hb_NToS( hb_MilliSeconds() )
   hb_DirCreate( cDir )
   HIX_MwSessionSetup( "HIXSID", 3600, 500, "file", cDir, "sess_", .F., "a3-key" )

   _TestLoginRotatesSidFile( hCtx )
   _TestFailedLoginKeepsSid( hCtx )

   HIX_SessionSetStorageForTest( "memory" )
   hb_DirRemoveAll( cDir )

RETURN hCtx

STATIC FUNCTION _MakeLoginCtx( cSid, cUser, cPass )
   LOCAL oReq := TMockRequest():New( "/login", "POST" )
   LOCAL oCtx

   oReq:hFormBody := { "username" => cUser, "password" => cPass }
   oReq:hHeaders[ "content-type" ] := "application/x-www-form-urlencoded"

   IF ! Empty( cSid )
      oReq:hHeaders[ "cookie" ] := "HIXSID=" + cSid
   ENDIF

   oCtx := THixContext():New( oReq, "", "" )
   HIX_MwSession( oCtx )
RETURN oCtx

STATIC PROCEDURE _TestLoginRotatesSidMemory( hCtx )
   LOCAL oCtx, cPreSid, cPostSid

   HIX_SessionSetStorageForTest( "memory" )

   // Step 1: unauthenticated visit mints a SID
   oCtx := _MakeLoginCtx( "", "", "" )
   cPreSid := oCtx:hData[ "_sid" ]

   HixTU_Check( hCtx, ! Empty( cPreSid ), ;
      "A3 memory: sesión preLogin tiene SID", ".T.", hb_ValToStr( ! Empty( cPreSid ) ) )

   // Step 2: login with the known SID (fixation attempt)
   oCtx := _MakeLoginCtx( cPreSid, "alice", "pw123" )

   HixTU_Check( hCtx, oCtx:hData[ "_sid" ] == cPreSid, ;
      "A3 memory: MwSession reutiliza SID pre-login", cPreSid, oCtx:hData[ "_sid" ] )

   HIX_MwAuth( oCtx )

   cPostSid := oCtx:hData[ "_sid" ]
   HixTU_Check( hCtx, cPostSid != cPreSid .AND. ! Empty( cPostSid ), ;
      "A3 memory: login rota el SID", "distinto de " + cPreSid, cPostSid )

RETURN

STATIC PROCEDURE _TestLoginRotatesSidFile( hCtx )
   LOCAL oCtx, cPreSid, cPostSid

   // Visit 1: unauthenticated
   oCtx := _MakeLoginCtx( "", "", "" )
   cPreSid := oCtx:hData[ "_sid" ]
   HIX_SessionSave( oCtx )

   HixTU_Check( hCtx, HIX_SessionFileLoadForTest( cPreSid, Int( hb_TToSec( hb_DateTime() ) ) ) != NIL, ;
      "A3 file: SID pre-login persiste en disco", ".T.", ".T." )

   // Visit 2: login with the known SID
   oCtx := _MakeLoginCtx( cPreSid, "alice", "pw123" )

   HIX_MwAuth( oCtx )

   cPostSid := oCtx:hData[ "_sid" ]
   HixTU_Check( hCtx, cPostSid != cPreSid .AND. ! Empty( cPostSid ), ;
      "A3 file: login rota el SID", "distinto de " + cPreSid, cPostSid )

   HixTU_Check( hCtx, HIX_SessionFileIsTombstoneForTest( cPreSid ), ;
      "A3 file: SID antiguo tombstoneado tras rotate", ".T.", ;
      hb_ValToStr( HIX_SessionFileIsTombstoneForTest( cPreSid ) ) )

RETURN

STATIC PROCEDURE _TestFailedLoginKeepsSid( hCtx )
   LOCAL oCtx, cPreSid, cPostSid

   // Credenciales incorrectas: no debe rotarse (no hubo privilege change)
   oCtx := _MakeLoginCtx( "", "alice", "wrong-password" )
   cPreSid := oCtx:hData[ "_sid" ]

   HIX_MwAuth( oCtx )

   cPostSid := oCtx:hData[ "_sid" ]
   HixTU_Check( hCtx, cPostSid == cPreSid, ;
      "A3: login fallido NO rota el SID", cPreSid, cPostSid )

RETURN
