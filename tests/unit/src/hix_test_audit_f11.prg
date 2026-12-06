/*-----------------------------------------------------------
  File ......: hix_test_audit_f11.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding F11 — "Parser
               de vistas sigue usando `&()`; migrar
               `ValidateMacroExpr` a `hb_macroBlock`".

               Fix v2.5.58:
                 - `HIX_Parser:ValidateMacroExpr` ahora usa
                   `hb_macroBlock` en lugar del operador `&()`,
                   coherente con `hix_view_transpile.prg:457`.

               Objetivo: homogeneizar la primitiva de validacion
               sintactica. `&()` es parse+eval; `hb_macroBlock` es
               parse-only, superficie minima para syntax check.

               Invariantes:
                 1) Expresiones Harbour validas => lPass == .T.
                 2) Expresiones sintacticamente invalidas => lPass
                    == .F. y aErrors recoge el fallo.
                 3) hb_macroBlock no evalua la expr durante compile
                    (vs &() que podria ser mas agresivo).

  Usage      : ./app.exe --cli Audit/F11
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditF11_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _SafeF11( hCtx, "F11.valid.expr.passes",         {|| _F11_ValidExprPasses( hCtx )  } )
      _SafeF11( hCtx, "F11.invalid.expr.fails",        {|| _F11_InvalidExprFails( hCtx ) } )
      _SafeF11( hCtx, "F11.complex.expr.passes",       {|| _F11_ComplexExprPasses( hCtx ) } )
      _SafeF11( hCtx, "F11.func.call.syntactic.pass",  {|| _F11_FuncCallPasses( hCtx )   } )
   FINALLY
      HIX_MetricsClose()
   END

RETURN hCtx


STATIC PROCEDURE _SafeF11( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


STATIC FUNCTION _MakeParser()
   LOCAL oParser := HIX_Parser():New()
RETURN oParser


// ============================================================
// _F11_ValidExprPasses — expr simple valida.
// ============================================================
STATIC PROCEDURE _F11_ValidExprPasses( hCtx )

   LOCAL oParser := _MakeParser()
   LOCAL aErrors := {}
   LOCAL lPass

   lPass := oParser:ValidateMacroExpr( "Upper( cVar )", 10, @aErrors )

   HixTU_Check( hCtx, lPass, "F11: expr Harbour valida pasa", .T., lPass )
   HixTU_Check( hCtx, Len( aErrors ) == 0, ;
      "F11: aErrors vacio en expr valida", 0, Len( aErrors ) )

RETURN


// ============================================================
// _F11_InvalidExprFails — expr con syntax error.
// hb_macroBlock debe lanzar excepcion; ValidateMacroExpr la
// captura y anade a aErrors.
// ============================================================
STATIC PROCEDURE _F11_InvalidExprFails( hCtx )

   LOCAL oParser := _MakeParser()
   LOCAL aErrors := {}
   LOCAL lPass

   // Sintaxis rota: parentesis desbalanceada.
   lPass := oParser:ValidateMacroExpr( "Upper( cVar", 20, @aErrors )

   HixTU_Check( hCtx, ! lPass, "F11: expr invalida no pasa", .F., lPass )
   HixTU_Check( hCtx, Len( aErrors ) == 1, ;
      "F11: aErrors recoge 1 error", 1, Len( aErrors ) )

   IF Len( aErrors ) >= 1
      HixTU_Check( hCtx, aErrors[ 1 ][ 1 ] == 20, ;
         "F11: nLine preservado en el error", 20, aErrors[ 1 ][ 1 ] )
      HixTU_Check( hCtx, aErrors[ 1 ][ 2 ] == "ERROR", ;
         "F11: severidad ERROR", "ERROR", aErrors[ 1 ][ 2 ] )
   ENDIF

RETURN


// ============================================================
// _F11_ComplexExprPasses — expr Harbour realista.
// ============================================================
STATIC PROCEDURE _F11_ComplexExprPasses( hCtx )

   LOCAL oParser := _MakeParser()
   LOCAL aErrors := {}
   LOCAL lPass

   lPass := oParser:ValidateMacroExpr( "iif( nAge > 18, 'adult', 'minor' )", 30, @aErrors )

   HixTU_Check( hCtx, lPass, "F11: iif con strings pasa", .T., lPass )
   HixTU_Check( hCtx, Len( aErrors ) == 0, ;
      "F11: aErrors vacio en iif complejo", 0, Len( aErrors ) )

RETURN


// ============================================================
// _F11_FuncCallPasses — llamada a funcion pasa syntax check
// aunque la funcion NO exista. Objetivo: hb_macroBlock solo
// parsea, no resuelve simbolos ni evalua. Una funcion inexistente
// es un error de runtime, no de compile.
// ============================================================
STATIC PROCEDURE _F11_FuncCallPasses( hCtx )

   LOCAL oParser := _MakeParser()
   LOCAL aErrors := {}
   LOCAL lPass

   // Funcion inventada — ValidateMacroExpr debe pasar (sintaxis OK).
   lPass := oParser:ValidateMacroExpr( "NonExistentFunc42( cVar )", 40, @aErrors )

   HixTU_Check( hCtx, lPass, ;
      "F11: funcion inexistente pasa validacion sintactica", .T., lPass )

RETURN
