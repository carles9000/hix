/*-----------------------------------------------------------
  File ......: hix_worker_ws.prg
  Author.....: Carles Aubia Floresvi (Charly 9000)
  Created....: 2026-04-21
  Description: WebSocket worker — handshake via THixRequest, frame loop
               via THixIO.
  License....: This Source Code Form is subject to the terms of the
               Mozilla Public License, v. 2.0. (https://mozilla.org/MPL/2.0/).
               Copyright (c) 2026 Carles Aubia Floresví - HIX Server Project
 -----------------------------------------------------------*/
#DEFINE HIX_LOG_MODULE HIX_MOD_WORKER_WS

#INCLUDE "hix_logger.ch"

#DEFINE WS_OP_CONTINUATION  0x00
#DEFINE WS_OP_TEXT          0x01
#DEFINE WS_OP_BINARY        0x02
#DEFINE WS_OP_CLOSE         0x08
#DEFINE WS_OP_PING          0x09
#DEFINE WS_OP_PONG          0x0A

// Callbacks globales — deben declararse antes de cualquier CLASS/METHOD
STATIC sbOnConnect := NIL
STATIC sbOnMessage := NIL
STATIC sbOnClose   := NIL
STATIC shMutexCb   := NIL

// [B5] Shutdown cooperativo del pool WS: cualquier _HixWSFrameLoop
// activo comprueba este flag al inicio de cada vuelta y sale limpio
// enviando un CLOSE. THixPool:Stop() lo activa cuando apaga el pool
// de tipo HIX_POOL_WS, y THixPool:Init() lo resetea al arrancar.
STATIC s_lWsShutdown    := .F.
STATIC s_oWsShutdownMtx := NIL

// [B6] Tracking de conexiones WS activas — limitar DoS por IP y total.
// Reserva atómica bajo s_oWsConnMtx antes de aceptar el handshake:
//   s_nWsActive  = total global vivo
//   s_hWsPerIp   = { cIP => nVivasDesaEsaIP }
STATIC s_nWsActive  := 0
STATIC s_hWsPerIp   := NIL
STATIC s_oWsConnMtx := NIL

// M-10: politica de validacion de Origin.
//   s_cOriginPolicy ∈ { "off", "same-origin", "allowlist" }
//   s_aOriginAllow   lista de origenes permitidos cuando policy = allowlist
// Default "off" preserva comportamiento previo. Apps que autentican el
// WS por cookie deben llamar HIX_WsOriginSetup() antes de Start.
STATIC s_cOriginPolicy := "off"
STATIC s_aOriginAllow  := {}

// ============================================================
// THixWsConn — conexión WebSocket activa, pasada a los callbacks
// ============================================================
CLASS THixWsConn

   DATA cIP    INIT ""
   DATA oIO    INIT NIL
   DATA lClosed  INIT .F.
   DATA lClosing INIT .F.   // [B7] CLOSE handshake iniciado — bloquea data frames
   DATA oMutex   INIT NIL   // audit A2.03 — protege lClosed + oIO
   // [B2] PING challenge-response: solo el PONG con `cPingNonce` matching
   //      dentro de `nPingDeadline` cuenta como liveness. Tráfico TEXT/BIN
   //      no refresca el deadline — un cliente que spamea datos pero no
   //      responde PONG se desconecta al vencer el timeout.
   DATA cPingNonce    INIT ""   // 4 bytes aleatorios del PING en vuelo ("" = ninguno)
   DATA nPingDeadline INIT 0    // hb_MilliSeconds() al cual expira el PING

   METHOD New( oIO, cIP )
   METHOD Send( cData )
   METHOD SendBinary( cData )
   METHOD Close()

ENDCLASS

METHOD New( oIO, cIP ) CLASS THixWsConn

   ::oIO    := oIO
   ::cIP    := cIP
   ::oMutex := hb_mutexCreate()

RETURN Self

// Audit A2.03 — lock-check-write bajo mutex evita race con Close.
// [B8] Devuelve .T. si el frame se escribio completo, .F. en cualquier
// otro caso (conn cerrada, closing, write parcial, peer caido). Antes
// retornaba Self (silencioso) — el caller no podia detectar back-pressure
// ni peer caidos sin esperar al proximo read.
METHOD Send( cData ) CLASS THixWsConn

   LOCAL lOk := .F.

   hb_mutexLock( ::oMutex )

   // [B7] tras CLOSE handshake iniciado el endpoint no puede emitir data frames
   IF ! ::lClosed .AND. ! ::lClosing

      lOk := ::oIO:Write( _HixWSBuildFrame( WS_OP_TEXT, cData ), HIX_WsSendTimeoutMs() )

   ENDIF

   hb_mutexUnlock( ::oMutex )

RETURN lOk

METHOD SendBinary( cData ) CLASS THixWsConn

   LOCAL lOk := .F.

   hb_mutexLock( ::oMutex )

   IF ! ::lClosed .AND. ! ::lClosing

      lOk := ::oIO:Write( _HixWSBuildFrame( WS_OP_BINARY, cData ), HIX_WsSendTimeoutMs() )

   ENDIF

   hb_mutexUnlock( ::oMutex )

RETURN lOk

METHOD Close() CLASS THixWsConn

   hb_mutexLock( ::oMutex )

   IF ! ::lClosed

      ::lClosed := .T.
      ::oIO:Close()

   ENDIF

   hb_mutexUnlock( ::oMutex )

RETURN Self

// ============================================================
// Registro global de callbacks WS
// ============================================================

// Audit A2.05 — mutex creado eager al arranque del proceso via
// INIT PROCEDURE (main thread, antes de cualquier worker). Elimina el
// lazy init con doble-write race de las versiones anteriores.
INIT PROCEDURE _HixWsInit()

   shMutexCb       := hb_mutexCreate()
   s_oWsShutdownMtx := hb_mutexCreate()
   s_oWsConnMtx    := hb_mutexCreate()
   s_hWsPerIp      := { => }

RETURN

// ============================================================
// [B5] Shutdown cooperativo del frame loop WS
// ============================================================
FUNCTION HIX_WsShutdownBegin()
   hb_mutexLock( s_oWsShutdownMtx )
   s_lWsShutdown := .T.
   hb_mutexUnlock( s_oWsShutdownMtx )
RETURN NIL

FUNCTION HIX_WsShutdownReset()
   hb_mutexLock( s_oWsShutdownMtx )
   s_lWsShutdown := .F.
   hb_mutexUnlock( s_oWsShutdownMtx )
RETURN NIL

FUNCTION HIX_WsIsShuttingDown()
   LOCAL l
   hb_mutexLock( s_oWsShutdownMtx )
   l := s_lWsShutdown
   hb_mutexUnlock( s_oWsShutdownMtx )
