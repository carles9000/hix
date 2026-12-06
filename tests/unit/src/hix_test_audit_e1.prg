/*-----------------------------------------------------------
  File ......: hix_test_audit_e1.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding E1 — "acciones admin
               mutantes expuestas por GET sin verificar Origin".

               Fix v2.5.33: anadido HIX_AdminOriginOk (pure helper) +
               HIX_AdminMutateCheck (wrapper) en hix_admin.prg. Las
               rutas hix.stop / hix.bench_start / hix.bench_stop /
               hix.cache_clear / hix.logout / hix.routes.reload ahora
               requieren same-origin: Origin preferido, Referer como
               fallback. Sin ninguno -> rechazo (salvo opt-in via
               admin.allow_no_origin=true).

               Esta regresion ejercita HIX_AdminOriginOk puro con
               todas las combinaciones de headers.

  Usage      : ./app.exe --cli Audit/E1
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_const.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditE1_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _SafeE1( hCtx, "E1.origin.match.same",        {|| _E1_OriginSame(       hCtx ) } )
      _SafeE1( hCtx, "E1.origin.match.cross",       {|| _E1_OriginCross(      hCtx ) } )
      _SafeE1( hCtx, "E1.origin.null.rejected",     {|| _E1_OriginNull(       hCtx ) } )
      _SafeE1( hCtx, "E1.referer.fallback.same",    {|| _E1_RefererSame(      hCtx ) } )
      _SafeE1( hCtx, "E1.referer.fallback.cross",   {|| _E1_RefererCross(     hCtx ) } )
      _SafeE1( hCtx, "E1.no.headers.rejected",      {|| _E1_NoHeaders(        hCtx ) } )
      _SafeE1( hCtx, "E1.empty.host.rejected",      {|| _E1_EmptyHost(        hCtx ) } )
      _SafeE1( hCtx, "E1.https.scheme.matches",     {|| _E1_HttpsScheme(      hCtx ) } )
   FINALLY
   END

   HIX_MetricsClose()

RETURN hCtx


STATIC PROCEDURE _SafeE1( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


STATIC PROCEDURE _E1_OriginSame( hCtx )
   HixTU_Check( hCtx, ;
      HIX_AdminOriginOk( "http://admin.local", "", "admin.local", "http" ), ;
      "E1: Origin=http://admin.local, Host=admin.local -> OK", .T., .F. )
RETURN

STATIC PROCEDURE _E1_OriginCross( hCtx )
   HixTU_Check( hCtx, ;
      ! HIX_AdminOriginOk( "http://evil.com", "", "admin.local", "http" ), ;
      "E1: Origin cross-origin -> rechazado", .T., .F. )
RETURN

STATIC PROCEDURE _E1_OriginNull( hCtx )
   HixTU_Check( hCtx, ;
      ! HIX_AdminOriginOk( "null", "", "admin.local", "http" ), ;
      "E1: Origin=null (sandbox) -> rechazado", .T., .F. )
RETURN

STATIC PROCEDURE _E1_RefererSame( hCtx )
   HixTU_Check( hCtx, ;
      HIX_AdminOriginOk( "", "http://admin.local/hix-index", "admin.local", "http" ), ;
      "E1: Referer same-origin fallback -> OK", .T., .F. )
RETURN

STATIC PROCEDURE _E1_RefererCross( hCtx )
   HixTU_Check( hCtx, ;
      ! HIX_AdminOriginOk( "", "http://evil.com/x", "admin.local", "http" ), ;
      "E1: Referer cross-origin -> rechazado", .T., .F. )
RETURN

STATIC PROCEDURE _E1_NoHeaders( hCtx )
   // Sin opt-in admin.allow_no_origin, sin Origin ni Referer -> rechazo.
   HixTU_Check( hCtx, ;
      ! HIX_AdminOriginOk( "", "", "admin.local", "http" ), ;
      "E1: sin Origin ni Referer -> rechazado (default)", .T., .F. )
RETURN

STATIC PROCEDURE _E1_EmptyHost( hCtx )
   HixTU_Check( hCtx, ;
      ! HIX_AdminOriginOk( "http://x", "", "", "http" ), ;
      "E1: Host vacio -> rechazado", .T., .F. )
RETURN

STATIC PROCEDURE _E1_HttpsScheme( hCtx )
   HixTU_Check( hCtx, ;
      HIX_AdminOriginOk( "https://admin.local", "", "admin.local", "https" ), ;
      "E1: https://admin.local + scheme=https -> OK", .T., .F. )
RETURN
