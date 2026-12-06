/*-----------------------------------------------------------
  File ......: hix_socket.prg
  Author.....: Carles Aubia Floresvi (Charly 9000)
  Created....: 2026-04-21
  Description: Server-level socket utilities — protocol peek, connection
               setup, SSL context management.
  License....: This Source Code Form is subject to the terms of the
               Mozilla Public License, v. 2.0. (https://mozilla.org/MPL/2.0/).
               Copyright (c) 2026 Carles Aubia Floresví - HIX Server Project
 -----------------------------------------------------------*/
#DEFINE HIX_LOG_MODULE HIX_MOD_SOCKET
#INCLUDE "hix_logger.ch"

FUNCTION HIX_SocketInit()
RETURN NIL

// ============================================================
FUNCTION HIX_SocketConfigure( hConn )

   IF Empty( hConn )

      RETURN NIL

   ENDIF

   hb_socketSetNoDelay(   hConn, .T. )
   hb_socketSetKeepAlive( hConn, .T. )

RETURN NIL

// ============================================================
// Peek — leer sin consumir el buffer (MSG_PEEK)
// Necesario antes de crear THixIO para detectar el protocolo.
// ============================================================
FUNCTION HIX_SocketPeek( hConn, nBytes, nTimeoutMs )

   LOCAL cBuf, nRead

   hb_default( @nBytes,     HIX_DEFAULT_PEEK_BYTES   )
   hb_default( @nTimeoutMs, HIX_DEFAULT_PEEK_TIMEOUT )

   IF Empty( hConn )

      RETURN NIL

   ENDIF

   cBuf  := Space( nBytes )
   nRead := hb_socketRecv( hConn, @cBuf, nBytes, HB_SOCKET_MSG_PEEK, nTimeoutMs )

   IF nRead <= 0

      RETURN NIL

   ENDIF

RETURN Left( cBuf, nRead )

// ============================================================
// HIX_DetectProtocol — detectar tipo desde peek
//
// Parsea el preámbulo HTTP (línea de petición + cabeceras hasta
// CRLF/CRLF o fin del peek). Devuelve HIX_CONN_WS sólo si:
//   - método == GET,
//   - header "Upgrade:" existe y su valor stripped == "websocket"
//     (case-insensitive),
//   - header "Connection:" contiene el token "upgrade" dentro de su
//     lista separada por comas (case-insensitive).
// Cualquier otro caso cae a HIX_CONN_HTTP (si el verbo está en
// HIX_HTTP_VERBS) o HIX_CONN_UNKNOWN.
//
// LongPoll mantiene la detección por substring porque su token
// canónico "x-hix-longpoll: true" es una línea de cabecera entera
// (fuera del scope del fix B9).
// ============================================================
FUNCTION HIX_DetectProtocol( cPeek )

   LOCAL cLower, cVerb

   IF Empty( cPeek )

      RETURN HIX_CONN_UNKNOWN

   ENDIF

   cLower := Lower( cPeek )

   IF HIX_TOKEN_LONGPOLL $ cLower

      RETURN HIX_CONN_LONGPOLL

   ENDIF

   IF _HIX_IsWsHandshake( cPeek )

      RETURN HIX_CONN_WS

   ENDIF

   cVerb := Upper( Left( cPeek, 3 ) )

   IF cVerb $ HIX_HTTP_VERBS

      RETURN HIX_CONN_HTTP

   ENDIF

RETURN HIX_CONN_UNKNOWN

// ============================================================
// _HIX_IsWsHandshake — ¿el preámbulo es un handshake WS válido?
// Parser estricto: method + headers Upgrade/Connection.
// ============================================================
STATIC FUNCTION _HIX_IsWsHandshake( cPeek )

   LOCAL nEol, nSp, cLine, cMethod, nPos, cName, cValue
   LOCAL cRest, lUpgradeWs, lConnUpgrade, nHeadersEnd
   LOCAL cHeaders, aLines, i

   nEol := At( Chr( 13 ) + Chr( 10 ), cPeek )
   IF nEol == 0

      RETURN .F.

   ENDIF

   cLine := Left( cPeek, nEol - 1 )
   nSp   := At( " ", cLine )
   IF nSp == 0

      RETURN .F.

   ENDIF

   cMethod := Upper( Left( cLine, nSp - 1 ) )
   IF cMethod != "GET"

      RETURN .F.

   ENDIF

   cRest := SubStr( cPeek, nEol + 2 )

   // Delimitador de cabeceras: CRLF CRLF. Si no aparece, usamos el
   // peek entero (puede que las cabeceras estén truncadas al borde).
   nHeadersEnd := At( Chr( 13 ) + Chr( 10 ) + Chr( 13 ) + Chr( 10 ), cRest )
   IF nHeadersEnd > 0
      cHeaders := Left( cRest, nHeadersEnd - 1 )
   ELSE
      cHeaders := cRest
   ENDIF

   lUpgradeWs   := .F.
   lConnUpgrade := .F.

   aLines := hb_ATokens( cHeaders, Chr( 13 ) + Chr( 10 ) )

   FOR i := 1 TO Len( aLines )

      cLine := aLines[ i ]
      nPos  := At( ":", cLine )
      IF nPos == 0 ; LOOP ; ENDIF

      cName  := AllTrim( Lower( Left( cLine, nPos - 1 ) ) )
      cValue := AllTrim( Lower( SubStr( cLine, nPos + 1 ) ) )

      IF cName == "upgrade"
         IF cValue == "websocket"
            lUpgradeWs := .T.
         ENDIF
      ELSEIF cName == "connection"
         IF _HIX_HasToken( cValue, "upgrade" )
            lConnUpgrade := .T.
         ENDIF
      ENDIF

   NEXT

RETURN lUpgradeWs .AND. lConnUpgrade

// ============================================================
// _HIX_HasToken — ¿cValue (lista "a, b, c") contiene cToken?
// Comparación case-insensitive, trim por elemento.
// ============================================================
STATIC FUNCTION _HIX_HasToken( cValue, cToken )

   LOCAL aParts, i

   aParts := hb_ATokens( cValue, "," )

   FOR i := 1 TO Len( aParts )
      IF AllTrim( Lower( aParts[ i ] ) ) == cToken
         RETURN .T.
      ENDIF
   NEXT

RETURN .F.
