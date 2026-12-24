/*-----------------------------------------------------------
  File ......: hix_worker_http.prg
  Author.....: Carles Aubia Floresvi (Charly 9000)
  Created....: 2026-04-21
  Description: HTTP worker — handles keep-alive loop, reads request,
               dispatches to router.
  License....: This Source Code Form is subject to the terms of the
               Mozilla Public License, v. 2.0. (https://mozilla.org/MPL/2.0/).
               Copyright (c) 2026 Carles Aubia Floresví - HIX Server Project
 -----------------------------------------------------------*/

#DEFINE HIX_LOG_MODULE HIX_MOD_WORKER_HTTP
#INCLUDE "hix_logger.ch"
#include "hix_const.ch"

FUNCTION HIX_WorkerHTTP( aJob )

   LOCAL oIO, cIP, oSrv, cPeek, cTipo
   LOCAL nReqs        := 0
   LOCAL lKeepAlive   := .T.
   LOCAL lStreamMode  := .F.   // este worker migró a stream via RespondStart

   // [2.7.0] Cacheamos la config pool_http una vez al arrancar el worker.
   // Antes era literal en el hot path: nReqs>=100 (keep_alive_max) y el
   // default HIX_DEFAULT_READ_MS=2000 en oIO:ReadHeaders. El operador tocaba
   // hix.json y no pasaba nada. El lookup UConfig sólo paga la primera vez
   // por vida del worker, no por request.
   LOCAL nReadTimeout      := UConfig( "pool_http", "read_timeout_ms", HIX_DEFAULT_READ_MS )
   LOCAL nKeepAliveMax     := UConfig( "pool_http", "keep_alive_max",  100 )
   LOCAL lKeepAliveEnabled := UConfig( "pool_http", "keep_alive",      .T. )

   // Path SSL: el accept loop pasó el socket raw; hacemos el handshake aquí
   // para no bloquear el accept loop durante el apretón de manos TLS.

   IF Len( aJob ) >= 3 .AND. HB_ISOBJECT( aJob[ 3 ] )

      cIP := aJob[ 2 ]
      oIO := aJob[ 3 ]:CreateIO( aJob[ 1 ] )
      oSrv := iif( Len( aJob ) >= 4, aJob[ 4 ], NIL )

      IF oIO:hSSLSession == NIL

         ld( "SSL handshake failed from " + cIP )
         oIO:Close()
         RETURN NIL

      ENDIF

      // [B1.W5] Post-handshake redispatch: en modo SSL el accept loop NO
      // puede clasificar el protocolo (bytes cifrados) y despacha todo al
      // pool HTTP. Aquí, ya con la sesión TLS establecida, hacemos peek de
      // los bytes descifrados y re-encolamos al pool destino si el cliente
      // pidió WS/LongPoll. Sin esto, N clientes WSS saturan el pool HTTP y
      // dejan al usuario configurando pool_ws.workers en balde bajo TLS.
      IF oSrv != NIL

         cPeek := HIX_SocketPeekSSL( oIO, HIX_DEFAULT_PEEK_BYTES, HIX_DEFAULT_PEEK_MS )

         IF cPeek != NIL

            cTipo := HIX_DetectProtocol( cPeek )

            DO CASE

               CASE cTipo == HIX_CONN_WS

                  IF oSrv:oPoolWS:Dispatch( { oIO, cIP } )

                     RETURN NIL   // el pool WS es dueño de oIO ahora

                  ENDIF

                  lw( "SSL redispatch: pool WS full — 503 to " + cIP )
                  HIX_ResponseRaw( oIO, '{"error":"Service Unavailable"}', "json", 503, .F. )
                  oIO:Close()
                  RETURN NIL

               CASE cTipo == HIX_CONN_LONGPOLL

                  IF oSrv:oPoolOtros:Dispatch( { oIO, cIP, cTipo } )

                     RETURN NIL

                  ENDIF

                  lw( "SSL redispatch: pool Otros full — 503 to " + cIP )
                  HIX_ResponseRaw( oIO, '{"error":"Service Unavailable"}', "json", 503, .F. )
                  oIO:Close()
                  RETURN NIL

            ENDCASE

         ENDIF

      ENDIF

   ELSE
      oIO := aJob[ 1 ]
      cIP := aJob[ 2 ]

   ENDIF

   HIX_Metric( HIXM_ACTIVE_HTTP )

   DO WHILE lKeepAlive

      // Bail out immediately on shutdown so hb_threadJoin in
      // pool:Stop() can return. Without this, a keep-alive worker
      // keeps servicing polls from the client indefinitely and
      // never checks the pool's stop flag.

      IF ! HIX_ServerIsRunning()

         EXIT

      ENDIF

      nReqs++

      IF ! _HixKeepAliveContinue( nReqs, nKeepAliveMax, lKeepAliveEnabled )

         lKeepAlive := .F.

      ENDIF

      IF ! _HixHTTPProcessOne( oIO, cIP, @lKeepAlive, @lStreamMode, nReadTimeout )

         EXIT

      ENDIF

   ENDDO

   oIO:Close()

   // Si RespondStart swappeó el contador (Dec HTTP + Inc OTROS), aquí toca
   // Dec OTROS. Si no hubo stream, Dec HTTP normal.
   IF lStreamMode
      HIX_MetricDec( HIXM_ACTIVE_OTROS )
   ELSE
      HIX_MetricDec( HIXM_ACTIVE_HTTP  )
   ENDIF

