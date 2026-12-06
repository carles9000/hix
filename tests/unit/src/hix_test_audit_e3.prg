/*-----------------------------------------------------------
  File ......: hix_test_audit_e3.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding E3 — "SSE multilinea
               mal formado: HIX_SseBroadcast concatenaba cData con un
               unico `data:` prefix, aunque cData contuviera \n o \r\n".

               Fix v2.5.40: nueva HIX_SseFormatFrame pura — una linea
               `data:` por cada line break del payload. event/id
               descartan \r y \n (no admitidos por spec).

  Usage      : ./app.exe --cli Audit/E3
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_const.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditE3_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   _SafeE3( hCtx, "E3.single.line",  {|| _E3_Single(  hCtx ) } )
   _SafeE3( hCtx, "E3.multiline.lf", {|| _E3_Multi(   hCtx ) } )
   _SafeE3( hCtx, "E3.crlf",         {|| _E3_Crlf(    hCtx ) } )
   _SafeE3( hCtx, "E3.cr.only",      {|| _E3_Cr(      hCtx ) } )
   _SafeE3( hCtx, "E3.empty.data",   {|| _E3_Empty(   hCtx ) } )
   _SafeE3( hCtx, "E3.with.event",   {|| _E3_Event(   hCtx ) } )
   _SafeE3( hCtx, "E3.event.strips", {|| _E3_EvStrip( hCtx ) } )
   _SafeE3( hCtx, "E3.with.id",      {|| _E3_Id(      hCtx ) } )
   _SafeE3( hCtx, "E3.closes.dbl",   {|| _E3_CloseLF( hCtx ) } )

   HIX_MetricsClose()

RETURN hCtx


STATIC PROCEDURE _SafeE3( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN

STATIC PROCEDURE _E3_Single( hCtx )
   LOCAL cFrame := HIX_SseFormatFrame( "hello" )
   // Esperado: "data: hello\n\n"
   HixTU_Check( hCtx, cFrame == "data: hello" + Chr(10) + Chr(10), ;
      "E3: linea simple -> 'data: hello\\n\\n'", ;
      "data: hello\\n\\n", _Visible( cFrame ) )
RETURN

STATIC PROCEDURE _E3_Multi( hCtx )
   LOCAL cFrame := HIX_SseFormatFrame( "a" + Chr(10) + "b" + Chr(10) + "c" )
   HixTU_Check( hCtx, cFrame == "data: a" + Chr(10) + "data: b" + Chr(10) + "data: c" + Chr(10) + Chr(10), ;
      "E3: 3 lineas LF -> 3x data:", ;
      "data: a\\ndata: b\\ndata: c\\n\\n", _Visible( cFrame ) )
RETURN

STATIC PROCEDURE _E3_Crlf( hCtx )
   LOCAL cFrame := HIX_SseFormatFrame( "a" + Chr(13) + Chr(10) + "b" )
   HixTU_Check( hCtx, cFrame == "data: a" + Chr(10) + "data: b" + Chr(10) + Chr(10), ;
      "E3: CRLF normalizado a LF", ;
      "data: a\\ndata: b\\n\\n", _Visible( cFrame ) )
RETURN

STATIC PROCEDURE _E3_Cr( hCtx )
   LOCAL cFrame := HIX_SseFormatFrame( "a" + Chr(13) + "b" )
   HixTU_Check( hCtx, cFrame == "data: a" + Chr(10) + "data: b" + Chr(10) + Chr(10), ;
      "E3: CR normalizado a LF", ;
      "data: a\\ndata: b\\n\\n", _Visible( cFrame ) )
RETURN

STATIC PROCEDURE _E3_Empty( hCtx )
   LOCAL cFrame := HIX_SseFormatFrame( "" )
   // Al menos una linea `data:` vacia + close
   HixTU_Check( hCtx, "data: " $ cFrame .AND. ;
                      Right( cFrame, 2 ) == Chr(10) + Chr(10), ;
      "E3: data vacio -> emite 'data:' + cierre", ;
      "data: ...\\n\\n", _Visible( cFrame ) )
RETURN

STATIC PROCEDURE _E3_Event( hCtx )
   LOCAL cFrame := HIX_SseFormatFrame( "payload", "ping", 0 )
   HixTU_Check( hCtx, cFrame == "event: ping" + Chr(10) + "data: payload" + Chr(10) + Chr(10), ;
      "E3: event: ping + data", ;
      "event: ping\\ndata: payload\\n\\n", _Visible( cFrame ) )
RETURN

STATIC PROCEDURE _E3_EvStrip( hCtx )
   LOCAL cFrame := HIX_SseFormatFrame( "x", "evil" + Chr(10) + "data: forged", 0 )
   // El \n inyectado en event debe desaparecer: un parser SSE solo mira
   // start-of-line, asi que no debe aparecer `\ndata: forged` en el frame
   HixTU_Check( hCtx, ! ( Chr(10) + "data: forged" $ cFrame ), ;
      "E3: event descarta \\n inyectado (no newline antes de 'data: forged')", ;
      "no '\\ndata: forged'", _Visible( cFrame ) )
   HixTU_Check( hCtx, "event: evildata: forged" $ cFrame, ;
      "E3: event queda con \\n stripped (concat)", ;
      "'event: evildata: forged'", _Visible( cFrame ) )
RETURN

STATIC PROCEDURE _E3_Id( hCtx )
   LOCAL cFrame := HIX_SseFormatFrame( "x", "", 42 )
   HixTU_Check( hCtx, cFrame == "id: 42" + Chr(10) + "data: x" + Chr(10) + Chr(10), ;
      "E3: id:42 + data", ;
      "id: 42\\ndata: x\\n\\n", _Visible( cFrame ) )
RETURN

STATIC PROCEDURE _E3_CloseLF( hCtx )
   LOCAL cFrame := HIX_SseFormatFrame( "line1" + Chr(10) + "line2" )
   HixTU_Check( hCtx, Right( cFrame, 2 ) == Chr(10) + Chr(10), ;
      "E3: siempre cierra con \\n\\n", ;
      "\\n\\n al final", _Visible( Right( cFrame, 2 ) ) )
RETURN

STATIC FUNCTION _Visible( cStr )
   LOCAL cOut := StrTran( cStr, Chr(13), "\\r" )
RETURN StrTran( cOut, Chr(10), "\\n" )
