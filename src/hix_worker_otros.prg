/*-----------------------------------------------------------
  File ......: hix_worker_otros.prg
  Author.....: Carles Aubia Floresvi (Charly 9000)
  Created....: 2026-04-21
  Description: SSE and LongPoll worker — holds connection open and streams
               events to client.
  License....: This Source Code Form is subject to the terms of the
               Mozilla Public License, v. 2.0. (https://mozilla.org/MPL/2.0/).
               Copyright (c) 2026 Carles Aubia Floresví - HIX Server Project
 -----------------------------------------------------------*/
#DEFINE HIX_LOG_MODULE HIX_MOD_WORKER_OTROS

#INCLUDE "hix_logger.ch"

// [2a pasada A-10] Contadores DoS SSE/long-poll. Mismo patron
// que WS (B6): un mutex, total global + hash { cIP => nActivas }.
STATIC s_nRestActive  := 0
STATIC s_hRestPerIp   := NIL
STATIC s_oRestConnMtx := NIL


STATIC PROCEDURE _RestLimitsInit()
   IF s_oRestConnMtx == NIL
      s_oRestConnMtx := hb_mutexCreate()
      s_hRestPerIp   := { => }
   ENDIF
RETURN


FUNCTION HIX_WorkerRest( aJob )

   LOCAL oIO   := aJob[ 1 ]
   LOCAL cIP   := aJob[ 2 ]
   LOCAL cTipo := aJob[ 3 ]
   LOCAL oReq
   LOCAL hCfg, nMaxTotal, nMaxPerIp
   LOCAL lProxied, nReservePerIp, cReleaseIP, cRealIP

   HIX_Metric( HIXM_ACTIVE_OTROS )

   _RestLimitsInit()
   hCfg      := HIX_GetConfig( "pool_rest" )
   nMaxTotal := iif( HB_ISHASH( hCfg ), hb_HGetDef( hCfg, "max_connections", 0 ), 0 )
   nMaxPerIp := iif( HB_ISHASH( hCfg ), hb_HGetDef( hCfg, "max_per_ip",      0 ), 0 )

   // [Instinct I-02] Detrás de un proxy, el socket IP es la IP del proxy
   // (todos los visitantes comparten). Reservar per-IP con esa IP
   // convierte max_per_ip en un cap total desde el proxy. Diferimos
   // el cap per-IP hasta después de resolver XFF en Read().
   lProxied      := HIX_IsProxied()
   nReservePerIp := iif( lProxied, 0, nMaxPerIp )
   cReleaseIP    := cIP   // IP que usaremos para Release al final

   // [2a pasada A-10] Reserva atomica antes de abrir el stream.
   // Rechaza con 503 limpio sin ocupar slot cuando se supera el cap
   // total o per-IP (mismo patron que WS/B6).
   IF ! HIX_RestConnReserve( cIP, nMaxTotal, nReservePerIp )
      lw( "REST: connection limit reached — reject " + cIP + ;
          " (total=" + hb_NToS( HIX_RestConnActive() ) + ;
          "/" + hb_NToS( nMaxTotal ) + ;
          " perip=" + hb_NToS( HIX_RestConnActiveForIp( cIP ) ) + ;
          "/" + hb_NToS( nMaxPerIp ) + ")" )
      HIX_ResponseRaw( oIO, hb_jsonEncode( { "error" => "stream capacity exceeded" } ), "json", 503, .F. )
      oIO:Close()
      HIX_MetricDec( HIXM_ACTIVE_OTROS )
      RETURN NIL
   ENDIF

   oReq := THixRequest():New( oIO, cIP, lProxied )

   IF ! oReq:Read()

      IF oReq:nReadError == HIX_REQ_ERR_BADREQ

         HIX_ResponseRaw( oIO, hb_jsonEncode( { "error" => _( 'ERR_BAD_REQUEST' ) } ), "json", 400, .F. )

      ENDIF

      oIO:Close()
      HIX_MetricDec( HIXM_ACTIVE_OTROS )
      HIX_RestConnRelease( cReleaseIP )
      RETURN NIL

   ENDIF

   // [Instinct v2.7.5 encargo #1] Tras Read(), la identidad del visitante
   // resuelta por trusted_proxies es `oReq:RealIP()`. `oReq:cIP` se setea
   // en THixRequest:New y NO se reescribe en Read — es siempre la IP TCP.
   // El fix anterior (v2.7.4 I-02) usaba `oReq:cIP != cIP`, siempre falso,
   // por lo que el upgrade per-IP nunca se ejecutaba tras proxy.
   IF lProxied .AND. nMaxPerIp > 0
      cRealIP := oReq:RealIP()
      IF ! HIX_RestConnUpgradePerIp( cRealIP, nMaxPerIp )
         lw( "REST: per-IP cap exceeded for real-IP " + cRealIP + ;
             " (socket=" + cIP + ;
             " perip=" + hb_NToS( HIX_RestConnActiveForIp( cRealIP ) ) + ;
             "/" + hb_NToS( nMaxPerIp ) + ")" )
         HIX_ResponseRaw( oIO, hb_jsonEncode( { "error" => "stream capacity exceeded" } ), "json", 503, .F. )
         oIO:Close()
         HIX_MetricDec( HIXM_ACTIVE_OTROS )
         HIX_RestConnRelease( cReleaseIP )
         RETURN NIL
      ENDIF
      cReleaseIP := cRealIP
   ENDIF

   DO CASE

      CASE cTipo == HIX_CONN_SSE
         _HixWorkerSSE( oReq )
      CASE cTipo == HIX_CONN_LONGPOLL
         _HixWorkerLongPoll( oReq )
      OTHERWISE
         HIX_ResponseRaw( oIO, hb_jsonEncode( { "error" => _( 'ERR_BAD_REQUEST' ) } ), "json", 400, .F. )

   ENDCASE

   oIO:Close()
   HIX_MetricDec( HIXM_ACTIVE_OTROS )
   HIX_RestConnRelease( cReleaseIP )