RETURN l

// ============================================================
// [B8] Timeout de send() hacia cliente WS
// ============================================================
// Lee pool_ws.send_timeout_ms (ms). Default 1000 si la config no esta
// cargada o la clave no existe. 0 = sin timeout (bloqueante). No lanza:
// un fallo al leer la config cae al default silenciosamente — Send()
// nunca debe bloquearse por una config rota.
FUNCTION HIX_WsSendTimeoutMs()

   LOCAL n := 1000
   LOCAL hPoolWs
   LOCAL oErr

   TRY
      hPoolWs := HIX_GetConfig( "pool_ws" )
      IF HB_ISHASH( hPoolWs ) .AND. hb_HHasKey( hPoolWs, "send_timeout_ms" )
         n := hPoolWs[ "send_timeout_ms" ]
         IF ! HB_ISNUMERIC( n ) .OR. n < 0
            n := 1000
         ENDIF
      ENDIF
   CATCH oErr
      n := 1000
   END

RETURN n

// ============================================================
// [B6] Registro de conexiones WS activas — limites DoS
// ============================================================

// Reserva una slot WS para cIP. Devuelve .T. si acepta, .F. si rechaza
// (se supera max_connections o max_per_ip). Atomic: la lectura y el
// incremento viven bajo el mismo mutex para evitar razas.
// nMaxTotal/nMaxPerIp: 0 = sin limite.
FUNCTION HIX_WsConnReserve( cIP, nMaxTotal, nMaxPerIp )

   LOCAL lOk  := .F.
   LOCAL nIp

   hb_mutexLock( s_oWsConnMtx )

   nIp := iif( hb_HHasKey( s_hWsPerIp, cIP ), s_hWsPerIp[ cIP ], 0 )

   IF ( nMaxTotal <= 0 .OR. s_nWsActive < nMaxTotal ) .AND. ;
      ( nMaxPerIp <= 0 .OR. nIp < nMaxPerIp )

      s_nWsActive    += 1
      s_hWsPerIp[ cIP ] := nIp + 1
      lOk             := .T.

   ENDIF

   hb_mutexUnlock( s_oWsConnMtx )

RETURN lOk

// Libera una slot. Si el contador por IP cae a 0, limpia la entrada
// del hash para no crecer indefinidamente.
FUNCTION HIX_WsConnRelease( cIP )

   LOCAL nIp

   hb_mutexLock( s_oWsConnMtx )

   IF s_nWsActive > 0
      s_nWsActive -= 1
   ENDIF

   IF hb_HHasKey( s_hWsPerIp, cIP )
      nIp := s_hWsPerIp[ cIP ] - 1
      IF nIp <= 0
         hb_HDel( s_hWsPerIp, cIP )
      ELSE
         s_hWsPerIp[ cIP ] := nIp
      ENDIF
   ENDIF

   hb_mutexUnlock( s_oWsConnMtx )

RETURN NIL

FUNCTION HIX_WsConnActive()
   LOCAL n
   hb_mutexLock( s_oWsConnMtx )
   n := s_nWsActive
   hb_mutexUnlock( s_oWsConnMtx )
RETURN n

FUNCTION HIX_WsConnActiveForIp( cIP )
   LOCAL n
   hb_mutexLock( s_oWsConnMtx )
   n := iif( hb_HHasKey( s_hWsPerIp, cIP ), s_hWsPerIp[ cIP ], 0 )
   hb_mutexUnlock( s_oWsConnMtx )
RETURN n

// Reset para tests — no usar en runtime.
FUNCTION HIX_WsConnResetTracking()
   hb_mutexLock( s_oWsConnMtx )
   s_nWsActive := 0
   s_hWsPerIp  := { => }
   hb_mutexUnlock( s_oWsConnMtx )
RETURN NIL

FUNCTION HIX_WsSetCallbacks( bConnect, bMessage, bClose )

   hb_mutexLock( shMutexCb )
   sbOnConnect := bConnect
   sbOnMessage := bMessage
   sbOnClose   := bClose
   hb_mutexUnlock( shMutexCb )

RETURN NIL

STATIC FUNCTION _HixWsCallbacks()

   LOCAL aR

   hb_mutexLock( shMutexCb )
   aR := { sbOnConnect, sbOnMessage, sbOnClose }
   hb_mutexUnlock( shMutexCb )

RETURN aR

// Public wrapper para tests A2.05 — snapshot atomico del estado de
// callbacks WS. Aisla la STATIC _HixWsCallbacks para pruebas unitarias.
FUNCTION HIX_WsGetCallbacks()
RETURN _HixWsCallbacks()

// ============================================================
// HIX_WorkerWS — entry point desde pool WS (sin SSL / peek detectado)
// ============================================================
FUNCTION HIX_WorkerWS( aJob )

   LOCAL oIO  := aJob[ 1 ]
   LOCAL cIP  := aJob[ 2 ]
   LOCAL oReq

   oReq := THixRequest():New( oIO, cIP, HIX_IsProxied() )

   IF ! oReq:Read()

      IF oReq:nReadError == HIX_REQ_ERR_BADREQ

         ld( "WS: bad request from " + cIP )
         HIX_ResponseRaw( oIO, hb_jsonEncode( { "error" => _( 'ERR_BAD_REQUEST' ) } ), "json", 400, .F. )

      ENDIF

      oIO:Close()
      RETURN NIL

   ENDIF

   HIX_HandleWSUpgrade( oReq, cIP )

RETURN NIL

