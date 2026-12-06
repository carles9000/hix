/*-----------------------------------------------------------
  File ......: hix_test_audit_e16.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding E16 — "Logs permiten
               line-forging con CR/LF inyectado via attacker-controlled
               cPath / cChannel".

               Fix v2.5.48:
                 - Nueva HIX_LogSanitize(cStr, nMax) en hix_logger.prg
                   que strip de CR/LF/control chars (<0x20 excepto tab)
                   y DEL (0x7F). Trunca a nMax bytes (default 256).
                 - Aplicada en:
                   * hix_request.prg: REQ log line (cMethod/cPath/cIP)
                   * hix_sse.prg: SseBroadcast + SSE_CAP_EXCEEDED
                   * hix_longpoll.prg: LongPollPush + LONGPOLL_CAP_EXCEEDED
                   * hix_worker_otros.prg: SSE/LP FORBIDDEN/CAP_REJECT

               Invariantes:
                 1) CR (0x0D) y LF (0x0A) -> "." (no se forjan lineas).
                 2) Control chars <0x20 (excepto TAB 0x09) -> ".".
                 3) DEL (0x7F) -> ".".
                 4) TAB se preserva (util en logs tabulares).
                 5) Caracteres >=0x20 y <0x7F pasan literal.
                 6) Truncado anade "...(+N)" indicando bytes elididos.
                 7) NIL -> "", no throws.

  Usage      : ./app.exe --cli Audit/E16
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_const.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditE16_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _SafeE16( hCtx, "E16.strip.crlf",     {|| _E16_Crlf( hCtx )     } )
      _SafeE16( hCtx, "E16.strip.control",  {|| _E16_Control( hCtx )  } )
      _SafeE16( hCtx, "E16.strip.del",      {|| _E16_Del( hCtx )      } )
      _SafeE16( hCtx, "E16.preserve.tab",   {|| _E16_Tab( hCtx )      } )
      _SafeE16( hCtx, "E16.preserve.ascii", {|| _E16_Ascii( hCtx )    } )
      _SafeE16( hCtx, "E16.truncate.long",  {|| _E16_Truncate( hCtx ) } )
      _SafeE16( hCtx, "E16.nil.empty",      {|| _E16_Nil( hCtx )      } )
   FINALLY
      HIX_MetricsClose()
   END

RETURN hCtx


STATIC PROCEDURE _SafeE16( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


// ============================================================
// _E16_Crlf — CR/LF se sustituyen por "."
// ============================================================
STATIC PROCEDURE _E16_Crlf( hCtx )

   LOCAL cOut := HIX_LogSanitize( "foo" + Chr( 13 ) + Chr( 10 ) + "INJECTED" )

   HixTU_Check( hCtx, cOut == "foo..INJECTED", ;
      "E16: CR+LF -> '..'", "foo..INJECTED", cOut )

   HixTU_Check( hCtx, HIX_LogSanitize( Chr( 10 ) ) == ".", ;
      "E16: solo LF -> '.'", ".", HIX_LogSanitize( Chr( 10 ) ) )

   HixTU_Check( hCtx, HIX_LogSanitize( Chr( 13 ) ) == ".", ;
      "E16: solo CR -> '.'", ".", HIX_LogSanitize( Chr( 13 ) ) )

RETURN


// ============================================================
// _E16_Control — otros control chars se sustituyen
// ============================================================
STATIC PROCEDURE _E16_Control( hCtx )

   // 0x00 null-byte
   HixTU_Check( hCtx, HIX_LogSanitize( "a" + Chr( 0 ) + "b" ) == "a.b", ;
      "E16: null-byte -> '.'", "a.b", HIX_LogSanitize( "a" + Chr( 0 ) + "b" ) )

   // 0x1B escape (ANSI terminal injection)
   HixTU_Check( hCtx, HIX_LogSanitize( Chr( 27 ) + "[31mX" ) == ".[31mX", ;
      "E16: ESC (0x1B) -> '.'", ".[31mX", HIX_LogSanitize( Chr( 27 ) + "[31mX" ) )

   // 0x08 backspace
   HixTU_Check( hCtx, HIX_LogSanitize( "a" + Chr( 8 ) + "b" ) == "a.b", ;
      "E16: backspace -> '.'", "a.b", HIX_LogSanitize( "a" + Chr( 8 ) + "b" ) )

RETURN


// ============================================================
// _E16_Del — 0x7F DEL se sustituye
// ============================================================
STATIC PROCEDURE _E16_Del( hCtx )

   HixTU_Check( hCtx, HIX_LogSanitize( "a" + Chr( 127 ) + "b" ) == "a.b", ;
      "E16: DEL (0x7F) -> '.'", "a.b", HIX_LogSanitize( "a" + Chr( 127 ) + "b" ) )

RETURN


// ============================================================
// _E16_Tab — TAB (0x09) se preserva (util en logs tabulares)
// ============================================================
STATIC PROCEDURE _E16_Tab( hCtx )

   HixTU_Check( hCtx, HIX_LogSanitize( "a" + Chr( 9 ) + "b" ) == "a" + Chr( 9 ) + "b", ;
      "E16: TAB se preserva", "a<TAB>b", "a" + Chr( 9 ) + "b" )

RETURN


// ============================================================
// _E16_Ascii — ASCII imprimible pasa literal
// ============================================================
STATIC PROCEDURE _E16_Ascii( hCtx )

   LOCAL cIn := "GET /api/users?id=42&name=ana HTTP/1.1"

   HixTU_Check( hCtx, HIX_LogSanitize( cIn ) == cIn, ;
      "E16: ASCII imprimible se preserva", cIn, HIX_LogSanitize( cIn ) )

RETURN


// ============================================================
// _E16_Truncate — strings largos se truncan con marker
// ============================================================
STATIC PROCEDURE _E16_Truncate( hCtx )

   LOCAL cLong := Replicate( "x", 300 )
   LOCAL cOut  := HIX_LogSanitize( cLong, 64 )

   HixTU_Check( hCtx, Len( cOut ) <= 64 + 16, ;
      "E16: truncate limita longitud", "<=80", Len( cOut ) )

   HixTU_Check( hCtx, "...(+236)" $ cOut, ;
      "E16: truncate marca bytes elididos", ".(+236).", cOut )

   // Default nMax=256
   cOut := HIX_LogSanitize( Replicate( "y", 300 ) )
   HixTU_Check( hCtx, "...(+44)" $ cOut, ;
      "E16: truncate default 256", ".(+44).", cOut )

RETURN


// ============================================================
// _E16_Nil — NIL devuelve "" sin throw
// ============================================================
STATIC PROCEDURE _E16_Nil( hCtx )

   HixTU_Check( hCtx, HIX_LogSanitize( NIL ) == "", ;
      "E16: NIL -> ''", "", HIX_LogSanitize( NIL ) )

   HixTU_Check( hCtx, HIX_LogSanitize( "" ) == "", ;
      "E16: '' -> ''", "", HIX_LogSanitize( "" ) )

RETURN
