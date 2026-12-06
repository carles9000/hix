/*-----------------------------------------------------------
  File ......: hix_test_audit_e18.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding E18 — "API routes/add
               aceptaba action = path arbitrario (../../etc/passwd.prg)".

               Fix v2.5.34: nueva funcion pura HIX_RouteActionSafe en
               hix_router.prg. _HixSysRouteAdd la llama antes del
               HIX_RouteAdd final, respondiendo 400 si el path traviesa
               fuera del arbol www/. Ademas hix.routes.add/delete ahora
               van por HIX_AdminMutateCheck (same-origin obligatorio).

  Usage      : ./app.exe --cli Audit/E18
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_const.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditE18_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _SafeE18( hCtx, "E18.empty.ok",             {|| _E18_Empty(          hCtx ) } )
      _SafeE18( hCtx, "E18.registered.ok",        {|| _E18_Registered(     hCtx ) } )
      _SafeE18( hCtx, "E18.relative.ok",          {|| _E18_Relative(       hCtx ) } )
      _SafeE18( hCtx, "E18.class_method.ok",      {|| _E18_ClassMethod(    hCtx ) } )
      _SafeE18( hCtx, "E18.dotdot.leading",       {|| _E18_DotDotLeading(  hCtx ) } )
      _SafeE18( hCtx, "E18.dotdot.middle",        {|| _E18_DotDotMiddle(   hCtx ) } )
      _SafeE18( hCtx, "E18.dotdot.trailing",      {|| _E18_DotDotTrailing( hCtx ) } )
      _SafeE18( hCtx, "E18.dotdot.backslash",     {|| _E18_DotDotBackslash(hCtx ) } )
      _SafeE18( hCtx, "E18.absolute.slash",       {|| _E18_AbsSlash(       hCtx ) } )
      _SafeE18( hCtx, "E18.absolute.backslash",   {|| _E18_AbsBackslash(   hCtx ) } )
      _SafeE18( hCtx, "E18.absolute.drive",       {|| _E18_AbsDrive(       hCtx ) } )
      _SafeE18( hCtx, "E18.null.byte",            {|| _E18_NullByte(       hCtx ) } )
      _SafeE18( hCtx, "E18.control.chars",        {|| _E18_ControlChars(   hCtx ) } )
   FINALLY
   END

   HIX_MetricsClose()

RETURN hCtx


STATIC PROCEDURE _SafeE18( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


STATIC PROCEDURE _E18_Empty( hCtx )
   HixTU_Check( hCtx, HIX_RouteActionSafe( "" ), ;
      "E18: action vacio -> OK", .T., .F. )
RETURN

STATIC PROCEDURE _E18_Registered( hCtx )
   HixTU_Check( hCtx, HIX_RouteActionSafe( "LrAction1" ), ;
      "E18: registered action name -> OK", .T., .F. )
RETURN

STATIC PROCEDURE _E18_Relative( hCtx )
   HixTU_Check( hCtx, HIX_RouteActionSafe( "controllers/home.prg" ), ;
      "E18: relative path -> OK", .T., .F. )
RETURN

STATIC PROCEDURE _E18_ClassMethod( hCtx )
   HixTU_Check( hCtx, HIX_RouteActionSafe( "controllers/index@customer.prg" ), ;
      "E18: method@class.prg -> OK", .T., .F. )
RETURN

STATIC PROCEDURE _E18_DotDotLeading( hCtx )
   HixTU_Check( hCtx, ! HIX_RouteActionSafe( "../foo.prg" ), ;
      "E18: ../foo.prg -> rechazado", .T., .F. )
RETURN

STATIC PROCEDURE _E18_DotDotMiddle( hCtx )
   HixTU_Check( hCtx, ! HIX_RouteActionSafe( "a/../b.prg" ), ;
      "E18: a/../b.prg -> rechazado", .T., .F. )
RETURN

STATIC PROCEDURE _E18_DotDotTrailing( hCtx )
   HixTU_Check( hCtx, ! HIX_RouteActionSafe( "a/.." ), ;
      "E18: a/.. -> rechazado", .T., .F. )
RETURN

STATIC PROCEDURE _E18_DotDotBackslash( hCtx )
   // Backslashes son normalizados a `/` antes del check
   HixTU_Check( hCtx, ! HIX_RouteActionSafe( "..\foo.prg" ), ;
      "E18: ..\foo.prg (backslash) -> rechazado", .T., .F. )
RETURN

STATIC PROCEDURE _E18_AbsSlash( hCtx )
   HixTU_Check( hCtx, ! HIX_RouteActionSafe( "/etc/passwd.prg" ), ;
      "E18: /etc/passwd.prg -> rechazado", .T., .F. )
RETURN

STATIC PROCEDURE _E18_AbsBackslash( hCtx )
   HixTU_Check( hCtx, ! HIX_RouteActionSafe( "\windows\file.prg" ), ;
      "E18: \windows\file.prg -> rechazado", .T., .F. )
RETURN

STATIC PROCEDURE _E18_AbsDrive( hCtx )
   HixTU_Check( hCtx, ! HIX_RouteActionSafe( "C:/users/foo.prg" ), ;
      "E18: C:/users/foo.prg -> rechazado", .T., .F. )
RETURN

STATIC PROCEDURE _E18_NullByte( hCtx )
   HixTU_Check( hCtx, ! HIX_RouteActionSafe( "foo.prg" + Chr(0) + ".txt" ), ;
      "E18: null byte -> rechazado", .T., .F. )
RETURN

STATIC PROCEDURE _E18_ControlChars( hCtx )
   HixTU_Check( hCtx, ! HIX_RouteActionSafe( "foo" + Chr(10) + "bar.prg" ), ;
      "E18: control char (LF) -> rechazado", .T., .F. )
RETURN
