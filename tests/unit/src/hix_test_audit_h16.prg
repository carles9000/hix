/*-----------------------------------------------------------
  File ......: hix_test_audit_h16.prg
  Author.....: Charly 9000
  Created....: 2026-11-28
  Description: Regression test for audit finding H16 — access log
               escribia los campos sin sanear, abriendo log
               injection via request line / headers.

               Antes:
                 - `HIX_AccessLog` concatenaba `cIP`, `cMethod`,
                   `cPath`, `cProtocol` directamente en la linea
                   CLF. Un cliente que lograse colar CR/LF en el
                   path (o un bug upstream que dejase pasar
                   caracteres de control) podia falsificar lineas
                   completas en el log.
                 - El access log usaba `::cIP` (peer TCP) mientras
                   el rate limiter usaba `::RealIP()` — inconsistente
                   para forensics post-mortem.

               Fix v2.5.22:
                 (1) Nuevo helper STATIC `_HixAccessLogSanitize`:
                     - CR / LF / NUL -> "_"
                     - Bytes de control (<0x20) salvo TAB -> "_"
                     - Chr(34) " -> \" (preserva el delimitador CLF)
                 (2) Los cuatro campos pasan por el sanitizador
                     antes de concatenarse en la linea.
                 (3) `HIX_AccessLogSanitizeForTest` como hook.
                 (4) `hix_request.prg` cambia `::cIP` por
                     `::RealIP()` en las dos llamadas a
                     `HIX_AccessLog` — unifica con rate-limit
                     y queda cubierto por la validacion de H1.

  Usage      : ./app.exe --cli Audit/H16
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"

FUNCTION HIX_TestAuditH16_Run()
   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_LoadConfig()
   HIX_MetricsInit()

   TRY
      _SafeRun( hCtx, "H16.nil",  {|| _TestNilBecomesDash(  hCtx ) } )
      _SafeRun( hCtx, "H16.emp",  {|| _TestEmptyBecomesDash( hCtx ) } )
      _SafeRun( hCtx, "H16.ok",   {|| _TestPlainPasses(     hCtx ) } )
      _SafeRun( hCtx, "H16.cr",   {|| _TestCrReplaced(      hCtx ) } )
      _SafeRun( hCtx, "H16.lf",   {|| _TestLfReplaced(      hCtx ) } )
      _SafeRun( hCtx, "H16.nul",  {|| _TestNulReplaced(     hCtx ) } )
      _SafeRun( hCtx, "H16.ctl",  {|| _TestControlReplaced( hCtx ) } )
      _SafeRun( hCtx, "H16.tab",  {|| _TestTabKept(         hCtx ) } )
      _SafeRun( hCtx, "H16.dq",   {|| _TestDoubleQuoteEscaped( hCtx ) } )
      _SafeRun( hCtx, "H16.inj",  {|| _TestFullInjection(   hCtx ) } )
   FINALLY
   END

   HIX_MetricsClose()

RETURN hCtx

STATIC PROCEDURE _SafeRun( hCtx, cTag, bTest )
   LOCAL oErr
   TRY
      Eval( bTest )
   CATCH oErr
      HixTU_Check( hCtx, .F., ;
         cTag + " exception: " + hb_defaultValue( oErr:description, "?" ) + ;
         " @" + hb_defaultValue( oErr:operation, "?" ), ;
         "sin excepcion", "EXC" )
   END
RETURN

// ============================================================
// Casos vacios / normales
// ============================================================
STATIC PROCEDURE _TestNilBecomesDash( hCtx )
   LOCAL cOut := HIX_AccessLogSanitizeForTest( NIL )
   HixTU_Check( hCtx, cOut == "-", ;
      "H16.1 NIL -> '-'", "-", cOut )
RETURN

STATIC PROCEDURE _TestEmptyBecomesDash( hCtx )
   LOCAL cOut := HIX_AccessLogSanitizeForTest( "" )
   HixTU_Check( hCtx, cOut == "-", ;
      "H16.2 cadena vacia -> '-'", "-", cOut )
RETURN

STATIC PROCEDURE _TestPlainPasses( hCtx )
   LOCAL cOut := HIX_AccessLogSanitizeForTest( "/api/users/42" )
   HixTU_Check( hCtx, cOut == "/api/users/42", ;
      "H16.3 path normal sin tocar", "/api/users/42", cOut )
RETURN

// ============================================================
// Inyeccion CRLF / NUL / control
// ============================================================
STATIC PROCEDURE _TestCrReplaced( hCtx )
   LOCAL cIn  := "/x" + Chr(13) + "/y"
   LOCAL cOut := HIX_AccessLogSanitizeForTest( cIn )
   LOCAL cExp := "/x_/y"
   HixTU_Check( hCtx, cOut == cExp, ;
      "H16.4 CR reemplazado por _", cExp, cOut )
RETURN

STATIC PROCEDURE _TestLfReplaced( hCtx )
   LOCAL cIn  := "/x" + Chr(10) + "FAKE"
   LOCAL cOut := HIX_AccessLogSanitizeForTest( cIn )
   LOCAL cExp := "/x_FAKE"
   HixTU_Check( hCtx, cOut == cExp, ;
      "H16.5 LF reemplazado por _", cExp, cOut )
RETURN

STATIC PROCEDURE _TestNulReplaced( hCtx )
   LOCAL cIn  := "a" + Chr(0) + "b"
   LOCAL cOut := HIX_AccessLogSanitizeForTest( cIn )
   LOCAL cExp := "a_b"
   HixTU_Check( hCtx, cOut == cExp, ;
      "H16.6 NUL reemplazado por _", cExp, cOut )
RETURN

STATIC PROCEDURE _TestControlReplaced( hCtx )
   // Chr(1), Chr(7) (BEL), Chr(27) (ESC) — todos < 0x20 excepto TAB
   LOCAL cIn  := "a" + Chr(1) + Chr(7) + Chr(27) + "b"
   LOCAL cOut := HIX_AccessLogSanitizeForTest( cIn )
   LOCAL cExp := "a___b"
   HixTU_Check( hCtx, cOut == cExp, ;
      "H16.7 bytes de control -> _", cExp, cOut )
RETURN

STATIC PROCEDURE _TestTabKept( hCtx )
   // TAB (Chr 9) es un control pero legible — se conserva
   LOCAL cIn  := "a" + Chr(9) + "b"
   LOCAL cOut := HIX_AccessLogSanitizeForTest( cIn )
   HixTU_Check( hCtx, cOut == cIn, ;
      "H16.8 TAB se preserva", "a<TAB>b", "match" )
RETURN

STATIC PROCEDURE _TestDoubleQuoteEscaped( hCtx )
   // " interno -> \" para no romper el delimitador CLF
   LOCAL cIn  := "GET " + Chr(34) + "x"
   LOCAL cOut := HIX_AccessLogSanitizeForTest( cIn )
   LOCAL cExp := "GET \" + Chr(34) + "x"
   HixTU_Check( hCtx, cOut == cExp, ;
      'H16.9 " interno -> \"', "GET \" + Chr(34) + "x", cOut )
RETURN

STATIC PROCEDURE _TestFullInjection( hCtx )
   // Vector completo: path con CR+LF + comilla para emular una linea falsa
   LOCAL cIn  := "/x" + Chr(13) + Chr(10) + ;
                 '1.2.3.4 - - [...] "GET /evil HTTP/1.0" 200'
   LOCAL cOut := HIX_AccessLogSanitizeForTest( cIn )
   // Resultado: CR y LF -> _, comillas escapadas
   LOCAL lClean := ! ( Chr(13) $ cOut ) .AND. ! ( Chr(10) $ cOut )
   LOCAL lEscapedQuote := "\" + Chr(34) $ cOut
   HixTU_Check( hCtx, lClean .AND. lEscapedQuote, ;
      "H16.10 CRLF neutralizado + comilla escapada", ;
      "noCRLF+escaped", ;
      iif( lClean, "T", "F" ) + "/" + iif( lEscapedQuote, "T", "F" ) )
RETURN
