/*-----------------------------------------------------------
  File ......: hix_test_audit_b1.prg
  Author.....: Charly 9000
  Created....: 2026-11-28
  Description: Regression tests for audit findings B1/B3/B7 of the
               WebSocket worker loop (v2.5.9):

                 B1 — frame parser hardening (RFC 6455):
                      * rechaza RSV bits != 0 cuando no hay extension
                        negociada (nunca la hay en HIX)
                      * rechaza opcodes reservados (0x3-0x7, 0xB-0xF)
                      * rechaza frames de control > 125B payload
                      * rechaza frames sin bit mask (server MUST receive
                        masked frames)
                      * valida status code en CLOSE (payload != 1 byte;
                        rangos 1000-1011 ex-1004/1005/1006/1016 y
                        3000-4999)
                      * valida payload UTF-8 en TEXT frames completos

                 B3 — exact-read: cada oIO:Read(N,timeout) debe entregar
                      exactamente N bytes; si el peer envia menos y el
                      socket cierra, el decoder aborta la trama en lugar
                      de aceptarla truncada (evita decodificar basura).

                 B7 — CLOSE handshake: el servidor echoa el status code
                      del cliente en el CLOSE de respuesta (2 bytes
                      big-endian) y marca oConn:lClosing para bloquear
                      cualquier data frame posterior.

  Usage      : ./app.exe --cli Audit/B01
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_const.ch"
#include "hix_logger.ch"

// ============================================================
// Mock IO — reemplaza THixIO en tests. Lee de un buffer en memoria
// y devuelve exactamente lo pedido salvo que se agote (NIL).
// Imita la firma de Read(nBytes, nTimeout).
// ============================================================
CLASS THixB1MockIO

   DATA cBuffer      INIT ""
   DATA nPos         INIT 1
   DATA lConnClosed  INIT .F.
   DATA hSocket      INIT NIL
   DATA nShortAt     INIT 0    // si > 0, a esa posicion entrega menos bytes

   METHOD New( cBuf )
   METHOD Read( nBytes, nTimeout )

ENDCLASS

METHOD New( cBuf ) CLASS THixB1MockIO
   ::cBuffer := cBuf
   ::nPos    := 1
RETURN Self

METHOD Read( nBytes, nTimeout ) CLASS THixB1MockIO

   LOCAL cOut
   LOCAL nAvail
   LOCAL nWant := nBytes

   HB_SYMBOL_UNUSED( nTimeout )

   nAvail := Len( ::cBuffer ) - ::nPos + 1

   IF nAvail <= 0
      ::lConnClosed := .T.
      RETURN NIL
   ENDIF

   // Simulación de read corto (B3): entrega menos bytes de los pedidos
   // la primera vez que el lector pide a partir de nShortAt.
   IF ::nShortAt > 0 .AND. ::nPos >= ::nShortAt .AND. nWant > 1
      nWant := 1
      ::nShortAt := 0   // una sola vez
   ENDIF

   nWant := Min( nWant, nAvail )

   cOut    := SubStr( ::cBuffer, ::nPos, nWant )
   ::nPos  += nWant

RETURN cOut

// ============================================================
// Helpers de construccion de frame crudo
// ============================================================
STATIC FUNCTION _MaskedFrame( nOpcode, cPayload, lFin, nRsv )
   LOCAL b1, b2
   LOCAL cMask    := Chr( 1 ) + Chr( 2 ) + Chr( 3 ) + Chr( 4 )
   LOCAL cMasked  := ""
   LOCAL nLen     := Len( cPayload )
   LOCAL cLenExt  := ""
   LOCAL i

   lFin := hb_defaultValue( lFin, .T. )
   nRsv := hb_defaultValue( nRsv, 0 )

   b1 := iif( lFin, 0x80, 0x00 ) + hb_bitAnd( nRsv, 0x70 ) + hb_bitAnd( nOpcode, 0x0F )
   b2 := 0x80   // mask bit

   IF nLen < 126
      b2 += nLen
   ELSEIF nLen < 65536
      b2 += 126
      cLenExt := Chr( Int( nLen / 256 ) ) + Chr( nLen % 256 )
   ENDIF

   FOR i := 1 TO nLen
      cMasked += Chr( hb_bitXor( Asc( SubStr( cPayload, i, 1 ) ), ;
                                 Asc( SubStr( cMask, ( ( i - 1 ) % 4 ) + 1, 1 ) ) ) )
   NEXT

RETURN Chr( b1 ) + Chr( b2 ) + cLenExt + cMask + cMasked

STATIC FUNCTION _UnmaskedFrame( nOpcode, cPayload )
   LOCAL nLen := Len( cPayload )
RETURN Chr( 0x80 + hb_bitAnd( nOpcode, 0x0F ) ) + Chr( nLen ) + cPayload

// Opcodes WS (los simbolos reales son STATIC en hix_worker_ws.prg)
#define _WS_OP_CONTINUATION  0x0
#define _WS_OP_TEXT          0x1
#define _WS_OP_BINARY        0x2
#define _WS_OP_CLOSE         0x8
#define _WS_OP_PING          0x9
#define _WS_OP_PONG          0xA

// ============================================================
// Entry point
// ============================================================
FUNCTION HIX_TestAuditB1_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   // B1 — close code validator
   _SafeB1( hCtx, "B1.closecode",    {|| _B1_CloseCodes(       hCtx ) } )

   // B1 — UTF-8 validator
   _SafeB1( hCtx, "B1.utf8",         {|| _B1_Utf8(             hCtx ) } )

   // B1 — frame parser (via decoder + mock IO)
   _SafeB1( hCtx, "B1.rsv",          {|| _B1_RsvBits(          hCtx ) } )
   _SafeB1( hCtx, "B1.resop",        {|| _B1_ReservedOpcodes(  hCtx ) } )
   _SafeB1( hCtx, "B1.ctrlsize",     {|| _B1_ControlOverSize(  hCtx ) } )
   _SafeB1( hCtx, "B1.nomask",       {|| _B1_Unmasked(         hCtx ) } )
   _SafeB1( hCtx, "B1.close1b",      {|| _B1_CloseOneByte(     hCtx ) } )
   _SafeB1( hCtx, "B1.closebad",     {|| _B1_CloseInvalidCode( hCtx ) } )
   _SafeB1( hCtx, "B1.closeok",      {|| _B1_CloseValidCode(   hCtx ) } )
   _SafeB1( hCtx, "B1.textutf8bad",  {|| _B1_TextInvalidUtf8(  hCtx ) } )
   _SafeB1( hCtx, "B1.textutf8ok",   {|| _B1_TextValidUtf8(    hCtx ) } )

   // B3 — short-read enforcement
   _SafeB1( hCtx, "B3.shortread",    {|| _B3_ShortRead(        hCtx ) } )

   // B7 — close code echo + lClosing
   _SafeB1( hCtx, "B7.echo",         {|| _B7_CloseEcho(        hCtx ) } )
   _SafeB1( hCtx, "B7.empty",        {|| _B7_CloseEmpty(       hCtx ) } )

   HIX_MetricsClose()

RETURN hCtx

STATIC PROCEDURE _SafeB1( hCtx, cTag, bTest )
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
// B1 — close code validator (RFC 6455 §7.4)
// ============================================================
STATIC PROCEDURE _B1_CloseCodes( hCtx )

   // Valid: 1000-1011 excepto 1004/1005/1006
   HixTU_Check( hCtx, HIX_WsIsValidCloseCode( 1000 ), ;
      "B1.1 close 1000 (normal) -> valido", .T., HIX_WsIsValidCloseCode( 1000 ) )
   HixTU_Check( hCtx, HIX_WsIsValidCloseCode( 1001 ), ;
      "B1.1 close 1001 (going away) -> valido", .T., HIX_WsIsValidCloseCode( 1001 ) )
   HixTU_Check( hCtx, HIX_WsIsValidCloseCode( 1011 ), ;
      "B1.1 close 1011 (server error) -> valido", .T., HIX_WsIsValidCloseCode( 1011 ) )
   HixTU_Check( hCtx, HIX_WsIsValidCloseCode( 3000 ), ;
      "B1.1 close 3000 (IANA bottom) -> valido", .T., HIX_WsIsValidCloseCode( 3000 ) )
   HixTU_Check( hCtx, HIX_WsIsValidCloseCode( 4999 ), ;
      "B1.1 close 4999 (app top) -> valido", .T., HIX_WsIsValidCloseCode( 4999 ) )

   // Invalid: reserved endpoint-side
   HixTU_Check( hCtx, ! HIX_WsIsValidCloseCode( 1004 ), ;
      "B1.1 close 1004 (reserved) -> invalido", .F., HIX_WsIsValidCloseCode( 1004 ) )
   HixTU_Check( hCtx, ! HIX_WsIsValidCloseCode( 1005 ), ;
      "B1.1 close 1005 (no status rcvd) -> invalido", .F., HIX_WsIsValidCloseCode( 1005 ) )
   HixTU_Check( hCtx, ! HIX_WsIsValidCloseCode( 1006 ), ;
      "B1.1 close 1006 (abnormal) -> invalido", .F., HIX_WsIsValidCloseCode( 1006 ) )

   // Out of range
   HixTU_Check( hCtx, ! HIX_WsIsValidCloseCode( 999 ), ;
      "B1.1 close 999 -> invalido", .F., HIX_WsIsValidCloseCode( 999 ) )
   HixTU_Check( hCtx, ! HIX_WsIsValidCloseCode( 2000 ), ;
      "B1.1 close 2000 (unassigned) -> invalido", .F., HIX_WsIsValidCloseCode( 2000 ) )
   HixTU_Check( hCtx, ! HIX_WsIsValidCloseCode( 5000 ), ;
      "B1.1 close 5000 (sobre rango app) -> invalido", .F., HIX_WsIsValidCloseCode( 5000 ) )

RETURN

// ============================================================
// B1 — UTF-8 validator
// ============================================================
STATIC PROCEDURE _B1_Utf8( hCtx )

   // ASCII puro
   HixTU_Check( hCtx, HIX_WsIsValidUtf8( "hello" ), ;
      "B1.2 ASCII -> valido", .T., HIX_WsIsValidUtf8( "hello" ) )
   HixTU_Check( hCtx, HIX_WsIsValidUtf8( "" ), ;
      "B1.2 empty -> valido", .T., HIX_WsIsValidUtf8( "" ) )

   // 2-byte sequence: ñ = C3 B1
   HixTU_Check( hCtx, HIX_WsIsValidUtf8( Chr( 0xC3 ) + Chr( 0xB1 ) ), ;
      "B1.2 UTF-8 2-byte (n-tilde) -> valido", .T., ;
      HIX_WsIsValidUtf8( Chr( 0xC3 ) + Chr( 0xB1 ) ) )

   // 3-byte sequence: € = E2 82 AC
   HixTU_Check( hCtx, HIX_WsIsValidUtf8( Chr( 0xE2 ) + Chr( 0x82 ) + Chr( 0xAC ) ), ;
      "B1.2 UTF-8 3-byte (euro) -> valido", .T., ;
      HIX_WsIsValidUtf8( Chr( 0xE2 ) + Chr( 0x82 ) + Chr( 0xAC ) ) )

   // 4-byte sequence: U+1F600 = F0 9F 98 80
   HixTU_Check( hCtx, ;
      HIX_WsIsValidUtf8( Chr( 0xF0 ) + Chr( 0x9F ) + Chr( 0x98 ) + Chr( 0x80 ) ), ;
      "B1.2 UTF-8 4-byte (emoji) -> valido", .T., ;
      HIX_WsIsValidUtf8( Chr( 0xF0 ) + Chr( 0x9F ) + Chr( 0x98 ) + Chr( 0x80 ) ) )

   // Invalid: lone high byte (0xC3 sin continuation)
   HixTU_Check( hCtx, ! HIX_WsIsValidUtf8( Chr( 0xC3 ) ), ;
      "B1.2 lone high byte -> invalido", .F., HIX_WsIsValidUtf8( Chr( 0xC3 ) ) )

   // Invalid: 2-byte seguido de ASCII en lugar de continuation (0xC3 0x41)
   HixTU_Check( hCtx, ! HIX_WsIsValidUtf8( Chr( 0xC3 ) + Chr( 0x41 ) ), ;
      "B1.2 continuation invalida -> invalido", .F., ;
      HIX_WsIsValidUtf8( Chr( 0xC3 ) + Chr( 0x41 ) ) )

   // Invalid: overlong 2-byte encoding of '/' (C0 AF)
   HixTU_Check( hCtx, ! HIX_WsIsValidUtf8( Chr( 0xC0 ) + Chr( 0xAF ) ), ;
      "B1.2 overlong 2-byte -> invalido", .F., ;
      HIX_WsIsValidUtf8( Chr( 0xC0 ) + Chr( 0xAF ) ) )

   // Invalid: surrogate U+D800 = ED A0 80 (nunca válido en UTF-8)
   HixTU_Check( hCtx, ! HIX_WsIsValidUtf8( Chr( 0xED ) + Chr( 0xA0 ) + Chr( 0x80 ) ), ;
      "B1.2 surrogate U+D800 -> invalido", .F., ;
      HIX_WsIsValidUtf8( Chr( 0xED ) + Chr( 0xA0 ) + Chr( 0x80 ) ) )

   // Invalid: byte en rango de continuation (0x80..0xBF) como primer byte
   HixTU_Check( hCtx, ! HIX_WsIsValidUtf8( Chr( 0x80 ) ), ;
      "B1.2 continuation como primer byte -> invalido", .F., ;
      HIX_WsIsValidUtf8( Chr( 0x80 ) ) )

RETURN

// ============================================================
// Helper: decodifica trama sobre mock IO.
// Devuelve hash { ok, opcode, fin, payload } o { ok: .F. }
// ============================================================
STATIC FUNCTION _Decode( cFrame )
   LOCAL oMock    := THixB1MockIO():New( cFrame )
   LOCAL cHeader2 := oMock:Read( 2, 0 )
   LOCAL nOpcode  := 0
   LOCAL lFin     := .F.
   LOCAL cPayload := ""
   LOCAL lOk
   IF cHeader2 == NIL .OR. Len( cHeader2 ) != 2
      RETURN { "ok" => .F. }
   ENDIF
   lOk := HIX_WsDecodeFrame( oMock, cHeader2, @nOpcode, @lFin, @cPayload )
RETURN { "ok" => lOk, "opcode" => nOpcode, "fin" => lFin, "payload" => cPayload }

// ============================================================
// B1 — RSV bits != 0 => rechazar (sin extension negociada)
// ============================================================
STATIC PROCEDURE _B1_RsvBits( hCtx )
   LOCAL cFrame := _MaskedFrame( _WS_OP_TEXT, "x", .T., 0x40 )   // RSV1 set
   LOCAL hRes   := _Decode( cFrame )
   HixTU_Check( hCtx, ! hRes[ "ok" ], ;
      "B1.3 RSV1 bit set sin extension -> decoder rechaza", .F., hRes[ "ok" ] )
RETURN

// ============================================================
// B1 — Opcodes reservados (0x3-0x7, 0xB-0xF)
// ============================================================
STATIC PROCEDURE _B1_ReservedOpcodes( hCtx )
   LOCAL hRes

   hRes := _Decode( _MaskedFrame( 0x3, "x" ) )
   HixTU_Check( hCtx, ! hRes[ "ok" ], ;
      "B1.4 opcode 0x3 reservado -> rechaza", .F., hRes[ "ok" ] )

   hRes := _Decode( _MaskedFrame( 0x7, "x" ) )
   HixTU_Check( hCtx, ! hRes[ "ok" ], ;
      "B1.4 opcode 0x7 reservado -> rechaza", .F., hRes[ "ok" ] )

   hRes := _Decode( _MaskedFrame( 0xB, "x" ) )
   HixTU_Check( hCtx, ! hRes[ "ok" ], ;
      "B1.4 opcode 0xB reservado -> rechaza", .F., hRes[ "ok" ] )

   hRes := _Decode( _MaskedFrame( 0xF, "x" ) )
   HixTU_Check( hCtx, ! hRes[ "ok" ], ;
      "B1.4 opcode 0xF reservado -> rechaza", .F., hRes[ "ok" ] )

RETURN

// ============================================================
// B1 — Control frame > 125 bytes
// ============================================================
STATIC PROCEDURE _B1_ControlOverSize( hCtx )
   // PING con 126 bytes de payload — ilegal (control frames max 125B)
   LOCAL cBig   := Replicate( "A", 126 )
   LOCAL cFrame := _MaskedFrame( _WS_OP_PING, cBig )
   LOCAL hRes   := _Decode( cFrame )
   HixTU_Check( hCtx, ! hRes[ "ok" ], ;
      "B1.5 control frame >125B -> rechaza", .F., hRes[ "ok" ] )
RETURN

// ============================================================
// B1 — Frame sin bit mask (ilegal client->server)
// ============================================================
STATIC PROCEDURE _B1_Unmasked( hCtx )
   LOCAL cFrame := _UnmaskedFrame( _WS_OP_TEXT, "hola" )
   LOCAL hRes   := _Decode( cFrame )
   HixTU_Check( hCtx, ! hRes[ "ok" ], ;
      "B1.6 TEXT sin mask -> rechaza", .F., hRes[ "ok" ] )
RETURN

// ============================================================
// B1 — CLOSE con payload de 1 byte (invalido)
// ============================================================
STATIC PROCEDURE _B1_CloseOneByte( hCtx )
   LOCAL cFrame := _MaskedFrame( _WS_OP_CLOSE, Chr( 0x03 ) )
   LOCAL hRes   := _Decode( cFrame )
   HixTU_Check( hCtx, ! hRes[ "ok" ], ;
      "B1.7 CLOSE payload 1B -> rechaza", .F., hRes[ "ok" ] )
RETURN

// ============================================================
// B1 — CLOSE con status code invalido (1006 reservado)
// ============================================================
STATIC PROCEDURE _B1_CloseInvalidCode( hCtx )
   LOCAL cPay   := Chr( Int( 1006 / 256 ) ) + Chr( 1006 % 256 )
   LOCAL cFrame := _MaskedFrame( _WS_OP_CLOSE, cPay )
   LOCAL hRes   := _Decode( cFrame )
   HixTU_Check( hCtx, ! hRes[ "ok" ], ;
      "B1.8 CLOSE code 1006 reservado -> rechaza", .F., hRes[ "ok" ] )
RETURN

// ============================================================
// B1 — CLOSE con status code valido (1000)
// ============================================================
STATIC PROCEDURE _B1_CloseValidCode( hCtx )
   LOCAL cPay   := Chr( Int( 1000 / 256 ) ) + Chr( 1000 % 256 )
   LOCAL cFrame := _MaskedFrame( _WS_OP_CLOSE, cPay )
   LOCAL hRes   := _Decode( cFrame )
   HixTU_Check( hCtx, hRes[ "ok" ] .AND. hRes[ "opcode" ] == _WS_OP_CLOSE, ;
      "B1.9 CLOSE code 1000 -> acepta", .T., hRes[ "ok" ] )
RETURN

// ============================================================
// B1 — TEXT frame con bytes UTF-8 invalidos
// ============================================================
STATIC PROCEDURE _B1_TextInvalidUtf8( hCtx )
   // Overlong encoding de '/' (0xC0 0xAF) — invalido
   LOCAL cFrame := _MaskedFrame( _WS_OP_TEXT, Chr( 0xC0 ) + Chr( 0xAF ) )
   LOCAL hRes   := _Decode( cFrame )
   HixTU_Check( hCtx, ! hRes[ "ok" ], ;
      "B1.10 TEXT UTF-8 invalido -> rechaza", .F., hRes[ "ok" ] )
RETURN

// ============================================================
// B1 — TEXT frame con UTF-8 valido (round-trip)
// ============================================================
STATIC PROCEDURE _B1_TextValidUtf8( hCtx )
   LOCAL cMsg   := "hola " + Chr( 0xC3 ) + Chr( 0xB1 )   // "hola ñ"
   LOCAL cFrame := _MaskedFrame( _WS_OP_TEXT, cMsg )
   LOCAL hRes   := _Decode( cFrame )
   HixTU_Check( hCtx, hRes[ "ok" ] .AND. hRes[ "payload" ] == cMsg, ;
      "B1.11 TEXT UTF-8 valido -> acepta y payload round-trip", cMsg, ;
      iif( hRes[ "ok" ], hRes[ "payload" ], "<rejected>" ) )
RETURN

// ============================================================
// B3 — short-read: el peer cierra antes de completar los bytes
//      prometidos por el header (p.ej. payload-len = 10 pero solo
//      llegan 5). El decoder debe rechazar la trama.
// ============================================================
STATIC PROCEDURE _B3_ShortRead( hCtx )
   // Construimos un frame TEXT con len=10 pero cortamos el buffer
   // en medio del payload para forzar un read incompleto.
   LOCAL cFull   := _MaskedFrame( _WS_OP_TEXT, "0123456789" )
   LOCAL cTrunc  := Left( cFull, Len( cFull ) - 5 )   // se pierden 5 bytes
   LOCAL hRes    := _Decode( cTrunc )
   HixTU_Check( hCtx, ! hRes[ "ok" ], ;
      "B3.1 payload truncado -> decoder rechaza (no acepta basura)", ;
      .F., hRes[ "ok" ] )
RETURN

// ============================================================
// B7 — close code echo: construimos una conn stub y verificamos
//      que el frame CLOSE emitido lleva el status code pedido.
// ============================================================
CLASS THixB1CaptureIO

   DATA cLast INIT ""
   DATA lConnClosed INIT .F.
   DATA hSocket INIT NIL

   METHOD Write( cData )
   METHOD Read( nBytes, nTimeout )
   METHOD Close()

ENDCLASS

METHOD Write( cData ) CLASS THixB1CaptureIO
   ::cLast += cData
RETURN Self

METHOD Read( nBytes, nTimeout ) CLASS THixB1CaptureIO
   HB_SYMBOL_UNUSED( nBytes )
   HB_SYMBOL_UNUSED( nTimeout )
RETURN NIL

METHOD Close() CLASS THixB1CaptureIO
   ::lConnClosed := .T.
RETURN Self

STATIC PROCEDURE _B7_CloseEcho( hCtx )
   LOCAL oIO   := THixB1CaptureIO():New()
   LOCAL oConn := THixWsConn():New( oIO, "127.0.0.1" )
   LOCAL cOut, nFirstByte, nLen, cPayload, nCode

   HIX_WsSendCloseWithCode( oConn, 3001 )
   cOut := oIO:cLast

   HixTU_Check( hCtx, Len( cOut ) == 4, ;
      "B7.1 CLOSE con code -> frame 4B (hdr2 + payload2)", 4, Len( cOut ) )

   nFirstByte := Asc( SubStr( cOut, 1, 1 ) )
   HixTU_Check( hCtx, nFirstByte == 0x88, ;
      "B7.1 primer byte FIN+CLOSE (0x88)", 0x88, nFirstByte )

   nLen := Asc( SubStr( cOut, 2, 1 ) )
   HixTU_Check( hCtx, nLen == 2, ;
      "B7.1 payload len == 2", 2, nLen )

   cPayload := SubStr( cOut, 3 )
   nCode    := Asc( SubStr( cPayload, 1, 1 ) ) * 256 + Asc( SubStr( cPayload, 2, 1 ) )
   HixTU_Check( hCtx, nCode == 3001, ;
      "B7.1 close code echoado == 3001", 3001, nCode )

   HixTU_Check( hCtx, oConn:lClosing, ;
      "B7.1 oConn:lClosing marcado tras CLOSE", .T., oConn:lClosing )

   // Verificamos que tras lClosing, un Send posterior NO escribe nada
   oIO:cLast := ""
   oConn:Send( "trailing data" )
   HixTU_Check( hCtx, Empty( oIO:cLast ), ;
      "B7.1 Send tras lClosing descarta data frame", "", oIO:cLast )

RETURN

STATIC PROCEDURE _B7_CloseEmpty( hCtx )
   LOCAL oIO   := THixB1CaptureIO():New()
   LOCAL oConn := THixWsConn():New( oIO, "127.0.0.1" )
   LOCAL cOut, nLen

   // Sin code -> CLOSE sin payload
   HIX_WsSendCloseWithCode( oConn, NIL )
   cOut := oIO:cLast

   HixTU_Check( hCtx, Len( cOut ) == 2, ;
      "B7.2 CLOSE sin code -> frame 2B (solo hdr)", 2, Len( cOut ) )

   nLen := Asc( SubStr( cOut, 2, 1 ) )
   HixTU_Check( hCtx, nLen == 0, ;
      "B7.2 payload len == 0", 0, nLen )

RETURN
