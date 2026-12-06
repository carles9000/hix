/*-----------------------------------------------------------
  File ......: hix_test_audit_c9.prg
  Author.....: Charly 9000
  Created....: 2026-11-25
  Description: Regression test for audit finding C9 — HIX_MwRequireAuth
               guardaba el usuario en THREAD STATIC s_hCurrentUser sin
               reset entre peticiones. Un worker reciclado veia al
               usuario de la peticion anterior desde UCurrentUser()
               en rutas anonimas posteriores.
               Tras el fix: HIX_MwAuthResetThread() limpia el slot y
               HIX_RouteDispatch lo invoca al inicio de cada request.
  Usage      : ./app.exe --cli Audit/C09
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"

FUNCTION HIX_TestAuditC9_Run()
   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL hSnap

   HIX_MetricsInit()
   HIX_ZombieInit()

   HIX_RoutesLoad()
   hSnap := HIX_RoutesSnapshot()
   HIX_RouteGlobalMwReset()

   HIX_RouteAdd( "c9.public", "/c9/public", ;
      {|oReq| oReq:Respond( "ok", 200, "text" ) }, "GET" )

   _TestResetFnClears(         hCtx )
   _TestRequireAuthSetsUser(   hCtx )
   _TestDispatchClearsBetween( hCtx )
   _TestAnonAfterAuthSees_Nil( hCtx )

   HIX_MwAuthResetThread()
   HIX_RouteGlobalMwReset()
   HIX_RoutesRestore( hSnap )

RETURN hCtx

STATIC FUNCTION _MakeCtx( hJwt )
   LOCAL oReq := TMockRequest():New( "/c9/public", "GET" )
   LOCAL oCtx := THixContext():New( oReq, "", "" )
   oReq:hData[ "_ctx" ] := oCtx
   IF ValType( hJwt ) == "H"
      oCtx:hData[ "jwt" ] := hJwt
   ENDIF
RETURN oCtx

STATIC PROCEDURE _TestResetFnClears( hCtx )
   LOCAL oCtx, hUser

   hUser := { "id" => "1", "name" => "Alice" }
   oCtx  := _MakeCtx( hUser )
   HIX_MwRequireAuth( oCtx )

   HixTU_Check( hCtx, ValType( UCurrentUser() ) == "H", ;
      "C9: UCurrentUser() == hash tras RequireAuth con jwt", "H", ValType( UCurrentUser() ) )

   HIX_MwAuthResetThread()

   HixTU_Check( hCtx, UCurrentUser() == NIL, ;
      "C9: HIX_MwAuthResetThread limpia UCurrentUser()", "NIL", hb_ValToStr( UCurrentUser() ) )

RETURN

STATIC PROCEDURE _TestRequireAuthSetsUser( hCtx )
   LOCAL oCtx, hUser

   HIX_MwAuthResetThread()

   hUser := { "id" => "7", "name" => "Bob", "roles" => { "admin" => "" } }
   oCtx  := _MakeCtx( hUser )
   HIX_MwRequireAuth( oCtx )

   HixTU_Check( hCtx, ValType( UCurrentUser() ) == "H" .AND. ;
                      UCurrentUser()[ "name" ] == "Bob", ;
      "C9: RequireAuth con jwt popula s_hCurrentUser", "Bob", ;
      iif( ValType( UCurrentUser() ) == "H", UCurrentUser()[ "name" ], "<no-user>" ) )

RETURN

STATIC PROCEDURE _TestDispatchClearsBetween( hCtx )
   LOCAL oReq

   // Ensuciamos el slot a mano
   HIX_MwRequireAuth( _MakeCtx( { "id" => "99", "name" => "Zombie" } ) )
   HixTU_Check( hCtx, UCurrentUser() != NIL, ;
      "C9: pre-condicion — slot contaminado", "H", ValType( UCurrentUser() ) )

   // Dispatch de una ruta anonima
   oReq := TMockRequest():New( "/c9/public", "GET" )
   HIX_RouteDispatch( oReq )

   HixTU_Check( hCtx, oReq:nStatus == 200, ;
      "C9: ruta anonima responde 200", "200", hb_NToS( oReq:nStatus ) )

   HixTU_Check( hCtx, UCurrentUser() == NIL, ;
      "C9: dispatch anonimo limpia el user del hilo", "NIL", hb_ValToStr( UCurrentUser() ) )

RETURN

STATIC PROCEDURE _TestAnonAfterAuthSees_Nil( hCtx )
   LOCAL oReq, lLeaked

   // Simulacion: request #1 autenticado deja el slot con usuario
   HIX_MwRequireAuth( _MakeCtx( { "id" => "42", "name" => "Alice" } ) )
   HixTU_Check( hCtx, UCurrentUser() != NIL, ;
      "C9: pre — request autenticado popula slot", "H", ValType( UCurrentUser() ) )

   // Request #2 anonimo en el mismo hilo (worker reciclado). La ruta
   // captura UCurrentUser() que deberia ser NIL tras el reset.
   lLeaked := .F.
   HIX_RouteAdd( "c9.leak", "/c9/leak", ;
      {|oReq| ( lLeaked := ( UCurrentUser() != NIL ), ;
                oReq:Respond( "ok", 200, "text" ) ) }, "GET" )

   oReq := TMockRequest():New( "/c9/leak", "GET" )
   HIX_RouteDispatch( oReq )

   HixTU_Check( hCtx, ! lLeaked, ;
      "C9: ruta anonima no ve el user de la peticion anterior", ".F.", hb_ValToStr( lLeaked ) )

RETURN