RETURN NIL


// ============================================================
// [2a pasada A-10] API publica de reserva/release — misma
// forma que HIX_WsConnReserve/Release para que el patron sea
// trivial de reusar fuera del worker (p.ej. tests).
// nMaxTotal / nMaxPerIp: 0 = sin limite.
// ============================================================
FUNCTION HIX_RestConnReserve( cIP, nMaxTotal, nMaxPerIp )

   LOCAL lOk := .F.
   LOCAL nIp

   _RestLimitsInit()
   hb_mutexLock( s_oRestConnMtx )

   nIp := iif( hb_HHasKey( s_hRestPerIp, cIP ), s_hRestPerIp[ cIP ], 0 )

   IF ( nMaxTotal <= 0 .OR. s_nRestActive < nMaxTotal ) .AND. ;
      ( nMaxPerIp <= 0 .OR. nIp < nMaxPerIp )

      s_nRestActive += 1
      // [Instinct v2.7.5 encargo #1] Solo contabilizar per-IP cuando
      // el caller realmente lo está limitando. En mode proxied, el
      // worker llama con nMaxPerIp=0 y luego hace UpgradePerIp sobre
      // la real-IP: si bumpeáramos aquí la IP del socket (= proxy),
      // ese contador nunca se decrementaría (Release usa cRealIP tras
      // upgrade) y cada request proxied filtraría +1 sobre el proxy.
      IF nMaxPerIp > 0
         s_hRestPerIp[ cIP ] := nIp + 1
      ENDIF
      lOk := .T.

   ENDIF

   hb_mutexUnlock( s_oRestConnMtx )

RETURN lOk


// [Instinct I-02] Promueve el per-IP a la real-IP tras parse de XFF.
// Devuelve .F. si cRealIP ya alcanzó nMaxPerIp — el caller debe
// hacer Release del slot total + 503. Si cabe, incrementa per-IP
// atómicamente (no toca contador total ni per-IP del socket, que
// se reservó con per-IP=0 en proxied mode).
FUNCTION HIX_RestConnUpgradePerIp( cRealIP, nMaxPerIp )

   LOCAL lOk := .F.
   LOCAL nIp

   _RestLimitsInit()
   hb_mutexLock( s_oRestConnMtx )

   nIp := iif( hb_HHasKey( s_hRestPerIp, cRealIP ), s_hRestPerIp[ cRealIP ], 0 )

   IF nMaxPerIp <= 0 .OR. nIp < nMaxPerIp
      s_hRestPerIp[ cRealIP ] := nIp + 1
      lOk := .T.
   ENDIF

   hb_mutexUnlock( s_oRestConnMtx )