// ============================================================
// HIX_HandleWSUpgrade — handshake + frame loop con request ya leído.
// Usado por HIX_WorkerWS y por el worker HTTP en conexiones WSS (SSL).
// ============================================================
FUNCTION HIX_HandleWSUpgrade( oReq, cIP )

   LOCAL oConn, aCb, oError
   LOCAL hPoolWs    := HIX_GetConfig( "pool_ws" )
   LOCAL nMaxTotal  := hb_HGetDef( hPoolWs, "max_connections", 0 )
   LOCAL nMaxPerIp  := hb_HGetDef( hPoolWs, "max_per_ip",      0 )

   // [B6] reserva atomica — rechaza handshake si se exceden limites
   IF ! HIX_WsConnReserve( cIP, nMaxTotal, nMaxPerIp )
      lw( "WS: connection limit reached — reject " + cIP + ;
          " (total=" + hb_NToS( HIX_WsConnActive() ) + ;
          "/" + hb_NToS( nMaxTotal ) + ;
          " perip=" + hb_NToS( HIX_WsConnActiveForIp( cIP ) ) + ;
          "/" + hb_NToS( nMaxPerIp ) + ")" )
      // 503 Service Unavailable antes de cerrar
      oReq:Respond( "WebSocket connection limit reached", 503, "text" )
      oReq:oIO:Close()
      RETURN NIL
   ENDIF

   HIX_Metric( HIXM_ACTIVE_WS )

   IF ! HIX_WsHandshake( oReq )

      oReq:oIO:Close()
      HIX_MetricDec( HIXM_ACTIVE_WS )
      HIX_WsConnRelease( cIP )
      RETURN NIL

   ENDIF

   oConn := THixWsConn():New( oReq:oIO, cIP )
   aCb   := _HixWsCallbacks()

   l( _( "WS_CONNECTED", cIP ) )

   // Audit A2.04 — HIX_WsSafeEval envuelve cada callback en TRY/CATCH:
   // un throw del handler de usuario NO debe abortar el cleanup
   // (Close + MetricDec). Sin esto, un fallo en bOnConnect deja el
   // socket colgado y active_ws envenenado.
   HIX_WsSafeEval( aCb[ 1 ], { oConn }, "bOnConnect", cIP )

   // [B1.W3] TRY/CATCH garantiza bOnClose + MetricDec incluso si
   // hb_socketGetFD(NIL) u otra excepción aborta el frame loop.
   TRY
      _HixWSFrameLoop( oConn, aCb[ 2 ] )
   CATCH oError
      le( "WS frame loop exception [" + cIP + "]: " + oError:description )
   END

   l( _( "WS_DISCONNECTED", cIP ) )

   HIX_WsSafeEval( aCb[ 3 ], { oConn }, "bOnClose", cIP )

   oConn:Close()
   HIX_MetricDec( HIXM_ACTIVE_WS )
   HIX_WsConnRelease( cIP )

RETURN NIL

// ============================================================
// HIX_WsHandshake — valida la petición de upgrade según RFC 6455 §4.1
// antes de emitir 101. Público para permitir tests directos.
// [C6] Antes del fix solo comprobaba la presencia de Sec-WebSocket-Key:
// cualquier GET con esa cabecera (o POST, o HTTP/1.0, o sin Upgrade)
// recibía 101 y pasaba al frame loop. El WS worker intentaba leer
// frames de un cliente que no había hablado websocket.
FUNCTION HIX_WsHandshake( oReq )

   LOCAL cKey, cAccept, cResp, cConn, cVer, cDecoded
   LOCAL cGUID := "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

   // Method debe ser GET — RFC 6455 §4.1 punto 1
   IF ! Upper( AllTrim( oReq:cMethod ) ) == "GET"
      le( "WS: method " + oReq:cMethod + " from " + oReq:cIP )
      HIX_ResponseRaw( oReq:oIO, hb_jsonEncode( { "error" => _( 'ERR_BAD_REQUEST' ) } ), "json", 400, .F. )
      RETURN .F.
   ENDIF

   // HTTP/1.1 obligatorio — RFC 6455 §4.1 punto 1
   IF ! Upper( AllTrim( oReq:cProtocol ) ) == "HTTP/1.1"
      le( "WS: protocol " + oReq:cProtocol + " from " + oReq:cIP )
      HIX_ResponseRaw( oReq:oIO, hb_jsonEncode( { "error" => _( 'ERR_BAD_REQUEST' ) } ), "json", 400, .F. )
      RETURN .F.
   ENDIF

   // Upgrade: websocket (case-insensitive) — RFC 6455 §4.1 punto 3
   IF ! Lower( AllTrim( oReq:Header( "upgrade", "" ) ) ) == "websocket"
      le( "WS: missing/invalid Upgrade header from " + oReq:cIP )
      HIX_ResponseRaw( oReq:oIO, hb_jsonEncode( { "error" => _( 'ERR_BAD_REQUEST' ) } ), "json", 400, .F. )
      RETURN .F.
   ENDIF

   // Connection debe contener token "upgrade" — RFC 6455 §4.1 punto 4
   cConn := Lower( oReq:Header( "connection", "" ) )
   IF ! "upgrade" $ cConn
      le( "WS: missing Connection: upgrade from " + oReq:cIP )
      HIX_ResponseRaw( oReq:oIO, hb_jsonEncode( { "error" => _( 'ERR_BAD_REQUEST' ) } ), "json", 400, .F. )
      RETURN .F.
   ENDIF

   // Sec-WebSocket-Version: 13 — RFC 6455 §4.1 punto 9
   cVer := AllTrim( oReq:Header( "sec-websocket-version", "" ) )
   IF ! cVer == "13"
      le( "WS: unsupported version [" + cVer + "] from " + oReq:cIP )
      HIX_ResponseRaw( oReq:oIO, hb_jsonEncode( { "error" => _( 'ERR_BAD_REQUEST' ) } ), "json", 400, .F. )
      RETURN .F.
   ENDIF

   // M-10: validacion de Origin antes del 101. Previene CSWSH cuando
   // la app autentica el WS por cookie de sesion. Policy "off" conserva
   // el comportamiento previo. Vease HIX_WsOriginSetup().
   IF ! _HixWsOriginAllowed( oReq )
      le( "WS: Origin rejected [" + oReq:Header( "origin", "" ) + "] from " + oReq:cIP )
      HIX_ResponseRaw( oReq:oIO, hb_jsonEncode( { "error" => _( 'ERR_FORBIDDEN' ) } ), "json", 403, .F. )
      RETURN .F.
   ENDIF

   cKey := oReq:Header( "sec-websocket-key", "" )

   IF Empty( cKey )
      le( "WS: no Sec-WebSocket-Key from " + oReq:cIP )
      HIX_ResponseRaw( oReq:oIO, hb_jsonEncode( { "error" => _( 'ERR_BAD_REQUEST' ) } ), "json", 400, .F. )
      RETURN .F.
   ENDIF

   // Sec-WebSocket-Key debe ser base64 de exactamente 16 bytes — §4.1 punto 7
   cDecoded := hb_base64Decode( AllTrim( cKey ) )
   IF ValType( cDecoded ) != "C" .OR. Len( cDecoded ) != 16
      le( "WS: invalid Sec-WebSocket-Key [" + cKey + "] from " + oReq:cIP )
      HIX_ResponseRaw( oReq:oIO, hb_jsonEncode( { "error" => _( 'ERR_BAD_REQUEST' ) } ), "json", 400, .F. )
      RETURN .F.
   ENDIF

   cAccept := hb_base64Encode( hb_SHA1( cKey + cGUID, .T. ) )
   cResp   := "HTTP/1.1 101 Switching Protocols" + Chr( 13 ) + Chr( 10 ) + ;
      "Upgrade: websocket"               + Chr( 13 ) + Chr( 10 ) + ;
      "Connection: Upgrade"              + Chr( 13 ) + Chr( 10 ) + ;
      "Sec-WebSocket-Accept: " + cAccept + Chr( 13 ) + Chr( 10 ) + ;
      Chr( 13 ) + Chr( 10 )

