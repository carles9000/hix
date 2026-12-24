/*-----------------------------------------------------------
  File ......: hix_longpoll.prg
  Author.....: Carles Aubia Floresvi (Charly 9000)
  Created....: 2026-05-01
  Description: Pub/sub bus for Long Polling — HIX_LongPollPush /
               HIX_LongPollWait.
  License....: This Source Code Form is subject to the terms of the
               Mozilla Public License, v. 2.0. (https://mozilla.org/MPL/2.0/).
               Copyright (c) 2026 Carles Aubia Floresví - HIX Server Project
 -----------------------------------------------------------*/

#DEFINE HIX_LOG_MODULE HIX_MOD_WORKER_OTROS
#INCLUDE "hix_logger.ch"

STATIC s_nDefaultTimeout := 30
STATIC s_nMaxTimeout     := 120   // [E4] tope duro por servidor
STATIC s_hBusMutex       := NIL
STATIC s_hBus            := NIL   // hash: cChannel -> array de hMx
STATIC s_bLpChannelAuth  := NIL   // [E5] hook opcional {|oReq,cChannel| xbool}
STATIC s_nLpMaxChannels      := 1024   // [E13] tope de canales simultaneos
STATIC s_nLpMaxWaitersPerCh  := 1024   // [E13] tope de waiters por canal

// INIT PROCEDURE — inicializa mutex y bus antes de cualquier worker (B1.R5).
INIT PROCEDURE _HixLpGlobalInit()
   s_hBusMutex := hb_mutexCreate()
   s_hBus      := hb_Hash()
RETURN

// ------------------------------------------------------------
FUNCTION HIX_LongPollSetup( nTimeoutSec )

   hb_default( @nTimeoutSec, 30 )
   s_nDefaultTimeout := nTimeoutSec
   _HixLpInit()

RETURN NIL

// ------------------------------------------------------------
// HIX_LongPollPush — publica xData a todos los waiters de cChannel
// xData: string JSON ya formateado, o valor que se serializa
// Retorna numero de clientes notificados
// ------------------------------------------------------------
FUNCTION HIX_LongPollPush( cChannel, xData )

   LOCAL aMxList, i, nCount, cJson

   _HixLpInit()

   // [E14] serializar siempre a JSON valido. Si el caller pasa un string,
   // verificar que es JSON parseable; si no, re-encodearlo como string
   // JSON para que el response del worker nunca emita `{"data":foo}` roto.
   cJson := HIX_LpSerialize( xData )

   // Copiar lista de mutexes con el bus bloqueado (evita deadlock)
   hb_mutexLock( s_hBusMutex )

   IF hb_hHasKey( s_hBus, cChannel )

      aMxList := AClone( s_hBus[ cChannel ] )
   ELSE
      aMxList := {}

   ENDIF

   hb_mutexUnlock( s_hBusMutex )

   nCount := 0

   FOR i := 1 TO Len( aMxList )

      // [E14] solo contar si el waiter sigue en la lista viva. Entre el
      // AClone y este punto el waiter puede haber timeoutado y eliminado
      // su mutex del bus — notificar a ese mutex huerfano enqueuea a nadie.
      IF ! _HixLpStillLive( cChannel, aMxList[ i ] ) ; LOOP ; ENDIF

      hb_mutexLock( aMxList[ i ] )
      hb_mutexNotify( aMxList[ i ], cJson )
      hb_mutexUnlock( aMxList[ i ] )
      nCount++

   NEXT

   // [E16] sanitizar canal attacker-controlled para evitar log-forging
   ld( "LongPollPush channel=" + HIX_LogSanitize( cChannel, 128 ) + ;
       " notified=" + hb_NToS( nCount ) )

RETURN nCount

// ------------------------------------------------------------
// [E14] HIX_LpSerialize — garantiza JSON valido para el bus.
//   - string JSON valido           -> literal
//   - string no-JSON               -> hb_jsonEncode(string) (queda "...")
//   - resto (hash/array/num/bool)  -> hb_jsonEncode(xData)
//   - NIL                          -> "null"
// Pura: sin efectos. Expuesta para test regression.
// ------------------------------------------------------------
FUNCTION HIX_LpSerialize( xData )

   LOCAL xTmp

   IF xData == NIL ; RETURN "null" ; ENDIF

   IF ValType( xData ) == "C"

      IF hb_jsonDecode( xData, @xTmp ) > 0

         RETURN xData

      ENDIF

   ENDIF

