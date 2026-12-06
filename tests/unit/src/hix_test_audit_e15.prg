/*-----------------------------------------------------------
  File ......: hix_test_audit_e15.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding E15 — "open redirect
               via `next` query/form param en admin login".

               Fix v2.5.36: HIX_AdminNextSafe (pura) acepta solo paths
               relativos que empiezan por '/' y no por '//'/'/\'.
               HIX_AdminLoginGet/Post sanean `next` antes de usarlo.

  Usage      : ./app.exe --cli Audit/E15
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_const.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditE15_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _SafeE15( hCtx, "E15.relative.ok",        {|| _E15_Relative(      hCtx ) } )
      _SafeE15( hCtx, "E15.relative.query",     {|| _E15_RelativeQuery( hCtx ) } )
      _SafeE15( hCtx, "E15.external.https",     {|| _E15_ExternalHttps( hCtx ) } )
      _SafeE15( hCtx, "E15.proto.relative",     {|| _E15_ProtoRelative( hCtx ) } )
      _SafeE15( hCtx, "E15.proto.backslash",    {|| _E15_ProtoBackslash( hCtx ) } )
      _SafeE15( hCtx, "E15.javascript",         {|| _E15_JavaScript(    hCtx ) } )
      _SafeE15( hCtx, "E15.empty",              {|| _E15_Empty(         hCtx ) } )
      _SafeE15( hCtx, "E15.not.string",         {|| _E15_NotString(     hCtx ) } )
      _SafeE15( hCtx, "E15.too.long",           {|| _E15_TooLong(       hCtx ) } )
      _SafeE15( hCtx, "E15.control.char",       {|| _E15_ControlChar(   hCtx ) } )
   FINALLY
   END

   HIX_MetricsClose()

RETURN hCtx


STATIC PROCEDURE _SafeE15( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


STATIC PROCEDURE _E15_Relative( hCtx )
   HixTU_Check( hCtx, HIX_AdminNextSafe( "/hix-status" ) == "/hix-status", ;
      "E15: /hix-status conservado", "/hix-status", HIX_AdminNextSafe( "/hix-status" ) )
RETURN

STATIC PROCEDURE _E15_RelativeQuery( hCtx )
   HixTU_Check( hCtx, HIX_AdminNextSafe( "/hix-trace?mod=x" ) == "/hix-trace?mod=x", ;
      "E15: /hix-trace?mod=x conservado", "/hix-trace?mod=x", HIX_AdminNextSafe( "/hix-trace?mod=x" ) )
RETURN

STATIC PROCEDURE _E15_ExternalHttps( hCtx )
   // cualquier URL absoluta debe caer al fallback
   HixTU_Check( hCtx, HIX_AdminNextSafe( "https://evil.com/x" ) == HIX_PATH_STATUS, ;
      "E15: https://evil.com/x -> fallback", HIX_PATH_STATUS, HIX_AdminNextSafe( "https://evil.com/x" ) )
RETURN

STATIC PROCEDURE _E15_ProtoRelative( hCtx )
   HixTU_Check( hCtx, HIX_AdminNextSafe( "//evil.com/x" ) == HIX_PATH_STATUS, ;
      "E15: //evil.com/x (protocol-relative) -> fallback", HIX_PATH_STATUS, HIX_AdminNextSafe( "//evil.com/x" ) )
RETURN

STATIC PROCEDURE _E15_ProtoBackslash( hCtx )
   HixTU_Check( hCtx, HIX_AdminNextSafe( "/\evil.com/x" ) == HIX_PATH_STATUS, ;
      "E15: /\evil.com/x -> fallback", HIX_PATH_STATUS, HIX_AdminNextSafe( "/\evil.com/x" ) )
RETURN

STATIC PROCEDURE _E15_JavaScript( hCtx )
   // "javascript:" no empieza por '/' -> directo al fallback
   HixTU_Check( hCtx, HIX_AdminNextSafe( "javascript:alert(1)" ) == HIX_PATH_STATUS, ;
      "E15: javascript:... -> fallback", HIX_PATH_STATUS, HIX_AdminNextSafe( "javascript:alert(1)" ) )
RETURN

STATIC PROCEDURE _E15_Empty( hCtx )
   HixTU_Check( hCtx, HIX_AdminNextSafe( "" ) == HIX_PATH_STATUS, ;
      "E15: '' -> fallback", HIX_PATH_STATUS, HIX_AdminNextSafe( "" ) )
RETURN

STATIC PROCEDURE _E15_NotString( hCtx )
   HixTU_Check( hCtx, HIX_AdminNextSafe( NIL ) == HIX_PATH_STATUS, ;
      "E15: NIL -> fallback", HIX_PATH_STATUS, HIX_AdminNextSafe( NIL ) )
RETURN

STATIC PROCEDURE _E15_TooLong( hCtx )
   HixTU_Check( hCtx, HIX_AdminNextSafe( "/" + Replicate( "x", 300 ) ) == HIX_PATH_STATUS, ;
      "E15: > 256 bytes -> fallback", HIX_PATH_STATUS, HIX_AdminNextSafe( "/" + Replicate( "x", 300 ) ) )
RETURN

STATIC PROCEDURE _E15_ControlChar( hCtx )
   HixTU_Check( hCtx, HIX_AdminNextSafe( "/foo" + Chr(10) + "bar" ) == HIX_PATH_STATUS, ;
      "E15: control char (LF) -> fallback", HIX_PATH_STATUS, HIX_AdminNextSafe( "/foo" + Chr(10) + "bar" ) )
RETURN