RETURN NIL

// ============================================================
// [2.7.0] _HixKeepAliveContinue — decide si el worker sigue en keep-alive
// tras la enésima request. Extraído como función testable (no STATIC).
// Semántica:
//   - lEnabled=.F. → cerrar siempre tras 1 request (server-side kill switch).
//   - nReqs >= nMax → cerrar tras la enésima (pool_http.keep_alive_max).
//   - en otro caso, continuar.
// ============================================================
FUNCTION _HixKeepAliveContinue( nReqs, nMax, lEnabled )

   IF ! lEnabled

      RETURN .F.

   ENDIF

   IF nReqs >= nMax

      RETURN .F.

   ENDIF

RETURN .T.

// ============================================================
STATIC FUNCTION _HixHTTPProcessOne( oIO, cIP, lKeepAlive, lStreamMode, nReadTimeout )

   LOCAL oReq, oError, bHandler
   LOCAL tBefore, nMs

   oReq := THixRequest():New( oIO, cIP, HIX_IsProxied() )

   IF ! oReq:Read( nReadTimeout )

      IF oReq:nReadError == HIX_REQ_ERR_BADREQ

         HIX_ResponseRaw( oIO, hb_jsonEncode( { "error" => _( 'ERR_BAD_REQUEST' ) } ), "json", 400, .F. )

      ELSEIF oReq:nReadError == HIX_REQ_ERR_TE_UNSUPPORTED

         // Claim 3 / F3 — Transfer-Encoding de entrada no soportado.
         HIX_ResponseRaw( oIO, hb_jsonEncode( { "error" => _( "REQ_TE_UNSUPPORTED" ) } ), "json", 501, .F. )

      ELSEIF oReq:nReadError == HIX_REQ_ERR_TOOLARGE

         // Claim 3 / F2 — Content-Length > HIX_MAX_BODY_SIZE detectado en Read().
         HIX_ResponseRaw( oIO, hb_jsonEncode( { "error" => "Payload Too Large" } ), "json", 413, .F. )

      ELSEIF oReq:nReadError == HIX_REQ_ERR_HEADERS_TOOLARGE

         // [D14] Headers acumulados > HIX_MAX_HEADER_SIZE sin CRLFCRLF.
         // Devolvemos 431 explícito en lugar de cerrar silenciosamente.
         HIX_ResponseRaw( oIO, hb_jsonEncode( { "error" => _( "REQ_HEADERS_TOOLARGE_HTTP" ) } ), "json", 431, .F. )

      ENDIF

      lKeepAlive := .F.
      RETURN .F.

   ENDIF

   // A1.23 — Rechazar Content-Length > HIX_MAX_BODY_SIZE antes de que el
   // handler intente leer el body. Emitimos 413 y cerramos keep-alive; el
   // cliente ya envió (o va a enviar) los bytes, pero no los procesamos.
   // [A2.11] Sumar cBodyPre al total: los bytes ya leídos con los headers
   // también cuentan hacia el límite.
   IF oReq:ContentLength() + Len( oReq:cBodyPre ) > HIX_MAX_BODY_SIZE

      lw( "413 Payload Too Large: Content-Length=" + hb_ntos( oReq:ContentLength() ) + " prebuf=" + hb_ntos( Len( oReq:cBodyPre ) ) + " path=" + oReq:cPath )
      HIX_ResponseRaw( oIO, hb_jsonEncode( { "error" => "Payload Too Large" } ), "json", 413, .F. )
      lKeepAlive := .F.
      RETURN .F.

   ENDIF

   // [A-08] AND con la decisión del servidor que llega por
   // referencia desde el loop (_HixKeepAliveContinue fija .F.
   // cuando el kill-switch está armado). Sobreescribir sin AND
   // convertía keep_alive/keep_alive_max en placebo.
   // [2a pasada A-08] Reflejar la decisión fusionada en oReq
   // ANTES del dispatch: oReq:Respond emite "Connection:" leyendo
   // ::lKeepAlive — si solo actualizamos el local, la cabecera
   // decía "keep-alive" aunque el worker fuera a cerrar.
   oReq:lKeepAlive := oReq:lKeepAlive .AND. lKeepAlive
   lKeepAlive      := oReq:lKeepAlive

   IF ! _HixHostAllowed( oReq:Header( "host", "" ) )

      HIX_ResponseRaw( oIO, hb_jsonEncode( { "error" => "Invalid Host" } ), "json", 400, .F. )
      lKeepAlive := .F.
      RETURN .F.

   ENDIF

   // WebSocket upgrade fallback: el peek no detectó "upgrade: websocket"
   // (cabecera fuera de los primeros peek_bytes, o RTT > peek_timeout_ms —
   // típico detrás de Cloudflare/proxies). Aplica tanto a SSL como a plano.

   IF Lower( oReq:Header( "upgrade" ) ) == "websocket"

      lKeepAlive := .F.
      HIX_HandleWSUpgrade( oReq, cIP )
      RETURN .F.

   ENDIF

   // [D12] Pre-leer el body cuando sabemos que la ruta lo va a necesitar
   // (POST/PUT/PATCH con Content-Length>0). Si llega truncado, emitir 400
   // antes del dispatch: ningún handler debe recibir un body a medio
   // llegar que pueda interpretar como válido (p.ej. JSON parseado parcial).
   // ReadBody es idempotente — el handler luego hace su UJson/UPost sobre
   // el cache sin coste doble. ContentLength <= 0 (GET/DELETE con body=0)
   // pasa por este early return sin leer.
   // [D17 v2.5.31] Extendido a cualquier método con CL>0. GET/DELETE con
   // body truncado también se rechaza pre-dispatch: no queremos ejecutar
   // el handler, responder OK, y luego cerrar la conexión por drain-fail
   // (confusión de telemetría + cliente puede asumir que su body se
   // procesó parcialmente).
   IF oReq:ContentLength() > 0

      oReq:ReadBody()

      IF oReq:nReadError == HIX_REQ_ERR_TRUNCATED

         lw( "400 Bad Request: body truncated, path=" + oReq:cPath + ;
             " method=" + oReq:cMethod + " cl=" + hb_NToS( oReq:ContentLength() ) )
         HIX_ResponseRaw( oIO, hb_jsonEncode( { "error" => _( "REQ_BODY_TRUNCATED_HTTP" ) } ), "json", 400, .F. )
         lKeepAlive := .F.
         RETURN .F.

      ENDIF

   ENDIF

   tBefore := hb_DateTime()

   // [A2.09] TRY/FINALLY externo para garantizar cleanup del contexto TLS
   // (s_oCurrentCtx y s_oRequest) por cualquier ruta de salida — incluido
   // el drain body, métricas y anomaly recorder posteriores al handler.
   // Sin esto, keep-alive reciclaba el hilo con el context del request
   // anterior → helpers Ux*/HIX_GetContext devolvían datos stale.

   TRY

      TRY

         HIX_RouteDispatch( oReq )
      CATCH oError
         le( "Handler error [" + oReq:cPath + "]: " + oError:Description + ' (' + oError:operation + ')'  )
         HIX_Metric( HIXM_ERRORS )
         bHandler := HIX_GetErrorHandler()

         TRY

            IF bHandler != NIL

               Eval( bHandler, oError, oReq )
            ELSE
               HIX_ShowError( oError, oReq )

            ENDIF

         CATCH
            oReq:Respond( { "error" => _( 'ERR_INTERNAL_SERVER_ERROR' ) }, 500 )

         END

      END

      // Drain any unread request body before recycling the keep-alive
      // connection. Handlers may skip UBody()/UJson() (e.g. they only
      // care about query params); those unread bytes would become garbage
      // at the front of the next request on the same socket → 400 Bad
      // Request from _HixHTTPProcessOne on the following iteration.
      // ReadBody is idempotent (cached in ::cBody), so this is a no-op if
      // the handler already consumed it.

      // [D17 v2.5.31] Drain para cualquier método cuando CL>0. Antes solo
      // POST/PUT/PATCH; GET/DELETE con body enviado por un cliente raro o
      // malicioso dejaban bytes pendientes que envenenaban la siguiente
      // request en keep-alive. RFC 9110 §9.3 lo desaconseja pero no lo
      // prohíbe, así que drenar + continuar es la lectura segura. Si el
      // drain falla (trunc, timeout), ReadBody ya pone lKeepAlive=.F.
      // (D12), así que el canal se cierra limpiamente.
      IF oReq:lKeepAlive .AND. oReq:ContentLength() > 0

         oReq:ReadBody()

      ENDIF

      nMs := Int( ( hb_DateTime() - tBefore ) * 86400000 )
      HIX_MetricTiming( nMs, oReq:cPath, oReq:lWasStream )

      // Propagar al worker que este request migró a modo stream, para que
      // el HIX_MetricDec final apunte al contador correcto (OTROS, no HTTP).
      IF oReq:lWasStream
         lStreamMode := .T.
      ENDIF

      HIX_AnomalyRecord( cIP, oReq:nResponseStatus )

      // [A-08] Ver nota arriba — AND con la autoridad del servidor.
      // Mantener los dos en sincronía tras el dispatch por si el handler
      // tocó oReq:lKeepAlive (p.ej. SSE que fuerza close).
      oReq:lKeepAlive := oReq:lKeepAlive .AND. lKeepAlive
      lKeepAlive      := oReq:lKeepAlive

   FINALLY
      HIX_SetContext( NIL )
      HIX_SetRequest( NIL )
   END