RETURN hb_jsonEncode( xData )

// _HixLpStillLive — confirma que hMx sigue en s_hBus[cChannel] (bajo lock).
STATIC FUNCTION _HixLpStillLive( cChannel, hMx )

   LOCAL lFound := .F.
   LOCAL aList, i

   hb_mutexLock( s_hBusMutex )

   IF hb_hHasKey( s_hBus, cChannel )

      aList := s_hBus[ cChannel ]
      FOR i := 1 TO Len( aList )

         IF aList[ i ] == hMx

            lFound := .T.
            EXIT

         ENDIF

      NEXT

   ENDIF

   hb_mutexUnlock( s_hBusMutex )

RETURN lFound

// ------------------------------------------------------------
FUNCTION HIX_LongPollCount( cChannel )

   LOCAL nCount := 0

   _HixLpInit()
   hb_mutexLock( s_hBusMutex )

   IF hb_hHasKey( s_hBus, cChannel )

      nCount := Len( s_hBus[ cChannel ] )

   ENDIF

   hb_mutexUnlock( s_hBusMutex )

RETURN nCount

// ------------------------------------------------------------
// [E4] HIX_LongPollMaxSet / Get — tope maximo (segundos) para el
// timeout de espera. Un cliente que pida mas via header X-Hix-Timeout
// queda recortado por `HIX_LpTimeoutClamp`. Default: 120s.
// Pasar nSec <= 0 desactiva el clamp (no recomendado).
// ------------------------------------------------------------
FUNCTION HIX_LongPollMaxSet( nSec )

   IF ValType( nSec ) == "N"

      s_nMaxTimeout := nSec

   ENDIF

RETURN NIL

FUNCTION HIX_LongPollMaxGet()
RETURN s_nMaxTimeout

// ------------------------------------------------------------
// [E4] HIX_LpTimeoutClamp — devuelve nReq saturado al rango
// (0, s_nMaxTimeout]. Si nReq es NIL/no numerico/<=0, devuelve el
// default s_nDefaultTimeout (tambien clamped). Pura: sin efectos.
// ------------------------------------------------------------
FUNCTION HIX_LpTimeoutClamp( nReq )

   LOCAL nMax := s_nMaxTimeout
   LOCAL nEff

   IF ValType( nReq ) != "N" .OR. nReq <= 0

      nEff := s_nDefaultTimeout
   ELSE
      nEff := nReq

   ENDIF

   IF nMax > 0 .AND. nEff > nMax

      nEff := nMax

   ENDIF

RETURN nEff

// ------------------------------------------------------------
// [E5] HIX_LpChannelAuthSet — registra callback {|oReq, cChannel| xbool}
// que el worker LongPoll evalua antes de suscribir. Pasar NIL desregistra.
// ------------------------------------------------------------
FUNCTION HIX_LpChannelAuthSet( bCallback )

   s_bLpChannelAuth := bCallback

RETURN NIL

// ------------------------------------------------------------
// [E5] HIX_LpChannelAuthCheck — evalua el callback registrado. Sin callback
// retorna .T. (backward compat).
// ------------------------------------------------------------
FUNCTION HIX_LpChannelAuthCheck( oReq, cChannel )

   IF s_bLpChannelAuth == NIL

      lw( "LongPoll: no channel auth callback — denying " + hb_CStr( cChannel ) )
      RETURN .F.

   ENDIF

RETURN Eval( s_bLpChannelAuth, oReq, cChannel )

// ============================================================
// Funciones internas
// ============================================================

