/*-----------------------------------------------------------
  File ......: hix_test_audit_e6.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding E6 — "Route groups
               sin lock atomico: HIX_RouteGroup registraba rutas con
               pattern SIN prefijo durante el Eval del bloque, dejando
               una ventana en la que el matcher podia encontrarlas con
               la URL cruda. Entre el AddRouteX y el post-proceso que
               aplicaba prefijo/scope/mw cada ruta era visible en un
               estado intermedio incorrecto".

               Fix v2.5.44:
                 - THREAD STATIC t_lInGroup / t_aGroupBuf.
                 - HIX_RouteAdd detecta t_lInGroup y bufferea la ruta
                   sin tocar s_hRoutes.
                 - HIX_RouteGroup activa el flag, Eval(bBlock),
                   aplica prefijo/scope/mw sobre el buffer, y luego
                   re-llama HIX_RouteAdd (camino normal) por cada
                   entrada — merge atomico, una ruta a la vez con el
                   pattern final.
                 - Grupos anidados: el grupo interior empuja sus
                   entradas al buffer del exterior (sin tocar s_hRoutes)
                   para que el prefijo de ambos se componga.

               Invariantes validados:
                 1) Durante Eval del bloque, s_hRoutes NO contiene las
                    rutas en estado "sin prefijo" (observable via
                    HIX_RouteList).
                 2) Tras salir del grupo, el pattern es prefix + ruta.
                 3) Scope y middleware por defecto se aplican.
                 4) Grupo anidado compone prefijos: /a + /b + /ping.
                 5) Grupo con prefijo vacio deja patterns tal cual.

  Usage      : ./app.exe --cli Audit/E6
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_const.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditE6_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL hSnap

   HIX_MetricsInit()
   HIX_RoutesLoad()
   hSnap := HIX_RoutesSnapshot()

   TRY
      _SafeE6( hCtx, "E6.no.intermediate.visible", {|| _E6_NoIntermediate( hCtx ) } )
      _SafeE6( hCtx, "E6.prefix.applied",          {|| _E6_PrefixApplied(  hCtx ) } )
      _SafeE6( hCtx, "E6.defaults.scope.mw",       {|| _E6_DefaultsScopeMw( hCtx ) } )
      _SafeE6( hCtx, "E6.nested.groups",           {|| _E6_Nested( hCtx ) } )
      _SafeE6( hCtx, "E6.empty.prefix",            {|| _E6_EmptyPrefix( hCtx ) } )
   FINALLY
      HIX_RoutesRestore( hSnap )
   END

   HIX_MetricsClose()

RETURN hCtx


STATIC PROCEDURE _SafeE6( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


// ============================================================
// _E6_NoIntermediate — durante Eval del bloque, un peek a s_hRoutes
// NO debe ver las rutas con pattern sin prefijo.
// ============================================================
STATIC PROCEDURE _E6_NoIntermediate( hCtx )

   LOCAL aSeenInside := {}

   HIX_RouteGroup( "/api/v1", "", "", {||                                          ;
      HIX_RouteAdd( "e6_mid_1", "/items", {|| NIL }, "GET" ),                       ;
      AAdd( aSeenInside, hb_HHasKey( HIX_TestAuditE6_Routes(), "e6_mid_1" ) ),      ;
      HIX_RouteAdd( "e6_mid_2", "/users", {|| NIL }, "GET" ),                       ;
      AAdd( aSeenInside, hb_HHasKey( HIX_TestAuditE6_Routes(), "e6_mid_2" ) )       ;
   }, NIL )

   HixTU_Check( hCtx, Len( aSeenInside ) == 2 .AND. ! aSeenInside[ 1 ] .AND. ! aSeenInside[ 2 ], ;
      "E6: durante bBlock, s_hRoutes NO expone rutas intermedias", ;
      "ambos .F.", ;
      "peeks=" + hb_ValToStr( aSeenInside ) )

   // Tras salir del grupo SI deben existir con el prefijo aplicado
   HixTU_Check( hCtx, hb_HHasKey( HIX_TestAuditE6_Routes(), "e6_mid_1" ), ;
      "E6: tras grupo, e6_mid_1 publicada en s_hRoutes", .T., ;
      hb_HHasKey( HIX_TestAuditE6_Routes(), "e6_mid_1" ) )

RETURN


// ============================================================
// _E6_PrefixApplied — tras el grupo, el pattern debe incluir el prefijo.
// ============================================================
STATIC PROCEDURE _E6_PrefixApplied( hCtx )

   LOCAL hRoutes

   HIX_RouteGroup( "/api/v2", "", "", {||       ;
      HIX_RouteAdd( "e6_pref_items", "/items", {|| NIL }, "GET" ) ;
   }, NIL )

   hRoutes := HIX_TestAuditE6_Routes()

   HixTU_Check( hCtx, hb_HHasKey( hRoutes, "e6_pref_items" ), ;
      "E6: ruta publicada tras grupo", .T., hb_HHasKey( hRoutes, "e6_pref_items" ) )

   IF hb_HHasKey( hRoutes, "e6_pref_items" )

      HixTU_Check( hCtx, hRoutes[ "e6_pref_items" ][ "pattern" ] == "/api/v2/items", ;
         "E6: pattern = prefix + ruta", "/api/v2/items", ;
         hRoutes[ "e6_pref_items" ][ "pattern" ] )

   ENDIF

RETURN


// ============================================================
// _E6_DefaultsScopeMw — el grupo aplica scope y mw por defecto.
// ============================================================
STATIC PROCEDURE _E6_DefaultsScopeMw( hCtx )

   LOCAL hRoutes, hR

   HIX_RouteGroup( "/sec", "SecMw", "admin", {||     ;
      HIX_RouteAdd( "e6_sc_a", "/one", {|| NIL }, "GET", "", "" ),      ;
      HIX_RouteAdd( "e6_sc_b", "/two", {|| NIL }, "GET", "OwnMw", "custom" ) ;
   }, NIL )

   hRoutes := HIX_TestAuditE6_Routes()

   // Ruta A: hereda scope y mw del grupo
   hR := hRoutes[ "e6_sc_a" ]
   HixTU_Check( hCtx, hR[ "scope" ] == "admin" .AND. hR[ "middleware" ] == "SecMw", ;
      "E6: ruta A hereda scope+mw del grupo", ;
      "admin / SecMw", hR[ "scope" ] + " / " + hR[ "middleware" ] )

   // Ruta B: mantiene los suyos
   hR := hRoutes[ "e6_sc_b" ]
   HixTU_Check( hCtx, hR[ "scope" ] == "custom" .AND. hR[ "middleware" ] == "OwnMw", ;
      "E6: ruta B mantiene sus propios scope+mw", ;
      "custom / OwnMw", hR[ "scope" ] + " / " + hR[ "middleware" ] )

RETURN


// ============================================================
// _E6_Nested — grupos anidados componen prefijos.
// ============================================================
STATIC PROCEDURE _E6_Nested( hCtx )

   LOCAL hRoutes

   HIX_RouteGroup( "/a", "", "", {||       ;
      HIX_RouteGroup( "/b", "", "", {||    ;
         HIX_RouteAdd( "e6_nested", "/ping", {|| NIL }, "GET" ) ;
      }, NIL ) ;
   }, NIL )

   hRoutes := HIX_TestAuditE6_Routes()

   HixTU_Check( hCtx, hb_HHasKey( hRoutes, "e6_nested" ), ;
      "E6: grupo anidado publica la ruta", .T., hb_HHasKey( hRoutes, "e6_nested" ) )

   IF hb_HHasKey( hRoutes, "e6_nested" )

      HixTU_Check( hCtx, hRoutes[ "e6_nested" ][ "pattern" ] == "/a/b/ping", ;
         "E6: grupo anidado compone prefijos", "/a/b/ping", ;
         hRoutes[ "e6_nested" ][ "pattern" ] )

   ENDIF

RETURN


// ============================================================
// _E6_EmptyPrefix — sin prefijo, el pattern queda tal cual.
// ============================================================
STATIC PROCEDURE _E6_EmptyPrefix( hCtx )

   LOCAL hRoutes

   HIX_RouteGroup( "", "", "", {||       ;
      HIX_RouteAdd( "e6_noprefix", "/raw", {|| NIL }, "GET" ) ;
   }, NIL )

   hRoutes := HIX_TestAuditE6_Routes()

   IF hb_HHasKey( hRoutes, "e6_noprefix" )

      HixTU_Check( hCtx, hRoutes[ "e6_noprefix" ][ "pattern" ] == "/raw", ;
         "E6: grupo sin prefijo deja pattern intacto", "/raw", ;
         hRoutes[ "e6_noprefix" ][ "pattern" ] )

   ELSE
      HixTU_Check( hCtx, .F., "E6: ruta sin prefijo publicada", .T., .F. )

   ENDIF

RETURN


// ============================================================
// Helper: snapshot clona el hash de rutas para poder consultarlo.
// ============================================================
FUNCTION HIX_TestAuditE6_Routes()

   LOCAL hSnap := HIX_RoutesSnapshot()

RETURN hSnap[ "routes" ]