RETURN .T.

// ============================================================
// _HixHostAllowed — valida Host header contra server.allowed_hosts.
// [H10] Antes: lista vacía aceptaba cualquier Host sin verificar
// siquiera que el header tuviera caracteres legales. Ahora:
//   1. Siempre valida el formato del Host (rechaza CRLF, control
//      chars, comas, espacios internos — vectores de Host
//      poisoning via cabeceras compuestas).
//   2. Si server.strict_host = .T. y allowed_hosts está vacío,
//      el servidor rechaza todo (fail-closed: el operador debe
//      declarar la lista explícitamente).
//   3. Si allowed_hosts está poblado se aplica la whitelist
//      habitual (entradas separadas por coma/espacio, "*",
//      "*.example.com").
// ============================================================
STATIC FUNCTION _HixHostAllowed( cHost )

   LOCAL cAllowed, aList, cItem, cHostLower, cItemLower, cSuffix
   LOCAL lStrict

   cHostLower := Lower( AllTrim( hb_defaultValue( cHost, "" ) ) )

   // [H10] Validación de formato: cualquier byte fuera del set
   // RFC 3986 reg-name (incluyendo '[' ']' ':' para IPv6/puerto)
   // es una señal clara de Host malicioso. Rechazar antes de
   // tocar la lista.
   IF ! _HixHostFormatOk( cHostLower )

      RETURN .F.

   ENDIF

   cAllowed := AllTrim( UConfig( "server", "allowed_hosts", "" ) )
   lStrict  := hb_defaultValue( UConfig( "server", "strict_host", .F. ), .F. )

   IF Empty( cAllowed )

      // Backcompat: con strict_host=.F. y lista vacía, aceptar
      // (tras haber validado el formato). strict_host=.T. →
      // fail-closed: el operador debe declarar allowed_hosts.
      RETURN ! lStrict

   ENDIF

   IF ( "]" $ cHostLower ) .AND. Left( cHostLower, 1 ) == "["

      cHostLower := SubStr( cHostLower, 1, At( "]", cHostLower ) )
   ELSEIF ":" $ cHostLower

      cHostLower := SubStr( cHostLower, 1, At( ":", cHostLower ) - 1 )

   ENDIF

   aList := hb_ATokens( StrTran( cAllowed, ",", " " ), " " )

   FOR EACH cItem IN aList

      cItemLower := Lower( AllTrim( cItem ) )

      IF Empty( cItemLower )

         LOOP

      ENDIF

      IF cItemLower == "*" .OR. cItemLower == cHostLower

         RETURN .T.

      ENDIF

      IF Left( cItemLower, 2 ) == "*."

         cSuffix := SubStr( cItemLower, 2 )

         IF Right( cHostLower, Len( cSuffix ) ) == cSuffix

            RETURN .T.

         ENDIF

      ENDIF

   NEXT