RETURN oReq:oIO:Write( cResp )

// ============================================================
// M-10: configura la politica de validacion de Origin.
//   cPolicy:
//     "off"         -> no valida (default)
//     "same-origin" -> Origin host debe coincidir con Host del request
//     "allowlist"   -> Origin debe estar en aAllow (lista de "scheme://host[:port]")
//   aAllow es ignorado salvo para policy "allowlist". Case-insensitive.
FUNCTION HIX_WsOriginSetup( cPolicy, aAllow )

   LOCAL cLow, cItem

   cLow := Lower( AllTrim( hb_defaultValue( cPolicy, "off" ) ) )

   DO CASE
   CASE cLow == "off"
      s_cOriginPolicy := "off"
      s_aOriginAllow  := {}
   CASE cLow == "same-origin" .OR. cLow == "sameorigin"
      s_cOriginPolicy := "same-origin"
      s_aOriginAllow  := {}
   CASE cLow == "allowlist"
      s_cOriginPolicy := "allowlist"
      s_aOriginAllow  := {}
      IF HB_ISARRAY( aAllow )
         FOR EACH cItem IN aAllow
            IF HB_ISSTRING( cItem ) .AND. ! Empty( cItem )
               AAdd( s_aOriginAllow, Lower( AllTrim( cItem ) ) )
            ENDIF
         NEXT
      ENDIF
   OTHERWISE
      lw( "HIX_WsOriginSetup: policy desconocida '" + cPolicy + "' — se mantiene 'off'" )
   ENDCASE

RETURN NIL

FUNCTION HIX_WsOriginPolicy()
RETURN s_cOriginPolicy

FUNCTION HIX_WsOriginAllow()
RETURN AClone( s_aOriginAllow )

STATIC FUNCTION _HixWsOriginAllowed( oReq )

   LOCAL cOrigin, cOriginLow, cHost, cItem

   IF s_cOriginPolicy == "off"
      RETURN .T.
   ENDIF

   cOrigin := AllTrim( oReq:Header( "origin", "" ) )

   // Sin Origin -> clientes no-browser; same-origin / allowlist rechazan por defecto.
   IF Empty( cOrigin )
      RETURN .F.
   ENDIF

   cOriginLow := Lower( cOrigin )

   IF s_cOriginPolicy == "allowlist"
      FOR EACH cItem IN s_aOriginAllow
         IF cOriginLow == cItem
            RETURN .T.
         ENDIF
      NEXT
      RETURN .F.
   ENDIF

   // [Instinct I-05] same-origin: comparar scheme+host del Origin contra
   // el scheme real de la petición + Host header. Sin scheme, un Origin
   // "http://host" pasaría contra WSS; con scheme bloqueamos el downgrade.
   cHost := Lower( AllTrim( oReq:Header( "host", "" ) ) )
   IF Empty( cHost )
      RETURN .F.
   ENDIF

RETURN _HixWsOriginMatch( cOriginLow, oReq:IsHttps(), cHost )

// [Instinct I-05] Expuesto para tests — mismo predicado que usa el
// policy check same-origin.
FUNCTION HIX_WsOriginMatchForTest( cOriginLow, lHttps, cHost )
RETURN _HixWsOriginMatch( Lower( cOriginLow ), lHttps, Lower( cHost ) )

STATIC FUNCTION _HixWsOriginMatch( cOriginLow, lHttps, cHost )

   LOCAL cScheme     := iif( lHttps, "https", "http" )
   LOCAL cExpected   := cScheme + "://" + cHost
   LOCAL cOriginNorm := _HixWsOriginNormalize( cOriginLow )
   LOCAL cExpNorm    := _HixWsOriginNormalize( cExpected  )

RETURN Len( cOriginNorm ) == Len( cExpNorm ) .AND. cOriginNorm == cExpNorm

// Normaliza un origin "scheme://host[:port][/path]" dejando scheme + host
// (+ puerto explícito si no es implícito). El scheme se extrae del origin
// mismo — NUNCA se "reconstruye" desde fuera: eso enmascararía el downgrade.
STATIC FUNCTION _HixWsOriginNormalize( cOrig )

   LOCAL nPos, cScheme, cHostPort, cHost, cPort, nColon

   nPos := At( "://", cOrig )
   IF nPos == 0
      RETURN cOrig
   ENDIF

   cScheme   := Left( cOrig, nPos - 1 )
   cHostPort := SubStr( cOrig, nPos + 3 )

   // Quitar path/query si lo hay.
   nPos := At( "/", cHostPort )
   IF nPos > 0
      cHostPort := Left( cHostPort, nPos - 1 )
   ENDIF

   nColon := At( ":", cHostPort )
   IF nColon > 0
      cHost := Left( cHostPort, nColon - 1 )
      cPort := SubStr( cHostPort, nColon + 1 )
      IF ( Len( cScheme ) == 4 .AND. cScheme == "http"  .AND. cPort == "80"  ) .OR. ;
         ( Len( cScheme ) == 5 .AND. cScheme == "https" .AND. cPort == "443" )
         cHostPort := cHost
      ENDIF
   ENDIF

RETURN cScheme + "://" + cHostPort


