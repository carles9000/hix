/*-----------------------------------------------------------
  File ......: hix_test_audit_e9.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding E9 — "Route patterns
               no escapan metacaracteres regex fuera de grupos".

               Fix v2.5.47:
                 - _HixPatternToRegexp ahora escapa TODOS los
                   metacaracteres regex fuera de parentesis:
                   . + ? { } [ ] | ^ $ \
                 - Antes solo `.` iba escapado. `+`, `?`, `{,}`, `|`
                   llegaban al regex engine como quantifiers/alternation,
                   permitiendo matches ambiguos y backtracking.
                 - Dentro de () seguimos respetando el regex del usuario
                   (feature existente: `/items/:id([0-9]+)`).

               Invariantes:
                 1) `/api/v1+beta` matchea literal "v1+beta", NO "v1bbbbeta".
                 2) `/api[test]` matchea literal "[test]".
                 3) `/items/:id([0-9]+)` sigue funcionando (grupo regex intacto).
                 4) `/a.b` matchea "a.b" literal (regresion check A1.25).
                 5) `*` fuera de grupos sigue siendo wildcard path.
                 6) `|` no permite alternation — `/foo|bar` NO matchea "/foo".

  Usage      : ./app.exe --cli Audit/E09
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_const.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditE9_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _SafeE9( hCtx, "E9.plus.literal",    {|| _E9_Plus( hCtx )    } )
      _SafeE9( hCtx, "E9.qmark.literal",   {|| _E9_Qmark( hCtx )   } )
      _SafeE9( hCtx, "E9.brackets.literal",{|| _E9_Brackets( hCtx )} )
      _SafeE9( hCtx, "E9.brace.literal",   {|| _E9_Brace( hCtx )   } )
      _SafeE9( hCtx, "E9.pipe.literal",    {|| _E9_Pipe( hCtx )    } )
      _SafeE9( hCtx, "E9.dot.literal",     {|| _E9_Dot( hCtx )     } )
      _SafeE9( hCtx, "E9.group.preserved", {|| _E9_Group( hCtx )   } )
      _SafeE9( hCtx, "E9.star.wildcard",   {|| _E9_Star( hCtx )    } )
   FINALLY
      HIX_MetricsClose()
   END

RETURN hCtx


STATIC PROCEDURE _SafeE9( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


// Helper: convierte pattern y matchea cPath, retorna .T./.F.
STATIC FUNCTION _E9_Match( cPattern, cPath )

   LOCAL cRe := HIX_PatternToRegexpForTest( cPattern )

   // _HixPatternToRegexp no envuelve con ^$ — anclamos aqui para que
   // el match sea estricto (misma semantica que HIX_RouteDispatch).
RETURN ! Empty( hb_regex( "^" + cRe + "$", cPath ) )


// ============================================================
// _E9_Plus — `+` NO actua como quantifier
// ============================================================
STATIC PROCEDURE _E9_Plus( hCtx )

   HixTU_Check( hCtx, _E9_Match( "/api/v1+beta", "/api/v1+beta" ), ;
      "E9: '/api/v1+beta' matchea literal", .T., ;
      _E9_Match( "/api/v1+beta", "/api/v1+beta" ) )

   // Si `+` fuera quantifier, "/api/v111beta" matchearia (una o mas '1').
   HixTU_Check( hCtx, ! _E9_Match( "/api/v1+beta", "/api/v111beta" ), ;
      "E9: '+' NO actua como quantifier", .F., ;
      _E9_Match( "/api/v1+beta", "/api/v111beta" ) )

RETURN


// ============================================================
// _E9_Qmark — `?` NO actua como opcional
// ============================================================
STATIC PROCEDURE _E9_Qmark( hCtx )

   HixTU_Check( hCtx, _E9_Match( "/api/test?x", "/api/test?x" ), ;
      "E9: '/api/test?x' matchea literal", .T., ;
      _E9_Match( "/api/test?x", "/api/test?x" ) )

   // Si `?` fuera opcional, "/api/tesx" matchearia (t opcional).
   HixTU_Check( hCtx, ! _E9_Match( "/api/test?x", "/api/tesx" ), ;
      "E9: '?' NO hace el char previo opcional", .F., ;
      _E9_Match( "/api/test?x", "/api/tesx" ) )

RETURN


// ============================================================
// _E9_Brackets — `[` y `]` NO forman character class
// ============================================================
STATIC PROCEDURE _E9_Brackets( hCtx )

   HixTU_Check( hCtx, _E9_Match( "/api/[a-z]", "/api/[a-z]" ), ;
      "E9: '[a-z]' matchea literal", .T., ;
      _E9_Match( "/api/[a-z]", "/api/[a-z]" ) )

   HixTU_Check( hCtx, ! _E9_Match( "/api/[a-z]", "/api/m" ), ;
      "E9: '[a-z]' NO matchea char class", .F., ;
      _E9_Match( "/api/[a-z]", "/api/m" ) )

RETURN


// ============================================================
// _E9_Brace — `{,}` NO actua como quantifier range
// ============================================================
STATIC PROCEDURE _E9_Brace( hCtx )

   HixTU_Check( hCtx, _E9_Match( "/api/x{2,3}", "/api/x{2,3}" ), ;
      "E9: 'x{2,3}' matchea literal", .T., ;
      _E9_Match( "/api/x{2,3}", "/api/x{2,3}" ) )

   HixTU_Check( hCtx, ! _E9_Match( "/api/x{2,3}", "/api/xxx" ), ;
      "E9: 'x{2,3}' NO matchea 'xxx'", .F., ;
      _E9_Match( "/api/x{2,3}", "/api/xxx" ) )

RETURN


// ============================================================
// _E9_Pipe — `|` NO actua como alternation
// ============================================================
STATIC PROCEDURE _E9_Pipe( hCtx )

   HixTU_Check( hCtx, _E9_Match( "/foo|bar", "/foo|bar" ), ;
      "E9: '/foo|bar' matchea literal", .T., ;
      _E9_Match( "/foo|bar", "/foo|bar" ) )

   HixTU_Check( hCtx, ! _E9_Match( "/foo|bar", "/foo" ), ;
      "E9: '|' NO permite alternation", .F., ;
      _E9_Match( "/foo|bar", "/foo" ) )

RETURN


// ============================================================
// _E9_Dot — regresion check A1.25: `.` sigue escapado
// ============================================================
STATIC PROCEDURE _E9_Dot( hCtx )

   HixTU_Check( hCtx, _E9_Match( "/v1.0/data", "/v1.0/data" ), ;
      "E9: 'v1.0' matchea literal", .T., ;
      _E9_Match( "/v1.0/data", "/v1.0/data" ) )

   HixTU_Check( hCtx, ! _E9_Match( "/v1.0/data", "/v1X0/data" ), ;
      "E9: '.' NO matchea cualquier char (A1.25)", .F., ;
      _E9_Match( "/v1.0/data", "/v1X0/data" ) )

RETURN


// ============================================================
// _E9_Group — regex dentro de () sigue funcionando
// ============================================================
STATIC PROCEDURE _E9_Group( hCtx )

   HixTU_Check( hCtx, _E9_Match( "/items/:id([0-9]+)", "/items/42" ), ;
      "E9: grupo :id([0-9]+) matchea numeros", .T., ;
      _E9_Match( "/items/:id([0-9]+)", "/items/42" ) )

   HixTU_Check( hCtx, ! _E9_Match( "/items/:id([0-9]+)", "/items/abc" ), ;
      "E9: grupo :id([0-9]+) NO matchea letras", .F., ;
      _E9_Match( "/items/:id([0-9]+)", "/items/abc" ) )

RETURN


// ============================================================
// _E9_Star — wildcard path sigue funcionando
// ============================================================
STATIC PROCEDURE _E9_Star( hCtx )

   HixTU_Check( hCtx, _E9_Match( "/static/*", "/static/css/main.css" ), ;
      "E9: '/static/*' matchea path arbitrario", .T., ;
      _E9_Match( "/static/*", "/static/css/main.css" ) )

RETURN