RETURN .F.

// ============================================================
// [H10] HIX_HostCheckForTest — wrapper pública sobre
// _HixHostAllowed para tests de regresión. NO usar en código
// de aplicación; el worker invoca _HixHostAllowed directamente.
// ============================================================
FUNCTION HIX_HostCheckForTest( cHost )
RETURN _HixHostAllowed( cHost )

// ============================================================
// [H10] _HixHostFormatOk — valida el formato del Host header.
// Acepta caracteres de reg-name RFC 3986 (letras, dígitos, '-',
// '.', '_', '~') + ':' para el puerto + '[' ']' para IPv6
// literal. Rechaza vacío, control chars, CR, LF, espacio
// interno, coma (Host duplicado/fusionado), '/'.
// ============================================================
STATIC FUNCTION _HixHostFormatOk( cHost )

   LOCAL cAllowed := "abcdefghijklmnopqrstuvwxyz0123456789-._~:[]"
   LOCAL i, cCh

   IF Empty( cHost ) .OR. Len( cHost ) > 255

      RETURN .F.

   ENDIF

   FOR i := 1 TO Len( cHost )

      cCh := SubStr( cHost, i, 1 )

      IF ! ( cCh $ cAllowed )

         RETURN .F.

      ENDIF

   NEXT

RETURN .T.
