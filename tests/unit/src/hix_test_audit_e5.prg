/*-----------------------------------------------------------
  File ......: hix_test_audit_e5.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding E5 — "LongPoll sin
               auth por canal: cualquier cliente podia suscribirse a
               cualquier channel sin verificacion".

               Fix v2.5.38: callback opcional HIX_LpChannelAuthSet.
               HIX_LpChannelAuthCheck evalua el callback con (oReq,
               cChannel) y retorna .T. (abre wait) o .F. (403).
               Sin callback registrado: backward compat (abierto).

  Usage      : ./app.exe --cli Audit/E5
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_const.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditE5_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _SafeE5( hCtx, "E5.no.callback.open",     {|| _E5_NoCallback( hCtx ) } )
      _SafeE5( hCtx, "E5.callback.allow",       {|| _E5_Allow(      hCtx ) } )
      _SafeE5( hCtx, "E5.callback.deny",        {|| _E5_Deny(       hCtx ) } )
      _SafeE5( hCtx, "E5.callback.by.channel",  {|| _E5_PerChannel( hCtx ) } )
      _SafeE5( hCtx, "E5.callback.unset",       {|| _E5_Unset(      hCtx ) } )
   FINALLY
      HIX_LpChannelAuthSet( NIL )
   END

   HIX_MetricsClose()

RETURN hCtx


STATIC PROCEDURE _SafeE5( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


STATIC PROCEDURE _E5_NoCallback( hCtx )
   // [A-10] fail-closed: sin callback registrado se rechaza.
   HIX_LpChannelAuthSet( NIL )
   HixTU_Check( hCtx, ! HIX_LpChannelAuthCheck( NIL, "any" ), ;
      "E5: sin callback -> denegado (A-10 fail-closed)", .T., .F. )
RETURN

STATIC PROCEDURE _E5_Allow( hCtx )
   HIX_LpChannelAuthSet( {|oReq, cCh| .T. } )
   HixTU_Check( hCtx, HIX_LpChannelAuthCheck( NIL, "public" ), ;
      "E5: callback .T. -> autorizado", .T., .F. )
RETURN

STATIC PROCEDURE _E5_Deny( hCtx )
   HIX_LpChannelAuthSet( {|oReq, cCh| .F. } )
   HixTU_Check( hCtx, ! HIX_LpChannelAuthCheck( NIL, "private" ), ;
      "E5: callback .F. -> rechazado", .T., .F. )
RETURN

STATIC PROCEDURE _E5_PerChannel( hCtx )
   HIX_LpChannelAuthSet( {|oReq, cCh| cCh == "public" } )
   HixTU_Check( hCtx, HIX_LpChannelAuthCheck( NIL, "public" ), ;
      "E5: 'public' -> autorizado", .T., .F. )
   HixTU_Check( hCtx, ! HIX_LpChannelAuthCheck( NIL, "private" ), ;
      "E5: 'private' -> rechazado", .T., .F. )
RETURN

STATIC PROCEDURE _E5_Unset( hCtx )
   // [A-10] reset a NIL vuelve al estado fail-closed por defecto.
   HIX_LpChannelAuthSet( {|oReq, cCh| .F. } )
   HIX_LpChannelAuthSet( NIL )
   HixTU_Check( hCtx, ! HIX_LpChannelAuthCheck( NIL, "any" ), ;
      "E5: reset a NIL -> fail-closed por defecto", .T., .F. )
RETURN
