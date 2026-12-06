/*-----------------------------------------------------------
  File ......: hix_test_audit_c6.prg
  Author.....: Charly 9000
  Created....: 2026-11-25
  Description: Regression test for audit finding C6 — HIX_WsHandshake
               solo verificaba Sec-WebSocket-Key presente. Un cliente
               podia hacer POST /ws con esa cabecera y recibir 101
               (sin Upgrade, sin Connection, sin Version:13, sin key
               de 16 bytes). Tras el fix, el handshake valida los 6
               requisitos de RFC 6455 §4.1 antes de emitir 101.
  Usage      : ./app.exe --cli Audit/C06
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"

STATIC FUNCTION _MakeReq( cMethod, cProto, hHeaders )
   LOCAL oReq := TMockRequest():New( "/ws", cMethod )
   LOCAL cKey
   oReq:cProtocol := cProto
   oReq:oIO       := TMockIO():New()
   FOR EACH cKey IN hb_HKeys( hHeaders )
      oReq:hHeaders[ Lower( cKey ) ] := hHeaders[ cKey ]
   NEXT
RETURN oReq

STATIC FUNCTION _ValidKey()
   // 16 bytes codificados en base64 — RFC 6455 ejemplo canonico
RETURN "dGhlIHNhbXBsZSBub25jZQ=="

FUNCTION HIX_TestAuditC6_Run()
   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()
   HIX_ZombieInit()

   _TestMethodNotGet( hCtx )
   _TestHttpVersion( hCtx )
   _TestNoUpgrade( hCtx )
   _TestNoConnection( hCtx )
   _TestBadVersion( hCtx )
   _TestBadKey( hCtx )
   _TestNoKey( hCtx )
   _TestValid( hCtx )

RETURN hCtx

// ------------------------------------------------------------
// Method != GET -> 400
// ------------------------------------------------------------
STATIC PROCEDURE _TestMethodNotGet( hCtx )
   LOCAL oReq := _MakeReq( "POST", "HTTP/1.1", { ;
      "upgrade"               => "websocket", ;
      "connection"            => "Upgrade", ;
      "sec-websocket-version" => "13", ;
      "sec-websocket-key"     => _ValidKey() ;
   } )
   LOCAL lRes := HIX_WsHandshake( oReq )
   HixTU_Check( hCtx, ! lRes, "C6: POST handshake rechazado", ".F.", iif( lRes, ".T.", ".F." ) )
   HixTU_Check( hCtx, "HTTP/1.1 400" $ oReq:oIO:cWritten, ;
      "C6: POST responde 400", "HTTP/1.1 400", Left( oReq:oIO:cWritten, 12 ) )
   HixTU_Check( hCtx, ! ( "101 Switching" $ oReq:oIO:cWritten ), ;
      "C6: POST NO emite 101", "no 101", iif( "101 Switching" $ oReq:oIO:cWritten, "101!", "ok" ) )
RETURN

// ------------------------------------------------------------
// HTTP/1.0 -> 400
// ------------------------------------------------------------
STATIC PROCEDURE _TestHttpVersion( hCtx )
   LOCAL oReq := _MakeReq( "GET", "HTTP/1.0", { ;
      "upgrade"               => "websocket", ;
      "connection"            => "Upgrade", ;
      "sec-websocket-version" => "13", ;
      "sec-websocket-key"     => _ValidKey() ;
   } )
   LOCAL lRes := HIX_WsHandshake( oReq )
   HixTU_Check( hCtx, ! lRes, "C6: HTTP/1.0 rechazado", ".F.", iif( lRes, ".T.", ".F." ) )
   HixTU_Check( hCtx, "HTTP/1.1 400" $ oReq:oIO:cWritten, ;
      "C6: HTTP/1.0 responde 400", "HTTP/1.1 400", Left( oReq:oIO:cWritten, 12 ) )
RETURN

// ------------------------------------------------------------
// Sin Upgrade: websocket -> 400
// ------------------------------------------------------------
STATIC PROCEDURE _TestNoUpgrade( hCtx )
   LOCAL oReq := _MakeReq( "GET", "HTTP/1.1", { ;
      "connection"            => "Upgrade", ;
      "sec-websocket-version" => "13", ;
      "sec-websocket-key"     => _ValidKey() ;
   } )
   LOCAL lRes := HIX_WsHandshake( oReq )
   HixTU_Check( hCtx, ! lRes, "C6: falta Upgrade rechazado", ".F.", iif( lRes, ".T.", ".F." ) )
   HixTU_Check( hCtx, "HTTP/1.1 400" $ oReq:oIO:cWritten, ;
      "C6: falta Upgrade responde 400", "HTTP/1.1 400", Left( oReq:oIO:cWritten, 12 ) )
RETURN

// ------------------------------------------------------------
// Sin Connection: Upgrade -> 400
// ------------------------------------------------------------
STATIC PROCEDURE _TestNoConnection( hCtx )
   LOCAL oReq := _MakeReq( "GET", "HTTP/1.1", { ;
      "upgrade"               => "websocket", ;
      "connection"            => "keep-alive", ;
      "sec-websocket-version" => "13", ;
      "sec-websocket-key"     => _ValidKey() ;
   } )
   LOCAL lRes := HIX_WsHandshake( oReq )
   HixTU_Check( hCtx, ! lRes, "C6: Connection:keep-alive rechazado", ".F.", iif( lRes, ".T.", ".F." ) )
   HixTU_Check( hCtx, "HTTP/1.1 400" $ oReq:oIO:cWritten, ;
      "C6: Connection:keep-alive responde 400", "HTTP/1.1 400", Left( oReq:oIO:cWritten, 12 ) )
RETURN

// ------------------------------------------------------------
// Sec-WebSocket-Version != 13 -> 400
// ------------------------------------------------------------
STATIC PROCEDURE _TestBadVersion( hCtx )
   LOCAL oReq := _MakeReq( "GET", "HTTP/1.1", { ;
      "upgrade"               => "websocket", ;
      "connection"            => "Upgrade", ;
      "sec-websocket-version" => "8", ;
      "sec-websocket-key"     => _ValidKey() ;
   } )
   LOCAL lRes := HIX_WsHandshake( oReq )
   HixTU_Check( hCtx, ! lRes, "C6: Version 8 rechazado", ".F.", iif( lRes, ".T.", ".F." ) )
   HixTU_Check( hCtx, "HTTP/1.1 400" $ oReq:oIO:cWritten, ;
      "C6: Version 8 responde 400", "HTTP/1.1 400", Left( oReq:oIO:cWritten, 12 ) )
RETURN

// ------------------------------------------------------------
// Sec-WebSocket-Key no base64 de 16 bytes -> 400
// ------------------------------------------------------------
STATIC PROCEDURE _TestBadKey( hCtx )
   LOCAL oReq := _MakeReq( "GET", "HTTP/1.1", { ;
      "upgrade"               => "websocket", ;
      "connection"            => "Upgrade", ;
      "sec-websocket-version" => "13", ;
      "sec-websocket-key"     => "x" ;
   } )
   LOCAL lRes := HIX_WsHandshake( oReq )
   HixTU_Check( hCtx, ! lRes, "C6: key 'x' rechazada", ".F.", iif( lRes, ".T.", ".F." ) )
   HixTU_Check( hCtx, "HTTP/1.1 400" $ oReq:oIO:cWritten, ;
      "C6: key invalida responde 400", "HTTP/1.1 400", Left( oReq:oIO:cWritten, 12 ) )
RETURN

// ------------------------------------------------------------
// Sin Sec-WebSocket-Key -> 400
// ------------------------------------------------------------
STATIC PROCEDURE _TestNoKey( hCtx )
   LOCAL oReq := _MakeReq( "GET", "HTTP/1.1", { ;
      "upgrade"               => "websocket", ;
      "connection"            => "Upgrade", ;
      "sec-websocket-version" => "13" ;
   } )
   LOCAL lRes := HIX_WsHandshake( oReq )
   HixTU_Check( hCtx, ! lRes, "C6: sin key rechazado", ".F.", iif( lRes, ".T.", ".F." ) )
   HixTU_Check( hCtx, "HTTP/1.1 400" $ oReq:oIO:cWritten, ;
      "C6: sin key responde 400", "HTTP/1.1 400", Left( oReq:oIO:cWritten, 12 ) )
RETURN

// ------------------------------------------------------------
// Handshake valido -> 101 Switching Protocols
// ------------------------------------------------------------
STATIC PROCEDURE _TestValid( hCtx )
   LOCAL oReq := _MakeReq( "GET", "HTTP/1.1", { ;
      "upgrade"               => "websocket", ;
      "connection"            => "Upgrade", ;
      "sec-websocket-version" => "13", ;
      "sec-websocket-key"     => _ValidKey() ;
   } )
   LOCAL lRes := HIX_WsHandshake( oReq )
   HixTU_Check( hCtx, lRes, "C6: handshake valido aceptado", ".T.", iif( lRes, ".T.", ".F." ) )
   HixTU_Check( hCtx, "101 Switching Protocols" $ oReq:oIO:cWritten, ;
      "C6: emite 101 Switching Protocols", "101", ;
      iif( "101 Switching Protocols" $ oReq:oIO:cWritten, "ok", Left( oReq:oIO:cWritten, 30 ) ) )
   // Accept canonico RFC 6455 §1.3 para key=dGhlIHNhbXBsZSBub25jZQ==
   HixTU_Check( hCtx, "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=" $ oReq:oIO:cWritten, ;
      "C6: Sec-WebSocket-Accept correcto", "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", "missing" )
RETURN
