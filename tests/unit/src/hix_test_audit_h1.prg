/*-----------------------------------------------------------
  File ......: hix_test_audit_h1.prg
  Author.....: Charly 9000
  Created....: 2026-11-28
  Description: Regression test for audit finding H1 — las cabeceras
               de proxy (Forwarded, X-Forwarded-For, X-Real-IP) se
               aceptaban sin validar formato de IP.

               Antes:
                 - El bloque de resolucion en `THixRequest:Read` copiaba
                   literalmente el valor de `Forwarded: for=`, el primer
                   token de `X-Forwarded-For` o el contenido de
                   `X-Real-IP` a `::cRealClientIP` sin comprobar si era
                   una IP valida.
                 - Un proxy mal configurado (o un atacante directo
                   cuando el server es trusted) podia inyectar
                   `attacker'; DROP TABLE; --` en la cabecera y acabar
                   escrito al access log o leido por el rate limiter
                   via `oReq:RealIP()`.

               Fix v2.5.21:
                 (1) Nuevo helper STATIC `_HixIsValidIp(cIP)` que delega
                     en `HIX_IPAddr2Num` — el mismo motor del firewall.
                     Devuelve .T. si el string parsea como IPv4 o IPv6
                     (acepta corchetes y scope ID).
                 (2) Las tres rutas (`Forwarded for=`, cada token de
                     `X-Forwarded-For`, `X-Real-IP`) validan el candidato
                     antes de escribir en `::cRealClientIP`.
                 (3) Si todos los valores son invalidos, `::cRealClientIP`
                     queda vacio y `RealIP()` cae al peer TCP (`::cIP`),
                     que siempre es fiable porque viene del socket.
                 (4) Hook de test `HIX_IsValidIpForTest(cIP)` expone el
                     validador para regresiones futuras.

               Semantica final: lo peor que puede pasar con una cabecera
               malformada es que `RealIP()` reporte el peer TCP real —
               nunca basura inyectable aguas abajo.
  Usage      : ./app.exe --cli Audit/H01
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"

FUNCTION HIX_TestAuditH1_Run()
   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_LoadConfig()
   HIX_MetricsInit()

   TRY
      _SafeRun( hCtx, "H1.ipv4", {|| _TestValidIPv4(    hCtx ) } )
      _SafeRun( hCtx, "H1.ipv6", {|| _TestValidIPv6(    hCtx ) } )
      _SafeRun( hCtx, "H1.v6br", {|| _TestValidIPv6Brkt( hCtx ) } )
      _SafeRun( hCtx, "H1.scp",  {|| _TestValidIPv6Scope( hCtx ) } )
      _SafeRun( hCtx, "H1.nil",  {|| _TestInvalidNil(    hCtx ) } )
      _SafeRun( hCtx, "H1.emp",  {|| _TestInvalidEmpty(  hCtx ) } )
      _SafeRun( hCtx, "H1.inj",  {|| _TestInvalidInjection( hCtx ) } )
      _SafeRun( hCtx, "H1.sql",  {|| _TestInvalidSqlLike( hCtx ) } )
      _SafeRun( hCtx, "H1.crlf", {|| _TestInvalidCrlf(   hCtx ) } )
      _SafeRun( hCtx, "H1.oct",  {|| _TestInvalidOctet(  hCtx ) } )
      _SafeRun( hCtx, "H1.alph", {|| _TestInvalidAlpha(  hCtx ) } )
   FINALLY
      // no state to restore — _HixIsValidIp es pure function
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
// Valid formats — must return .T.
// ============================================================
STATIC PROCEDURE _TestValidIPv4( hCtx )
   LOCAL lOk := HIX_IsValidIpForTest( "192.168.1.1" )
   HixTU_Check( hCtx, lOk, ;
      "H1.1 IPv4 estandar -> .T.", ".T.", iif( lOk, "T", "F" ) )
RETURN

STATIC PROCEDURE _TestValidIPv6( hCtx )
   LOCAL lOk := HIX_IsValidIpForTest( "2001:db8::1" )
   HixTU_Check( hCtx, lOk, ;
      "H1.2 IPv6 comprimida -> .T.", ".T.", iif( lOk, "T", "F" ) )
RETURN

STATIC PROCEDURE _TestValidIPv6Brkt( hCtx )
   LOCAL lOk := HIX_IsValidIpForTest( "[::1]" )
   HixTU_Check( hCtx, lOk, ;
      "H1.3 IPv6 con brackets RFC 2732 -> .T.", ".T.", iif( lOk, "T", "F" ) )
RETURN

STATIC PROCEDURE _TestValidIPv6Scope( hCtx )
   LOCAL lOk := HIX_IsValidIpForTest( "fe80::1%eth0" )
   HixTU_Check( hCtx, lOk, ;
      "H1.4 IPv6 con scope ID -> .T.", ".T.", iif( lOk, "T", "F" ) )
RETURN

// ============================================================
// Invalid formats — must return .F.
// ============================================================
STATIC PROCEDURE _TestInvalidNil( hCtx )
   LOCAL lOk := HIX_IsValidIpForTest( NIL )
   HixTU_Check( hCtx, ! lOk, ;
      "H1.5 NIL -> .F.", ".F.", iif( lOk, "T", "F" ) )
RETURN

STATIC PROCEDURE _TestInvalidEmpty( hCtx )
   LOCAL lOk := HIX_IsValidIpForTest( "" )
   HixTU_Check( hCtx, ! lOk, ;
      "H1.6 cadena vacia -> .F.", ".F.", iif( lOk, "T", "F" ) )
RETURN

STATIC PROCEDURE _TestInvalidInjection( hCtx )
   // Vector clasico de inyeccion via X-Forwarded-For
   LOCAL lOk := HIX_IsValidIpForTest( "attacker'; DROP TABLE users; --" )
   HixTU_Check( hCtx, ! lOk, ;
      "H1.7 SQL injection string -> .F.", ".F.", iif( lOk, "T", "F" ) )
RETURN

STATIC PROCEDURE _TestInvalidSqlLike( hCtx )
   LOCAL lOk := HIX_IsValidIpForTest( "1.2.3.4 OR 1=1" )
   HixTU_Check( hCtx, ! lOk, ;
      "H1.8 IP + SQL fragment -> .F.", ".F.", iif( lOk, "T", "F" ) )
RETURN

STATIC PROCEDURE _TestInvalidCrlf( hCtx )
   // Log injection via CRLF — critico porque RealIP() acaba en access log
   LOCAL lOk := HIX_IsValidIpForTest( "1.2.3.4" + Chr(13) + Chr(10) + "FAKE_LINE" )
   HixTU_Check( hCtx, ! lOk, ;
      "H1.9 CRLF injection -> .F.", ".F.", iif( lOk, "T", "F" ) )
RETURN

STATIC PROCEDURE _TestInvalidOctet( hCtx )
   LOCAL lOk := HIX_IsValidIpForTest( "999.888.0.0" )
   HixTU_Check( hCtx, ! lOk, ;
      "H1.10 octetos > 255 -> .F.", ".F.", iif( lOk, "T", "F" ) )
RETURN

STATIC PROCEDURE _TestInvalidAlpha( hCtx )
   LOCAL lOk := HIX_IsValidIpForTest( "unknown" )
   HixTU_Check( hCtx, ! lOk, ;
      "H1.11 alfabetico -> .F.", ".F.", iif( lOk, "T", "F" ) )
RETURN
