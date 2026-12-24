/*-----------------------------------------------------------
  File ......: hix_test_audit_e2.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding E2 — "SSE sin auth
               por canal: cualquier cliente podia suscribirse a
               cualquier channel sin verificacion".

               Fix v2.5.37: callback opcional HIX_SseChannelAuthSet.
               HIX_SseChannelAuthCheck evalua el callback con (oReq,
               cChannel) y retorna .T. (abre stream) o .F. (403).
               Sin callback registrado: backward compat (abierto).

  Usage      : ./app.exe --cli Audit/E2
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_const.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditE2_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _SafeE2( hCtx, "E2.no.callback.open",     {|| _E2_NoCallback(   hCtx ) } )
      _SafeE2( hCtx, "E2.callback.allow",       {|| _E2_Allow(        hCtx ) } )
      _SafeE2( hCtx, "E2.callback.deny",        {|| _E2_Deny(         hCtx ) } )
      _SafeE2( hCtx, "E2.callback.by.channel",  {|| _E2_PerChannel(   hCtx ) } )
      _SafeE2( hCtx, "E2.callback.unset",       {|| _E2_Unset(        hCtx ) } )
   FINALLY
      HIX_SseChannelAuthSet( NIL )
   END

   HIX_MetricsClose()

RETURN hCtx


STATIC PROCEDURE _SafeE2( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


STATIC PROCEDURE _E2_NoCallback( hCtx )
   // [A-10] fail-closed: sin callback registrado se rechaza.
   HIX_SseChannelAuthSet( NIL )
   HixTU_Check( hCtx, ! HIX_SseChannelAuthCheck( NIL, "any" ), ;
      "E2: sin callback -> denegado (A-10 fail-closed)", .T., .F. )
RETURN

STATIC PROCEDURE _E2_Allow( hCtx )
   HIX_SseChannelAuthSet( {|oReq, cCh| .T. } )
   HixTU_Check( hCtx, HIX_SseChannelAuthCheck( NIL, "public" ), ;
      "E2: callback .T. -> autorizado", .T., .F. )
RETURN

STATIC PROCEDURE _E2_Deny( hCtx )
   HIX_SseChannelAuthSet( {|oReq, cCh| .F. } )
   HixTU_Check( hCtx, ! HIX_SseChannelAuthCheck( NIL, "private" ), ;
      "E2: callback .F. -> rechazado", .T., .F. )
RETURN

STATIC PROCEDURE _E2_PerChannel( hCtx )
   HIX_SseChannelAuthSet( {|oReq, cCh| cCh == "public" } )
   HixTU_Check( hCtx, HIX_SseChannelAuthCheck( NIL, "public" ), ;
      "E2: 'public' -> autorizado", .T., .F. )
   HixTU_Check( hCtx, ! HIX_SseChannelAuthCheck( NIL, "private" ), ;
      "E2: 'private' -> rechazado", .T., .F. )
RETURN

STATIC PROCEDURE _E2_Unset( hCtx )
   // [A-10] reset a NIL vuelve al estado fail-closed por defecto.
   HIX_SseChannelAuthSet( {|oReq, cCh| .F. } )
   HIX_SseChannelAuthSet( NIL )
   HixTU_Check( hCtx, ! HIX_SseChannelAuthCheck( NIL, "any" ), ;
      "E2: reset a NIL -> fail-closed por defecto", .T., .F. )
RETURN
