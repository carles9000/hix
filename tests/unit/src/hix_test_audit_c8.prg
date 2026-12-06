/*-----------------------------------------------------------
  File ......: hix_test_audit_c8.prg
  Author.....: Charly 9000
  Created....: 2026-11-25
  Description: Regression test for audit finding C8 — el router
               solo ejecutaba middleware por ruta. Rutas admin
               ("hix.status", "hix.login"...), 404 y 405 pasaban
               por alto rate-limit, sec-headers, maintenance.
               Tras el fix: HIX_RouteUseGlobal / oSrv:Use()
               registran MW global; _HixRunGlobals corre antes
               del MW de ruta y en las ramas 404/405 del
               dispatcher.
  Usage      : ./app.exe --cli Audit/C08
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"

STATIC s_nC8Counter   := 0
STATIC s_cC8Order     := ""
STATIC s_lC8Reject    := .F.
STATIC s_lC8RouteSeen := .F.

FUNCTION HIX_TestAuditC8_Run()
   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL hSnap

   HIX_MetricsInit()
   HIX_ZombieInit()

   // Al correr aislado con --cli Audit/C08 el router aun no esta cargado.
   // Idempotente: si ya esta inicializado no reregistra las rutas del sistema.
   HIX_RoutesLoad()

   hSnap := HIX_RoutesSnapshot()
   HIX_RouteGlobalMwReset()

   // Ruta de prueba para los caminos "match" y "405"
   HIX_RouteAdd( "c8.hit", "/c8/hit", {|oReq| ;
      ( s_lC8RouteSeen := .T., oReq:Respond( "ok", 200, "text" ) ) }, "GET" )

   _TestGlobalsRunOnMatch(   hCtx )
   _TestGlobalsRunOn404(     hCtx )
   _TestGlobalsRunOn405(     hCtx )
   _TestGlobalCutsChain(     hCtx )
   _TestMultipleGlobalsOrder( hCtx )
   _TestGlobalsReset(        hCtx )

   HIX_RouteGlobalMwReset()
   HIX_RoutesRestore( hSnap )

RETURN hCtx

// ---- Mock middlewares, invocados por nombre desde el router ----

FUNCTION C8MwCount( oCtx )
   HB_SYMBOL_UNUSED( oCtx )
   s_nC8Counter++
RETURN .T.

FUNCTION C8MwReject( oCtx )
   IF s_lC8Reject
      oCtx:oReq:Respond( "blocked", 403, "text" )
      oCtx:lHandled := .T.
      RETURN .F.
   ENDIF
RETURN .T.

FUNCTION C8MwOrderA( oCtx )
   HB_SYMBOL_UNUSED( oCtx )
   s_cC8Order += "A"
RETURN .T.

FUNCTION C8MwOrderB( oCtx )
   HB_SYMBOL_UNUSED( oCtx )
   s_cC8Order += "B"
RETURN .T.

// ---- Helpers ----

STATIC FUNCTION _Dispatch( cPath, cMethod )
   LOCAL oReq := TMockRequest():New( cPath, hb_defaultValue( cMethod, "GET" ) )
   HIX_RouteDispatch( oReq )
RETURN oReq

// ---- Test cases ----

STATIC PROCEDURE _TestGlobalsRunOnMatch( hCtx )
   LOCAL oReq

   HIX_RouteGlobalMwReset()
   HIX_RouteUseGlobal( "C8MwCount", "count" )

   s_nC8Counter   := 0
   s_lC8RouteSeen := .F.

   oReq := _Dispatch( "/c8/hit", "GET" )

   HixTU_Check( hCtx, s_nC8Counter == 1, ;
      "C8: global corre en ruta match", "1", hb_NToS( s_nC8Counter ) )

   HixTU_Check( hCtx, s_lC8RouteSeen, ;
      "C8: la action de la ruta tambien corre", ".T.", hb_ValToStr( s_lC8RouteSeen ) )

   HixTU_Check( hCtx, oReq:nStatus == 200, ;
      "C8: status 200 en ruta match con global OK", "200", hb_NToS( oReq:nStatus ) )

RETURN

STATIC PROCEDURE _TestGlobalsRunOn404( hCtx )
   LOCAL oReq

   HIX_RouteGlobalMwReset()
   HIX_RouteUseGlobal( "C8MwCount", "count" )

   s_nC8Counter := 0

   oReq := _Dispatch( "/c8/no-such-path", "GET" )

   HixTU_Check( hCtx, s_nC8Counter == 1, ;
      "C8: global corre en 404", "1", hb_NToS( s_nC8Counter ) )

   HB_SYMBOL_UNUSED( oReq )

RETURN

STATIC PROCEDURE _TestGlobalsRunOn405( hCtx )
   LOCAL oReq

   HIX_RouteGlobalMwReset()
   HIX_RouteUseGlobal( "C8MwCount", "count" )

   s_nC8Counter := 0

   // /c8/hit existe para GET — POST debe disparar 405
   oReq := _Dispatch( "/c8/hit", "POST" )

   HixTU_Check( hCtx, s_nC8Counter == 1, ;
      "C8: global corre en 405", "1", hb_NToS( s_nC8Counter ) )

   HB_SYMBOL_UNUSED( oReq )

RETURN

STATIC PROCEDURE _TestGlobalCutsChain( hCtx )
   LOCAL oReq

   HIX_RouteGlobalMwReset()
   HIX_RouteUseGlobal( "C8MwReject", "reject" )
   HIX_RouteUseGlobal( "C8MwCount",  "count"  )

   s_nC8Counter   := 0
   s_lC8RouteSeen := .F.
   s_lC8Reject    := .T.

   oReq := _Dispatch( "/c8/hit", "GET" )

   HixTU_Check( hCtx, oReq:nStatus == 403, ;
      "C8: global cortador devuelve 403", "403", hb_NToS( oReq:nStatus ) )

   HixTU_Check( hCtx, s_nC8Counter == 0, ;
      "C8: siguientes globales no corren tras corte", "0", hb_NToS( s_nC8Counter ) )

   HixTU_Check( hCtx, ! s_lC8RouteSeen, ;
      "C8: la action de la ruta no se ejecuta tras corte", ".F.", hb_ValToStr( s_lC8RouteSeen ) )

   s_lC8Reject := .F.

RETURN

STATIC PROCEDURE _TestMultipleGlobalsOrder( hCtx )
   LOCAL oReq

   HIX_RouteGlobalMwReset()
   HIX_RouteUseGlobal( "C8MwOrderA", "a" )
   HIX_RouteUseGlobal( "C8MwOrderB", "b" )

   s_cC8Order := ""

   oReq := _Dispatch( "/c8/hit", "GET" )

   HixTU_Check( hCtx, s_cC8Order == "AB", ;
      "C8: multiples globales corren en orden de registro", "AB", s_cC8Order )

   HB_SYMBOL_UNUSED( oReq )

RETURN

STATIC PROCEDURE _TestGlobalsReset( hCtx )
   LOCAL aList

   HIX_RouteGlobalMwReset()
   HIX_RouteUseGlobal( "C8MwCount", "count" )

   aList := HIX_RouteGlobalMwList()
   HixTU_Check( hCtx, Len( aList ) == 1, ;
      "C8: lista globales tras registrar 1 = 1", "1", hb_NToS( Len( aList ) ) )

   HIX_RouteGlobalMwReset()

   aList := HIX_RouteGlobalMwList()
   HixTU_Check( hCtx, Len( aList ) == 0, ;
      "C8: reset vacia la lista", "0", hb_NToS( Len( aList ) ) )

RETURN