// ============================================================
STATIC FUNCTION _HixWSFrameLoop( oConn, bOnMessage )

   LOCAL cFrame, nOpcode, lFin, cPayload
   LOCAL lActive      := .T.
   LOCAL oIO          := oConn:oIO
   LOCAL cIP          := oConn:cIP
   LOCAL nIdle        := 0
   LOCAL lPingSent    := .F.
   LOCAL tFrame
   LOCAL nCloseCode               // [B7] close code del cliente a echoar
   // [B1.W6.2] estado de fragmentación — RFC 6455 §5.4
   LOCAL nFragOpcode := 0     // 0 = no fragmentando; WS_OP_TEXT/BINARY si activo
   LOCAL cFragBuffer := ""
   // [B1.W6.3] leer ping_interval_s / ping_timeout_s de pool_ws en config
   LOCAL hPoolWs      := HIX_GetConfig( "pool_ws" )
   LOCAL nPingInterval := hb_HGetDef( hPoolWs, "ping_interval_s", 30 )
   LOCAL nPingTimeout  := hb_HGetDef( hPoolWs, "ping_timeout_s",  10 )

   ld( "[WS] CONNECT fd=" + hb_NToS( iif( oIO:hSocket != NIL, hb_socketGetFD( oIO:hSocket ), -1 ) ) + " ip=" + cIP )

   DO WHILE lActive

      // [B5] shutdown cooperativo: si el pool WS esta cerrando,
      // salir en la primera vuelta enviando CLOSE. Sin este chequeo
      // un worker ocioso espera 30 s (nStopGraceMs) antes del force
      // quit — con 100 workers, el apagado puede llegar a 50 min.
      IF HIX_WsIsShuttingDown()
         ld( "[WS] EXIT shutdown signalled fd=" + hb_NToS( iif( oIO:hSocket != NIL, hb_socketGetFD( oIO:hSocket ), -1 ) ) )
         _HixWSSendClose( oConn )
         EXIT
      ENDIF

      // [B2] Check wall-clock del deadline PING — belt+suspenders del
      // check `nIdle > nPingTimeout`. Si el loop ejecuta mas lento de lo
      // esperado (sistema cargado, recv() bloqueante largo), el deadline
      // wall-clock garantiza el corte dentro de ventana razonable.
      IF oConn:nPingDeadline > 0 .AND. hb_MilliSeconds() > oConn:nPingDeadline
         ld( "[WS] EXIT ping deadline expired - " + cIP )
         EXIT
      ENDIF

      cFrame := oIO:Read( 2, 1000 )

      IF cFrame == NIL

         IF oIO:lConnClosed

            ld( "[WS] EXIT lConnClosed fd=" + hb_NToS( iif( oIO:hSocket != NIL, hb_socketGetFD( oIO:hSocket ), -1 ) ) + " nIdle=" + hb_NToS( nIdle ) )
            EXIT

         ENDIF

         nIdle++

         IF lPingSent

            IF nIdle > nPingTimeout

               ld( "WS: ping timeout - " + cIP )
               EXIT

            ENDIF

         ELSEIF nIdle >= nPingInterval
            // [B2] PING con nonce aleatorio de 4 bytes. Solo el PONG con
            // ese payload exacto cuenta como liveness. Guardamos el nonce
            // y el deadline wall-clock en oConn para que el CASE PONG
            // pueda hacer el matching.
            oConn:cPingNonce    := HIX_WsRandomPingNonce()
            oConn:nPingDeadline := hb_MilliSeconds() + nPingTimeout * 1000

            ld( "[WS] SEND PING fd=" + hb_NToS( iif( oIO:hSocket != NIL, hb_socketGetFD( oIO:hSocket ), -1 ) ) + " nIdle=" + hb_NToS( nIdle ) + " nonce=" + hb_StrToHex( oConn:cPingNonce ) )

            IF ! _HixWSSendPing( oConn, oConn:cPingNonce )

               EXIT

            ENDIF

            lPingSent := .T.
            nIdle     := 0

         ENDIF

         LOOP

      ENDIF

      // [B2] NO reseteamos nIdle/lPingSent al recibir cualquier frame.
      // Solo el PONG con nonce matching cuenta como liveness (ver CASE
      // WS_OP_PONG). Antes, un cliente que spameaba TEXT pero no
      // respondia PONGs mantenia la conexion "viva" indefinidamente —
      // detectar peer zombi era imposible.

      IF ! _HixWSDecodeFrame( oIO, cFrame, @nOpcode, @lFin, @cPayload )

         EXIT

      ENDIF

      DO CASE

         CASE nOpcode == WS_OP_CLOSE
            // [B1.W6.2] frames de control NO pueden fragmentarse (FIN debe ser 1)
            IF ! lFin
               ld( "WS: fragmented control frame (CLOSE) — protocol error" )
               _HixWSSendClose( oConn, 1002 )   // protocol error
               lActive := .F.
               LOOP
            ENDIF
            ld( "[WS] RECV CLOSE fd=" + hb_NToS( iif( oIO:hSocket != NIL, hb_socketGetFD( oIO:hSocket ), -1 ) ) )
            // [B7] echo close code del cliente — RFC 6455 §5.5.1
            IF Len( cPayload ) >= 2
               nCloseCode := Asc( SubStr( cPayload, 1, 1 ) ) * 256 + Asc( SubStr( cPayload, 2, 1 ) )
               _HixWSSendClose( oConn, nCloseCode )
            ELSE
               _HixWSSendClose( oConn )
            ENDIF
            ld( "[WS] SEND CLOSE fd=" + hb_NToS( iif( oIO:hSocket != NIL, hb_socketGetFD( oIO:hSocket ), -1 ) ) )
            lActive := .F.
         CASE nOpcode == WS_OP_PING
            IF ! lFin
               ld( "WS: fragmented control frame (PING) — protocol error" )
               _HixWSSendClose( oConn )
               lActive := .F.
               LOOP
            ENDIF
            _HixWSSendPong( oConn, cPayload )
         CASE nOpcode == WS_OP_PONG
            IF ! lFin
               ld( "WS: fragmented control frame (PONG) — protocol error" )
               _HixWSSendClose( oConn )
               lActive := .F.
               LOOP
            ENDIF
            // [B2] Solo PONG con el nonce matching del PING en vuelo
            // cancela el deadline y resetea el idle counter. Cualquier
            // otro PONG (unsolicited, nonce erroneo, repeticion de uno
            // viejo) es ignorado — RFC 6455 §5.5.3 permite al server
            // ignorar PONG sin ping emparejado.
            IF HIX_WsMatchAndClearPong( oConn, cPayload )
               lPingSent := .F.
               nIdle     := 0
               ld( "WS: pong matched - " + cIP )
            ELSE
               ld( "WS: pong without matching nonce - ignored - " + cIP )
            ENDIF
         CASE nOpcode == WS_OP_TEXT .OR. nOpcode == WS_OP_BINARY
            // [B1.W6.2] nuevo mensaje: no puede llegar mientras hay fragmentación abierta
            IF nFragOpcode != 0
               ld( "WS: new data frame while fragmenting — protocol error" )
               _HixWSSendClose( oConn )
               lActive := .F.
               LOOP
            ENDIF
            IF lFin
               ld( "WS: data " + hb_NToS( Len( cPayload ) ) + "B from " + cIP )
               HIX_Metric( HIXM_BYTES_IN, Len( cPayload ) )
               tFrame := hb_DateTime()
               HIX_WsSafeEval( bOnMessage, { oConn, cPayload, nOpcode }, "bOnMessage", cIP )
               HIX_MetricWsTiming( Int( ( hb_DateTime() - tFrame ) * 86400000 ) )
            ELSE
               // primer fragmento — abrir buffer
               nFragOpcode := nOpcode
               cFragBuffer := cPayload
               HIX_Metric( HIXM_BYTES_IN, Len( cPayload ) )
            ENDIF
         CASE nOpcode == WS_OP_CONTINUATION
            // [B1.W6.2] continuación sólo válida tras un data frame FIN=0
            IF nFragOpcode == 0
               ld( "WS: continuation without initial frame — protocol error" )
               _HixWSSendClose( oConn )
               lActive := .F.
               LOOP
            ENDIF
            IF Len( cFragBuffer ) + Len( cPayload ) > HIX_WS_MAX_FRAME_SIZE
               ld( "WS: fragmented message exceeds max size — rechazado" )
               _HixWSSendClose( oConn )
               lActive := .F.
               LOOP
            ENDIF
            cFragBuffer += cPayload
            HIX_Metric( HIXM_BYTES_IN, Len( cPayload ) )
            IF lFin
               ld( "WS: reassembled " + hb_NToS( Len( cFragBuffer ) ) + "B from " + cIP )
               tFrame := hb_DateTime()
               HIX_WsSafeEval( bOnMessage, { oConn, cFragBuffer, nFragOpcode }, "bOnMessage", cIP )
               HIX_MetricWsTiming( Int( ( hb_DateTime() - tFrame ) * 86400000 ) )
               nFragOpcode := 0
               cFragBuffer := ""
            ENDIF
         OTHERWISE
            ld( "WS: unknown opcode " + hb_NToS( nOpcode ) )
            _HixWSSendClose( oConn )
            lActive := .F.

      ENDCASE

   ENDDO

