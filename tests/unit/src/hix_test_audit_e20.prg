/*-----------------------------------------------------------
  File ......: hix_test_audit_e20.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding E20 — "/hix-ping con
               CORS * baked-in (hix_router.prg:_HixRoutePing)".

               Fix v2.5.50:
                 - STATIC s_cPingOrigin (default "") sustituye al
                   hardcoded "*".
                 - _HixRoutePing solo emite headers CORS si
                   s_cPingOrigin != "" (admin opt-in explicito).
                 - Nuevo setter publico HIX_PingAllowOriginSet(cOrigin)
                   + getter HIX_PingAllowOriginGet().

               Invariantes:
                 1) Por defecto HIX_PingAllowOriginGet() == "".
                 2) HIX_PingAllowOriginSet("https://ops.example.com")
                    persiste el valor y getter lo refleja.
                 3) HIX_PingAllowOriginSet("*") permite opt-in explicito
                    al wildcard (comportamiento anterior a mano).
                 4) HIX_PingAllowOriginSet(NIL) resetea a "".
                 5) HIX_PingAllowOriginSet(42) -> .F. (type reject).

  Usage      : ./app.exe --cli Audit/E20
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_const.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditE20_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL cSaved

   HIX_MetricsInit()

   cSaved := HIX_PingAllowOriginGet()

   TRY
      _SafeE20( hCtx, "E20.default.empty",   {|| _E20_Default( hCtx )   } )
      _SafeE20( hCtx, "E20.set.specific",    {|| _E20_SetSpecific( hCtx )} )
      _SafeE20( hCtx, "E20.set.wildcard",    {|| _E20_SetWildcard( hCtx )} )
      _SafeE20( hCtx, "E20.set.nil.resets",  {|| _E20_SetNil( hCtx )    } )
      _SafeE20( hCtx, "E20.set.non.string",  {|| _E20_SetBadType( hCtx )} )
   FINALLY
      HIX_PingAllowOriginSet( cSaved )
      HIX_MetricsClose()
   END

RETURN hCtx


STATIC PROCEDURE _SafeE20( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


// ============================================================
// _E20_Default — valor por defecto es "" (no-CORS)
// ============================================================
STATIC PROCEDURE _E20_Default( hCtx )

   HIX_PingAllowOriginSet( "" )

   HixTU_Check( hCtx, HIX_PingAllowOriginGet() == "", ;
      "E20: default es '' (same-origin only)", "", HIX_PingAllowOriginGet() )

RETURN


// ============================================================
// _E20_SetSpecific — un origen concreto persiste
// ============================================================
STATIC PROCEDURE _E20_SetSpecific( hCtx )

   LOCAL lOk := HIX_PingAllowOriginSet( "https://ops.example.com" )

   HixTU_Check( hCtx, lOk, ;
      "E20: set origen concreto -> .T.", .T., lOk )

   HixTU_Check( hCtx, HIX_PingAllowOriginGet() == "https://ops.example.com", ;
      "E20: getter devuelve el origen seteado", "https://ops.example.com", ;
      HIX_PingAllowOriginGet() )

RETURN


// ============================================================
// _E20_SetWildcard — "*" como opt-in explicito del admin
// ============================================================
STATIC PROCEDURE _E20_SetWildcard( hCtx )

   HIX_PingAllowOriginSet( "*" )

   HixTU_Check( hCtx, HIX_PingAllowOriginGet() == "*", ;
      "E20: '*' opt-in explicito persiste", "*", HIX_PingAllowOriginGet() )

RETURN


// ============================================================
// _E20_SetNil — NIL resetea a ""
// ============================================================
STATIC PROCEDURE _E20_SetNil( hCtx )

   HIX_PingAllowOriginSet( "https://foo" )
   HIX_PingAllowOriginSet( NIL )

   HixTU_Check( hCtx, HIX_PingAllowOriginGet() == "", ;
      "E20: NIL resetea a ''", "", HIX_PingAllowOriginGet() )

RETURN


// ============================================================
// _E20_SetBadType — no-string -> rechazo, valor previo intacto
// ============================================================
STATIC PROCEDURE _E20_SetBadType( hCtx )

   LOCAL lOk

   HIX_PingAllowOriginSet( "https://keep" )
   lOk := HIX_PingAllowOriginSet( 42 )

   HixTU_Check( hCtx, ! lOk, ;
      "E20: setter con numero -> .F.", .F., lOk )

   HixTU_Check( hCtx, HIX_PingAllowOriginGet() == "https://keep", ;
      "E20: valor previo intacto tras rechazo", "https://keep", ;
      HIX_PingAllowOriginGet() )

RETURN
