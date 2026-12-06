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

FUNCTION HIX_WorkerRest( aJob )

   LOCAL oIO   := aJob[ 1 ]
   LOCAL cIP   := aJob[ 2 ]
   LOCAL cTipo := aJob[ 3 ]
   LOCAL oReq

   HIX_Metric( HIXM_ACTIVE_OTROS )

   oReq := THixRequest():New( oIO, cIP, HIX_IsProxied() )

   IF ! oReq:Read()

      IF oReq:nReadError == HIX_REQ_ERR_BADREQ

         HIX_ResponseRaw( oIO, hb_jsonEncode( { "error" => _( 'ERR_BAD_REQUEST' ) } ), "json", 400, .F. )

      ENDIF

      oIO:Close()
      HIX_MetricDec( HIXM_ACTIVE_OTROS )
      RETURN NIL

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