RETURN lOk


FUNCTION HIX_RestConnRelease( cIP )

   LOCAL nIp

   _RestLimitsInit()
   hb_mutexLock( s_oRestConnMtx )

   IF s_nRestActive > 0
      s_nRestActive -= 1
   ENDIF

   IF hb_HHasKey( s_hRestPerIp, cIP )
      nIp := s_hRestPerIp[ cIP ] - 1
      IF nIp <= 0
         hb_HDel( s_hRestPerIp, cIP )
      ELSE
         s_hRestPerIp[ cIP ] := nIp
      ENDIF
   ENDIF

   hb_mutexUnlock( s_oRestConnMtx )

RETURN NIL


FUNCTION HIX_RestConnActive()
   LOCAL n
   _RestLimitsInit()
   hb_mutexLock( s_oRestConnMtx )
   n := s_nRestActive
   hb_mutexUnlock( s_oRestConnMtx )
RETURN n


FUNCTION HIX_RestConnActiveForIp( cIP )
   LOCAL n
   _RestLimitsInit()
   hb_mutexLock( s_oRestConnMtx )
   n := iif( hb_HHasKey( s_hRestPerIp, cIP ), s_hRestPerIp[ cIP ], 0 )
   hb_mutexUnlock( s_oRestConnMtx )
RETURN n


// Helper para tests: resetea el contador global y el hash. No se
// expone como API publica — solo uso de tests que necesitan un
// estado limpio tras ejercitar el limite.
FUNCTION HIX_RestConnResetForTest()
   _RestLimitsInit()
   hb_mutexLock( s_oRestConnMtx )
   s_nRestActive := 0
   s_hRestPerIp  := { => }
   hb_mutexUnlock( s_oRestConnMtx )
RETURN NIL

// ============================================================
STATIC FUNCTION _HixWorkerSSE( oReq )

   LOCAL cResp, tLast, cChannel, cLastIdHdr, nLastId, oConn, nTick
   LOCAL lActive := .T.

   cChannel   := oReq:QueryParam( "channel" )

   IF Empty( cChannel ) ; cChannel := "default" ; ENDIF

   // [E2] hook de autorizacion por canal. Si la app registra un callback
   // vía HIX_SseChannelAuthSet, se evalua antes del 200 — asi un canal
   // privado puede responder 403 sin abrir el stream.
   IF ! HIX_SseChannelAuthCheck( oReq, cChannel )

      HIX_ResponseRaw( oReq:oIO, '{"error":"forbidden channel","channel":' + hb_jsonEncode( cChannel ) + '}', "json", 403, .F. )
      lw( "SSE_FORBIDDEN: ip=" + HIX_LogSanitize( oReq:cIP, 64 ) + ;
          " channel=" + HIX_LogSanitize( cChannel, 128 ) )
      RETURN NIL

   ENDIF

   cLastIdHdr := oReq:Header( "last-event-id" )
   nLastId    := iif( Empty( cLastIdHdr ), 0, Val( cLastIdHdr ) )

   // [E13] intentar registrar ANTES del 200 — si el cap esta lleno,
   // responder 503 limpio sin abrir el stream.
   oConn := _HixSseRegister( oReq:oIO, cChannel, nLastId )

   IF oConn == NIL

      HIX_ResponseRaw( oReq:oIO, '{"error":"capacity exceeded","channel":' + hb_jsonEncode( cChannel ) + '}', "json", 503, .F. )
      lw( "SSE_CAP_REJECT: ip=" + HIX_LogSanitize( oReq:cIP, 64 ) + ;
          " channel=" + HIX_LogSanitize( cChannel, 128 ) )
      RETURN NIL

   ENDIF

   cResp := "HTTP/1.1 200 OK"                + Chr( 13 ) + Chr( 10 ) + ;
      "Content-Type: text/event-stream" + Chr( 13 ) + Chr( 10 ) + ;
      "Cache-Control: no-cache"         + Chr( 13 ) + Chr( 10 ) + ;
      "Connection: keep-alive"          + Chr( 13 ) + Chr( 10 ) + ;
      "X-Accel-Buffering: no"           + Chr( 13 ) + Chr( 10 ) + ;
      Chr( 13 ) + Chr( 10 )

   IF ! oReq:oIO:Write( cResp )

      _HixSseUnregister( oConn )
      RETURN NIL

   ENDIF

   l( _( "SSE_OPENED", oReq:cIP, cChannel ) )

   nTick := 0
   tLast := hb_DateTime()

   DO WHILE lActive .AND. oConn:lActive .AND. HIX_ServerIsRunning()

      hb_idleSleep( 1 )
      nTick++

      IF nTick < 15 ; LOOP ; ENDIF

      nTick := 0

      hb_mutexLock( oConn:oMutex )
      IF oConn:lActive
         IF ! oReq:oIO:Write( ": keep-alive" + Chr( 10 ) + Chr( 10 ) )
            oConn:lActive := .F.
            lActive       := .F.
         ENDIF
      ELSE
         lActive := .F.
      ENDIF
      hb_mutexUnlock( oConn:oMutex )

      IF ( hb_DateTime() - tLast ) * 86400 > 3600

         lActive := .F.

      ENDIF

   ENDDO

   _HixSseUnregister( oConn )
   l( _( "SSE_CLOSED", oReq:cIP ) )