// ------------------------------------------------------------
// _HixLpWait — bloquea hasta datos o timeout
// Retorna { lGotData, cJsonData }
// El valor llega via hb_mutexSubscribe(@xVal) — sin array compartida
// ------------------------------------------------------------
FUNCTION _HixLpWait( cChannel, nTimeoutSec )

   LOCAL hMx := hb_mutexCreate()
   LOCAL lGot, xData
   LOCAL lFull := .F.

   _HixLpInit()
   hb_default( @nTimeoutSec, s_nDefaultTimeout )

   // [E4] clamp al tope servidor — evita que un cliente pida 86400s
   // y ocupe un slot del bus toda la jornada.
   nTimeoutSec := HIX_LpTimeoutClamp( nTimeoutSec )

   hb_mutexLock( s_hBusMutex )

   // [E13] enforce caps bajo el bus lock (atomic check-and-insert)
   IF ! hb_hHasKey( s_hBus, cChannel )

      IF s_nLpMaxChannels > 0 .AND. Len( s_hBus ) >= s_nLpMaxChannels

         lFull := .T.
      ELSE
         s_hBus[ cChannel ] := {}

      ENDIF

   ENDIF

   IF ! lFull

      IF s_nLpMaxWaitersPerCh > 0 .AND. Len( s_hBus[ cChannel ] ) >= s_nLpMaxWaitersPerCh

         lFull := .T.
         IF Len( s_hBus[ cChannel ] ) == 0

            hb_hDel( s_hBus, cChannel )

         ENDIF

      ELSE
         AAdd( s_hBus[ cChannel ], hMx )

      ENDIF

   ENDIF

   hb_mutexUnlock( s_hBusMutex )

   IF lFull

      lw( "LONGPOLL_CAP_EXCEEDED: channel=" + HIX_LogSanitize( cChannel, 128 ) )
      RETURN { .F., NIL, "overcap" }

   ENDIF

   hb_mutexLock( hMx )
   // [A2.12] pasar por HIX_TimeoutSec — floor de 1ms evita subscribe
   // bloqueante si el caller manda 0 segundos.
   lGot := hb_mutexSubscribe( hMx, HIX_TimeoutSec( nTimeoutSec * 1000 ), @xData )
   hb_mutexUnlock( hMx )

   hb_mutexLock( s_hBusMutex )
   _HixLpRemove( cChannel, hMx )
   hb_mutexUnlock( s_hBusMutex )

RETURN { lGot, xData }

// ------------------------------------------------------------
STATIC FUNCTION _HixLpInit()
   // No-op: INIT PROCEDURE _HixLpGlobalInit ya garantiza la inicialización (B1.R5)
RETURN NIL

// Eliminar hMx del array del canal (llamar con s_hBusMutex bloqueado)
STATIC FUNCTION _HixLpRemove( cChannel, hMx )

   LOCAL aList, i

   IF ! hb_hHasKey( s_hBus, cChannel ) ; RETURN NIL ; ENDIF

   aList := s_hBus[ cChannel ]

   FOR i := 1 TO Len( aList )

      IF aList[ i ] == hMx

         ADel( aList, i )
         ASize( aList, Len( aList ) - 1 )
         EXIT

      ENDIF

   NEXT

   // [E13] GC del canal si queda vacio — evita leak de claves si un
   // atacante alterna `channel=X_$(rand)` con 1M peticiones.
   IF Len( s_hBus[ cChannel ] ) == 0

      hb_hDel( s_hBus, cChannel )

   ENDIF

RETURN NIL

// ------------------------------------------------------------
// [E13] Caps configurables (0 desactiva el cap). Defaults: 1024/1024.
// ------------------------------------------------------------
FUNCTION HIX_LpMaxChannelsSet( nMax )
   IF ValType( nMax ) == "N" ; s_nLpMaxChannels := nMax ; ENDIF
RETURN NIL

FUNCTION HIX_LpMaxChannelsGet()
RETURN s_nLpMaxChannels

FUNCTION HIX_LpMaxWaitersPerChannelSet( nMax )
   IF ValType( nMax ) == "N" ; s_nLpMaxWaitersPerCh := nMax ; ENDIF
RETURN NIL

FUNCTION HIX_LpMaxWaitersPerChannelGet()
RETURN s_nLpMaxWaitersPerCh

// ------------------------------------------------------------
// [E13] HIX_LpChannelsActive — numero de canales con al menos un
// waiter activo. Diagnostico / tests.
// ------------------------------------------------------------
FUNCTION HIX_LpChannelsActive()

   LOCAL nCount

   _HixLpInit()
   hb_mutexLock( s_hBusMutex )
   nCount := Len( s_hBus )
   hb_mutexUnlock( s_hBusMutex )

RETURN nCount