RETURN NIL

// ============================================================
STATIC FUNCTION _HixWSDecodeFrame( oIO, cHeader2, nOpcode, lFin, cPayload )

   LOCAL b1, b2, nMaskBit, nPayloadLen, cExtLen, cMask, cRawPayload, i
   LOCAL nRsv, lControl

   IF Len( cHeader2 ) < 2 ; RETURN .F. ; ENDIF

   b1 := Asc( SubStr( cHeader2, 1, 1 ) )
   b2 := Asc( SubStr( cHeader2, 2, 1 ) )

   lFin        := ( hb_bitAnd( b1, 0x80 ) != 0 )
   nRsv        := hb_bitAnd( b1, 0x70 )                   // [B1] RSV1|RSV2|RSV3
   nOpcode     := hb_bitAnd( b1, 0x0F )
   nMaskBit    := hb_bitAnd( b2, 0x80 )
   nPayloadLen := hb_bitAnd( b2, 0x7F )

   // [B1] RSV1/2/3 deben ser 0 — no negociamos extensiones (RFC 6455 §5.2)
   IF nRsv != 0
      ld( "WS: RSV bits set without negotiated extension — protocol error" )
      RETURN .F.
   ENDIF

   // [B1] Opcodes reservados (0x3-0x7 data, 0xB-0xF control) → protocol error
   IF ( nOpcode >= 0x3 .AND. nOpcode <= 0x7 ) .OR. nOpcode >= 0xB
      ld( "WS: reserved opcode " + hb_NToS( nOpcode ) )
      RETURN .F.
   ENDIF

   lControl := ( nOpcode >= 0x8 )

   // [B1] Frames de control: len <= 125 y FIN=1 (RFC 6455 §5.5)
   IF lControl .AND. nPayloadLen > 125
      ld( "WS: control frame payload > 125B" )
      RETURN .F.
   ENDIF

   // [B1] Server DEBE recibir frames enmascarados (RFC 6455 §5.1 server MUST close)
   IF nMaskBit == 0
      ld( "WS: unmasked frame from client — protocol error" )
      RETURN .F.
   ENDIF

   IF nPayloadLen == 126

      cExtLen := oIO:Read( 2, 5000 )
      // [B3] Lectura exacta — partial read = frame corrupto
      IF cExtLen == NIL .OR. Len( cExtLen ) != 2 ; RETURN .F. ; ENDIF

      nPayloadLen := Asc( SubStr( cExtLen, 1, 1 ) ) * 256 + Asc( SubStr( cExtLen, 2, 1 ) )
   ELSEIF nPayloadLen == 127
      // [B1.W6.1] leer los 8 bytes de longitud extendida — RFC 6455 §5.2
      cExtLen := oIO:Read( 8, 5000 )
      IF cExtLen == NIL .OR. Len( cExtLen ) != 8 ; RETURN .F. ; ENDIF
      // Soportamos hasta 2^32-1 (4 GB); los 4 bytes altos deben ser 0
      IF Asc( SubStr( cExtLen, 1, 1 ) ) != 0 .OR. ;
         Asc( SubStr( cExtLen, 2, 1 ) ) != 0 .OR. ;
         Asc( SubStr( cExtLen, 3, 1 ) ) != 0 .OR. ;
         Asc( SubStr( cExtLen, 4, 1 ) ) != 0
         ld( "WS: frame length > 4 GB — rechazado" )
         RETURN .F.
      ENDIF
      nPayloadLen := Asc( SubStr( cExtLen, 5, 1 ) ) * 16777216 + ;
                     Asc( SubStr( cExtLen, 6, 1 ) ) * 65536    + ;
                     Asc( SubStr( cExtLen, 7, 1 ) ) * 256      + ;
                     Asc( SubStr( cExtLen, 8, 1 ) )

   ENDIF

   cMask := oIO:Read( 4, 5000 )
   // [B3] Lectura exacta de la máscara
   IF cMask == NIL .OR. Len( cMask ) != 4 ; RETURN .F. ; ENDIF

   IF nPayloadLen > 0

      IF nPayloadLen > HIX_WS_MAX_FRAME_SIZE

         ld( "WS: frame too large" )
         RETURN .F.

      ENDIF

      cRawPayload := oIO:Read( nPayloadLen, 10000 )

      // [B3] Lectura exacta del payload — partial read = frame corrupto
      IF cRawPayload == NIL .OR. Len( cRawPayload ) != nPayloadLen ; RETURN .F. ; ENDIF

   ELSE
      cRawPayload := ""

   ENDIF

   cPayload := ""

   IF ! Empty( cRawPayload )

      FOR i := 1 TO Len( cRawPayload )

         cPayload += Chr( hb_bitXor( Asc( SubStr( cRawPayload, i, 1 ) ), ;
            Asc( SubStr( cMask, ( ( i - 1 ) % 4 ) + 1, 1 ) ) ) )

      NEXT

   ENDIF

   // [B1] CLOSE validation (RFC 6455 §5.5.1):
   // - payload vacío (sin código) = válido.
   // - payload >= 2 bytes: primeros 2 son el status code → validar rango.
   // - payload 1 byte = inválido.
   IF nOpcode == WS_OP_CLOSE
      IF Len( cPayload ) == 1
         ld( "WS: CLOSE with 1-byte payload — protocol error" )
         RETURN .F.
      ELSEIF Len( cPayload ) >= 2
         IF ! _HIX_IsValidCloseCode( Asc( SubStr( cPayload, 1, 1 ) ) * 256 + Asc( SubStr( cPayload, 2, 1 ) ) )
            ld( "WS: CLOSE with invalid status code" )
            RETURN .F.
         ENDIF
         // El resto del payload (bytes 3+) debe ser UTF-8 válido (reason).
         IF Len( cPayload ) > 2 .AND. ! _HIX_IsValidUtf8( SubStr( cPayload, 3 ) )
            ld( "WS: CLOSE reason not UTF-8" )
            RETURN .F.
         ENDIF
      ENDIF
   ENDIF

   // [B1] TEXT frames: validar UTF-8 cuando el payload es un mensaje
   // completo (FIN=1 y no es continuation). Fragmentos se validan al
   // reensamblar — fuera del alcance del decodificador puntual.
   IF nOpcode == WS_OP_TEXT .AND. lFin .AND. ! Empty( cPayload )
      IF ! _HIX_IsValidUtf8( cPayload )
         ld( "WS: TEXT payload not UTF-8" )
         RETURN .F.
      ENDIF
   ENDIF

