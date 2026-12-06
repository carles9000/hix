/*-----------------------------------------------------------
  File ......: hix_test_audit_e17.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding E17 — "/hix-trace
               aceptaba mod arbitrario y construia JSON concatenando".

               Fix v2.5.35:
               - nueva HIX_TraceModuleSafe (null/control/len <= 64)
               - _HixSysTrace responde 400 si el modulo no es valido
               - serializacion con hb_jsonEncode (escapa " y \)
               - ruta hix.trace envuelta en HIX_AdminMutateCheck

  Usage      : ./app.exe --cli Audit/E17
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_const.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditE17_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _SafeE17( hCtx, "E17.module.simple",      {|| _E17_Simple(      hCtx ) } )
      _SafeE17( hCtx, "E17.module.underscore",  {|| _E17_Underscore(  hCtx ) } )
      _SafeE17( hCtx, "E17.module.empty",       {|| _E17_Empty(       hCtx ) } )
      _SafeE17( hCtx, "E17.module.null.byte",   {|| _E17_NullByte(    hCtx ) } )
      _SafeE17( hCtx, "E17.module.control.lf",  {|| _E17_ControlLF(   hCtx ) } )
      _SafeE17( hCtx, "E17.module.too.long",    {|| _E17_TooLong(     hCtx ) } )
      _SafeE17( hCtx, "E17.module.not.string",  {|| _E17_NotString(   hCtx ) } )
      _SafeE17( hCtx, "E17.json.encode.quote",  {|| _E17_JsonEncode(  hCtx ) } )
   FINALLY
   END

   HIX_MetricsClose()

RETURN hCtx


STATIC PROCEDURE _SafeE17( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


STATIC PROCEDURE _E17_Simple( hCtx )
   HixTU_Check( hCtx, HIX_TraceModuleSafe( "router" ), ;
      "E17: modulo 'router' -> OK", .T., .F. )
RETURN

STATIC PROCEDURE _E17_Underscore( hCtx )
   HixTU_Check( hCtx, HIX_TraceModuleSafe( "my_module" ), ;
      "E17: modulo con underscore -> OK", .T., .F. )
RETURN

STATIC PROCEDURE _E17_Empty( hCtx )
   HixTU_Check( hCtx, ! HIX_TraceModuleSafe( "" ), ;
      "E17: modulo vacio -> rechazado", .T., .F. )
RETURN

STATIC PROCEDURE _E17_NullByte( hCtx )
   HixTU_Check( hCtx, ! HIX_TraceModuleSafe( "foo" + Chr(0) + "bar" ), ;
      "E17: null byte -> rechazado", .T., .F. )
RETURN

STATIC PROCEDURE _E17_ControlLF( hCtx )
   HixTU_Check( hCtx, ! HIX_TraceModuleSafe( "foo" + Chr(10) + "bar" ), ;
      "E17: control char (LF) -> rechazado", .T., .F. )
RETURN

STATIC PROCEDURE _E17_TooLong( hCtx )
   HixTU_Check( hCtx, ! HIX_TraceModuleSafe( Replicate( "x", 65 ) ), ;
      "E17: modulo > 64 bytes -> rechazado", .T., .F. )
RETURN

STATIC PROCEDURE _E17_NotString( hCtx )
   HixTU_Check( hCtx, ! HIX_TraceModuleSafe( NIL ), ;
      "E17: no-string -> rechazado", .T., .F. )
RETURN

STATIC PROCEDURE _E17_JsonEncode( hCtx )
   // hb_jsonEncode debe escapar la comilla dentro del nombre de modulo
   LOCAL cJson, hRound
   LOCAL hState := { => }
   hState[ 'nor"mal' ] := .T.
   hState[ "clean"   ] := .F.
   cJson  := hb_jsonEncode( hState )
   hRound := NIL
   hb_jsonDecode( cJson, @hRound )
   HixTU_Check( hCtx, ValType( hRound ) == "H" .AND. hb_HHasKey( hRound, 'nor"mal' ), ;
      "E17: hb_jsonEncode roundtrip con comilla -> OK", .T., .F. )
RETURN