RETURN NIL

// ============================================================
STATIC FUNCTION _HixWorkerLongPoll( oReq )

   LOCAL cChannel, nTimeout, aResult, cTimeoutHdr

   // Canal: query param > header > "default"
   cChannel := oReq:QueryParam( "channel" )

   IF Empty( cChannel )

      cChannel := oReq:Header( "x-hix-channel" )

   ENDIF

   IF Empty( cChannel )

      cChannel := "default"

   ENDIF

   // [E5] hook de autorizacion por canal. Si la app registra un callback
   // via HIX_LpChannelAuthSet, se evalua antes de suscribir — asi un canal
   // privado puede responder 403 sin ocupar un slot del bus.
   IF ! HIX_LpChannelAuthCheck( oReq, cChannel )

      oReq:Respond( '{"error":"forbidden channel","channel":' + hb_jsonEncode( cChannel ) + '}', 403, "json" )
      lw( "LONGPOLL_FORBIDDEN: ip=" + HIX_LogSanitize( oReq:cIP, 64 ) + ;
          " channel=" + HIX_LogSanitize( cChannel, 128 ) )
      RETURN NIL

   ENDIF

   // Timeout: header X-Hix-Timeout (segundos) > default del bus
   cTimeoutHdr := oReq:Header( "x-hix-timeout" )
   nTimeout    := iif( Empty( cTimeoutHdr ), 0, Val( cTimeoutHdr ) )

   ld( "LongPoll wait channel=" + HIX_LogSanitize( cChannel, 128 ) + ;
       " ip=" + HIX_LogSanitize( oReq:cIP, 64 ) )

   aResult := _HixLpWait( cChannel, nTimeout )

   // [E13] overcap: respond 503 limpio sin ocupar slot
   IF Len( aResult ) >= 3 .AND. aResult[ 3 ] == "overcap"

      oReq:Respond( '{"error":"capacity exceeded","channel":' + hb_jsonEncode( cChannel ) + '}', 503, "json" )
      lw( "LONGPOLL_CAP_REJECT: ip=" + HIX_LogSanitize( oReq:cIP, 64 ) + ;
          " channel=" + HIX_LogSanitize( cChannel, 128 ) )
      RETURN NIL

   ENDIF

   IF aResult[ 1 ] .AND. aResult[ 2 ] != NIL

      oReq:Respond( '{"data":' + aResult[ 2 ] + '}', 200, "json" )
   ELSE
      oReq:Respond( '{"timeout":true}', 200, "json" )

   ENDIF

RETURN NIL