RETURN .T.

// ============================================================
// [B1] HIX_IsValidCloseCode — rango permitido RFC 6455 §7.4
//   - 1000..1011 (excepto 1004, 1005, 1006 reservados endpoint-side)
//   - 3000..4999 (reservado para IANA / aplicación)
// ============================================================
STATIC FUNCTION _HIX_IsValidCloseCode( nCode )
   IF nCode == 1004 .OR. nCode == 1005 .OR. nCode == 1006 .OR. nCode == 1016
      RETURN .F.
   ENDIF
   IF nCode >= 1000 .AND. nCode <= 1011
      RETURN .T.
   ENDIF
   IF nCode >= 3000 .AND. nCode <= 4999
      RETURN .T.
   ENDIF
RETURN .F.

FUNCTION HIX_WsIsValidCloseCode( nCode )
RETURN _HIX_IsValidCloseCode( nCode )

// ============================================================
// [B1] HIX_IsValidUtf8 — valida secuencias UTF-8 bien formadas.
// Rechaza overlong encodings y surrogates (U+D800..U+DFFF).
// Implementación byte a byte sin dependencias externas.
// ============================================================
STATIC FUNCTION _HIX_IsValidUtf8( cStr )

   LOCAL i, nLen, b, nSeq, nCode, j, nCont

   nLen := Len( cStr )
   i    := 1

   DO WHILE i <= nLen

      b := Asc( SubStr( cStr, i, 1 ) )

      DO CASE
      CASE b < 0x80
         // 1-byte ASCII
         i++
         LOOP
      CASE hb_bitAnd( b, 0xE0 ) == 0xC0
         nSeq  := 2
         nCode := hb_bitAnd( b, 0x1F )
      CASE hb_bitAnd( b, 0xF0 ) == 0xE0
         nSeq  := 3
         nCode := hb_bitAnd( b, 0x0F )
      CASE hb_bitAnd( b, 0xF8 ) == 0xF0
         nSeq  := 4
         nCode := hb_bitAnd( b, 0x07 )
      OTHERWISE
         RETURN .F.
      ENDCASE

      IF i + nSeq - 1 > nLen
         RETURN .F.
      ENDIF

      FOR j := 1 TO nSeq - 1
         nCont := Asc( SubStr( cStr, i + j, 1 ) )
         IF hb_bitAnd( nCont, 0xC0 ) != 0x80
            RETURN .F.
         ENDIF
         nCode := nCode * 64 + hb_bitAnd( nCont, 0x3F )
      NEXT

      // Overlong detection
      IF ( nSeq == 2 .AND. nCode < 0x80 ) .OR. ;
         ( nSeq == 3 .AND. nCode < 0x800 ) .OR. ;
         ( nSeq == 4 .AND. nCode < 0x10000 )
         RETURN .F.
      ENDIF

      // Surrogates y fuera de rango Unicode
      IF ( nCode >= 0xD800 .AND. nCode <= 0xDFFF ) .OR. nCode > 0x10FFFF
         RETURN .F.
      ENDIF

      i += nSeq

   ENDDO

RETURN .T.

FUNCTION HIX_WsIsValidUtf8( cStr )
RETURN _HIX_IsValidUtf8( cStr )

// [B1.W6.2] wrappers públicos para tests: permiten alimentar frames simulados
// al bucle real sin abrir socket. También expone build de frame client-side
// (con máscara) para que los tests puedan generar tráfico de entrada válido.
FUNCTION HIX_WSTestRunFrameLoop( oConn, bOnMessage )
RETURN _HixWSFrameLoop( oConn, bOnMessage )

FUNCTION HIX_WSTestBuildClientFrame( nOpcode, lFin, cPayload )
   LOCAL cFrame, nLen, b1, cMask, i, c
   hb_default( @cPayload, "" )
   hb_default( @lFin, .T. )
   nLen := Len( cPayload )
   b1   := iif( lFin, 0x80, 0x00 ) + hb_bitAnd( nOpcode, 0x0F )
   cFrame := Chr( b1 )
   // MASK bit + length (cliente SIEMPRE enmascara — RFC 6455 §5.3)
   IF nLen < 126
      cFrame += Chr( 0x80 + nLen )
   ELSEIF nLen < 65536
      cFrame += Chr( 0x80 + 126 ) + Chr( Int( nLen / 256 ) ) + Chr( nLen % 256 )
   ELSE
      cFrame += Chr( 0x80 + 127 ) + ;
         Chr(0) + Chr(0) + Chr(0) + Chr(0) + ;
         Chr( Int( nLen / 16777216 ) % 256 ) + ;
         Chr( Int( nLen / 65536    ) % 256 ) + ;
         Chr( Int( nLen / 256      ) % 256 ) + ;
         Chr(       nLen              % 256 )
   ENDIF
   // máscara determinista (test-only) para poder reproducir bit a bit
   cMask := Chr( 0xA1 ) + Chr( 0xB2 ) + Chr( 0xC3 ) + Chr( 0xD4 )
   cFrame += cMask
   FOR i := 1 TO nLen
      c := hb_bitXor( Asc( SubStr( cPayload, i, 1 ) ), Asc( SubStr( cMask, ( ( i - 1 ) % 4 ) + 1, 1 ) ) )
      cFrame += Chr( c )
   NEXT
RETURN cFrame

STATIC FUNCTION _HixWSBuildFrame( nOpcode, cPayload )

   LOCAL cFrame, nLen

   hb_default( @cPayload, "" )
   nLen   := Len( cPayload )
   cFrame := Chr( 0x80 + nOpcode )

   IF nLen < 126

      cFrame += Chr( nLen )
   ELSEIF nLen < 65536
      cFrame += Chr( 126 ) + Chr( Int( nLen / 256 ) ) + Chr( nLen % 256 )

   ELSE
      // [B1.W6.1] payload >= 65536 — código 127 + 8 bytes big-endian (RFC 6455 §5.2)
      cFrame += Chr( 127 ) + ;
         Chr(0) + Chr(0) + Chr(0) + Chr(0) + ;
         Chr( Int( nLen / 16777216 ) % 256 ) + ;
         Chr( Int( nLen / 65536    ) % 256 ) + ;
         Chr( Int( nLen / 256      ) % 256 ) + ;
         Chr(       nLen              % 256 )

   ENDIF

   cFrame += cPayload

RETURN cFrame

// [B2] Genera un nonce de 4 bytes aleatorios para usar como payload del
// PING en vuelo. RFC 6455 permite payload arbitrario en PING; el peer
// legit DEBE responder PONG con el mismo payload. Un atacante que
// quiera spamear PONGs "de keepalive" sin llegada real tendria que
// adivinar 32 bits de nonce por cada PING — probabilidad 1/2^32 por
// intento. Usa hb_randomInt (Xorshift64) porque PRNG criptografico no
// hace falta aqui: no es un secreto, solo un marcador de identidad.
FUNCTION HIX_WsRandomPingNonce()
   LOCAL c := ""
   LOCAL i
   FOR i := 1 TO 4
      c += hb_bChar( hb_randomInt( 0, 255 ) )
   NEXT
RETURN c

// [B2] Comprueba si cPayload matchea el nonce del PING en vuelo. Si si,
// limpia el estado (nonce="", deadline=0) y devuelve .T. Si no, devuelve
// .F. sin tocar nada — el PONG basura NO cuenta como liveness. Expuesta
// publica para permitir tests unitarios del contrato sin arrancar un
// frame loop completo. No toma el mutex: operaciones sobre strings y
// numericos pequenos son atomicas en Harbour.
FUNCTION HIX_WsMatchAndClearPong( oConn, cPayload )

   LOCAL lMatch := .F.

   IF oConn != NIL .AND. ;
      ! Empty( oConn:cPingNonce ) .AND. ;
      cPayload == oConn:cPingNonce

      oConn:cPingNonce    := ""
      oConn:nPingDeadline := 0
      lMatch := .T.

   ENDIF

RETURN lMatch

// [B1.W1] frames de control bajo oConn:oMutex — simétrico a Send/Close (A2.03)
// [B2] cPayload opcional — si se omite se emite PING sin payload (legacy).
//      El caller tipicamente pasa el nonce de HIX_WsRandomPingNonce() y
//      guarda ese nonce en oConn:cPingNonce antes de llamar.
STATIC FUNCTION _HixWSSendPing( oConn, cPayload )
   LOCAL lOk := .F.
   cPayload := hb_defaultValue( cPayload, "" )
   hb_mutexLock( oConn:oMutex )
   IF ! oConn:lClosed
      lOk := oConn:oIO:Write( _HixWSBuildFrame( WS_OP_PING, cPayload ) )
   ENDIF
   hb_mutexUnlock( oConn:oMutex )
RETURN lOk

STATIC FUNCTION _HixWSSendPong( oConn, cPayload )
   hb_mutexLock( oConn:oMutex )
   IF ! oConn:lClosed
      oConn:oIO:Write( _HixWSBuildFrame( WS_OP_PONG, cPayload ) )
   ENDIF
   hb_mutexUnlock( oConn:oMutex )
RETURN NIL

// [B7] _HixWSSendClose — emite el CLOSE frame del servidor.
// Si el cliente envió un status code válido lo echoamos como payload
// (2 bytes big-endian). Si el cliente envió payload vacío o sin código,
// cerramos también sin payload (1005 implícito, RFC 6455 §7.1.5).
// Si nCode == NIL → cierre sin payload. Si nCode >= 1000 → payload 2B.
// Marca lClosing=.T. ANTES del Write para bloquear data frames concurrentes.
STATIC FUNCTION _HixWSSendClose( oConn, nCode )

   LOCAL cPayload := ""

   IF nCode != NIL .AND. nCode >= 1000 .AND. nCode <= 65535
      cPayload := Chr( Int( nCode / 256 ) ) + Chr( nCode % 256 )
   ENDIF

   hb_mutexLock( oConn:oMutex )
   IF ! oConn:lClosed
      oConn:lClosing := .T.
      oConn:oIO:Write( _HixWSBuildFrame( WS_OP_CLOSE, cPayload ) )
   ENDIF
   hb_mutexUnlock( oConn:oMutex )

RETURN NIL

// Public wrapper para tests
FUNCTION HIX_WsSendCloseWithCode( oConn, nCode )
RETURN _HixWSSendClose( oConn, nCode )

// Public wrapper so unit tests can verify frame byte encoding
FUNCTION HIX_WsBuildFrame( nOpcode, cPayload )
RETURN _HixWSBuildFrame( nOpcode, cPayload )

// [B1/B3] Public wrapper para tests del decoder (frame parsing).
FUNCTION HIX_WsDecodeFrame( oIO, cHeader2, nOpcode, lFin, cPayload )
RETURN _HixWSDecodeFrame( oIO, cHeader2, @nOpcode, @lFin, @cPayload )

// ============================================================
// Audit A2.04 — envuelve un callback WS en TRY/CATCH.
// Un throw del handler de usuario NO debe abortar el cleanup
// (Close + MetricDec) ni romper el frame loop.
//   bCb   : codeblock del handler (o NIL — no-op).
//   aArgs : array de argumentos a pasar al codeblock.
//   cKind : etiqueta para el log ("bOnConnect"/"bOnMessage"/"bOnClose").
//   cIP   : IP del peer, para el log.
// Retorna .T. si el eval terminó limpio; .F. si CATCH atrapó excepción.
// ============================================================
FUNCTION HIX_WsSafeEval( bCb, aArgs, cKind, cIP )

   LOCAL oError

   IF bCb == NIL

      RETURN .T.

   ENDIF

   TRY

      DO CASE
      CASE Len( aArgs ) == 1
         Eval( bCb, aArgs[ 1 ] )
      CASE Len( aArgs ) == 2
         Eval( bCb, aArgs[ 1 ], aArgs[ 2 ] )
      CASE Len( aArgs ) == 3
         Eval( bCb, aArgs[ 1 ], aArgs[ 2 ], aArgs[ 3 ] )
      OTHERWISE
         Eval( bCb )
      ENDCASE

   CATCH oError

      le( "WS " + cKind + " error [" + cIP + "]: " + oError:description )
      HIX_Metric( HIXM_WS_CB_ERRORS )
      RETURN .F.

   END

RETURN .T.
