/*-----------------------------------------------------------
  File ......: hix_sse.prg
  Author.....: Carles Aubia Floresvi (Charly 9000)
  Created....: 2026-05-01
  Description: Pub/sub bus for Server-Sent Events — HIX_SseBroadcast /
               HIX_SseCount.
  License....: This Source Code Form is subject to the terms of the
               Mozilla Public License, v. 2.0. (https://mozilla.org/MPL/2.0/).
               Copyright (c) 2026 Carles Aubia Floresví - HIX Server Project
 -----------------------------------------------------------*/
#DEFINE HIX_LOG_MODULE HIX_MOD_WORKER_OTROS
#INCLUDE "hix_logger.ch"

STATIC s_hSseMutex := NIL
STATIC s_hSseBus   := NIL   // hash: cChannel -> array de THixSseConn
STATIC s_bSseChannelAuth := NIL   // [E2] opcional: {|oReq,cCh| .T./.F. }
STATIC s_nSseMaxChannels     := 1024   // [E13] tope de canales simultaneos
STATIC s_nSseMaxSubsPerCh    := 1024   // [E13] tope de subs por canal

// INIT PROCEDURE — inicializa mutex y bus antes de cualquier worker (B1.R5).
INIT PROCEDURE _HixSseGlobalInit()
   s_hSseMutex := hb_mutexCreate()
   s_hSseBus   := hb_Hash()
RETURN

// ------------------------------------------------------------
// [E2] HIX_SseChannelAuthSet / HIX_SseChannelAuthCheck
// Registra un callback opcional {|oReq, cChannel| .T./.F.} que
// decide si una suscripcion SSE a `cChannel` esta autorizada. Si
// no hay callback (default), cualquier cliente puede suscribirse —
// backward compat. El callback se evalua antes de escribir el
// `HTTP/1.1 200` de SSE, asi que el worker puede responder 403
// limpiamente.
// ------------------------------------------------------------
FUNCTION HIX_SseChannelAuthSet( bCallback )
   s_bSseChannelAuth := bCallback
RETURN NIL

FUNCTION HIX_SseChannelAuthCheck( oReq, cChannel )
   IF s_bSseChannelAuth == NIL
      lw( "SSE: no channel auth callback — denying " + hb_CStr( cChannel ) )
      RETURN .F.
   ENDIF
RETURN Eval( s_bSseChannelAuth, oReq, cChannel )

CLASS THixSseConn

   DATA oIO
   DATA cChannel
   DATA nLastId  INIT 0
   DATA lActive  INIT .T.
   DATA oMutex   INIT NIL   // B1.R4: lock por conexión (broadcast vs keepalive)

ENDCLASS

// ------------------------------------------------------------
FUNCTION HIX_SseSetup()

   _HixSseInit()

RETURN NIL

// ------------------------------------------------------------
// HIX_SseBroadcast — emite un frame SSE a todos los clientes activos del canal
// Retorna numero de clientes notificados
// ------------------------------------------------------------
FUNCTION HIX_SseBroadcast( cChannel, cData, cEvent, nId )

   LOCAL aList, i, oConn, cFrame, nNotified

   hb_default( @cEvent, "" )
   hb_default( @nId, 0 )
   _HixSseInit()

   // [E12] snapshot bajo bus mutex, filtrado a conns activas. El bus
   // mutex queda libre mientras el loop hace las writes (que pueden
   // bloquear segundos en clientes lentos). HIX_SseCount y otras
   // lecturas del bus no esperan a la broadcast.
   aList := HIX_SseBroadcastSnapshot( cChannel )

   cFrame := HIX_SseFormatFrame( cData, cEvent, nId )

   nNotified := 0

   FOR i := 1 TO Len( aList )

      oConn := aList[ i ]

      hb_mutexLock( oConn:oMutex )

      IF oConn:lActive

         IF oConn:oIO:Write( cFrame )

            IF nId > 0

               oConn:nLastId := nId

            ENDIF

            nNotified++
         ELSE
            oConn:lActive := .F.

         ENDIF

      ENDIF

      hb_mutexUnlock( oConn:oMutex )

   NEXT

   // [E16] cChannel llega del cliente via URL path/query; sanitizar
   // para evitar log-forging con CR/LF inyectado.
   ld( "SseBroadcast channel=" + HIX_LogSanitize( cChannel, 128 ) + ;
       " notified=" + hb_NToS( nNotified ) )

RETURN nNotified

// ------------------------------------------------------------
// [E12] HIX_SseBroadcastSnapshot — devuelve un AClone del array de
// conns del canal filtrado a `lActive == .T.`. Llamado bajo lock del
// bus; el caller trabaja sobre la copia sin bloquear a lectores.
// Pura (lee bus bajo lock, no muta). Expuesta para test regression.
// ------------------------------------------------------------
FUNCTION HIX_SseBroadcastSnapshot( cChannel )

   LOCAL aOut := {}
   LOCAL aList, i

   _HixSseInit()
   hb_mutexLock( s_hSseMutex )

   IF hb_hHasKey( s_hSseBus, cChannel )

      aList := s_hSseBus[ cChannel ]
      FOR i := 1 TO Len( aList )

         IF aList[ i ]:lActive

            AAdd( aOut, aList[ i ] )

         ENDIF

      NEXT

   ENDIF

   hb_mutexUnlock( s_hSseMutex )

RETURN aOut

// ------------------------------------------------------------
// HIX_SseCount — numero de conexiones activas en el canal
// ------------------------------------------------------------
FUNCTION HIX_SseCount( cChannel )

   LOCAL nCount, aList, i

   nCount := 0
   _HixSseInit()
   hb_mutexLock( s_hSseMutex )

   IF hb_hHasKey( s_hSseBus, cChannel )

      aList := s_hSseBus[ cChannel ]

      FOR i := 1 TO Len( aList )

         IF aList[ i ]:lActive

            nCount++

         ENDIF

      NEXT

   ENDIF

   hb_mutexUnlock( s_hSseMutex )

RETURN nCount

// ============================================================
// Funciones internas
// ============================================================

FUNCTION _HixSseRegister( oIO, cChannel, nLastId )

   LOCAL oConn
   LOCAL lFull := .F.

   _HixSseInit()
   hb_default( @nLastId, 0 )
   oConn          := THixSseConn():New()
   oConn:oIO      := oIO
   oConn:cChannel := cChannel
   oConn:nLastId  := nLastId
   oConn:oMutex   := hb_mutexCreate()
   hb_mutexLock( s_hSseMutex )

   // [E13] enforce caps bajo el bus lock (atomic check-and-insert)
   IF ! hb_hHasKey( s_hSseBus, cChannel )

      IF s_nSseMaxChannels > 0 .AND. Len( s_hSseBus ) >= s_nSseMaxChannels

         lFull := .T.
      ELSE
         s_hSseBus[ cChannel ] := {}

      ENDIF

   ENDIF

   IF ! lFull

      IF s_nSseMaxSubsPerCh > 0 .AND. Len( s_hSseBus[ cChannel ] ) >= s_nSseMaxSubsPerCh

         lFull := .T.
         // Si creamos el canal pero no podemos añadir subs, GC
         IF Len( s_hSseBus[ cChannel ] ) == 0

            hb_hDel( s_hSseBus, cChannel )

         ENDIF

      ELSE
         AAdd( s_hSseBus[ cChannel ], oConn )

      ENDIF

   ENDIF

   hb_mutexUnlock( s_hSseMutex )

   IF lFull

      lw( "SSE_CAP_EXCEEDED: channel=" + HIX_LogSanitize( cChannel, 128 ) + ;
          " channels=" + hb_NToS( Len( s_hSseBus ) ) + ;
          " maxCh=" + hb_NToS( s_nSseMaxChannels ) + ;
          " maxSubs=" + hb_NToS( s_nSseMaxSubsPerCh ) )
      RETURN NIL

   ENDIF

RETURN oConn

FUNCTION _HixSseUnregister( oConn )

   LOCAL aList, i

   _HixSseInit()
   hb_mutexLock( s_hSseMutex )

   IF hb_hHasKey( s_hSseBus, oConn:cChannel )

      aList := s_hSseBus[ oConn:cChannel ]

      FOR i := 1 TO Len( aList )

         IF aList[ i ] == oConn

            ADel( aList, i )
            ASize( aList, Len( aList ) - 1 )
            EXIT

         ENDIF

      NEXT

      // [E13] GC del canal si queda vacio — evita leak de claves si
      // un atacante abre/cierra muchos canales unicos.
      IF Len( s_hSseBus[ oConn:cChannel ] ) == 0

         hb_hDel( s_hSseBus, oConn:cChannel )

      ENDIF

   ENDIF

   hb_mutexUnlock( s_hSseMutex )

RETURN NIL

// ------------------------------------------------------------
// [E13] Caps configurables (0 desactiva el cap). Defaults: 1024/1024.
// ------------------------------------------------------------
FUNCTION HIX_SseMaxChannelsSet( nMax )
   IF ValType( nMax ) == "N" ; s_nSseMaxChannels := nMax ; ENDIF
RETURN NIL

FUNCTION HIX_SseMaxChannelsGet()
RETURN s_nSseMaxChannels

FUNCTION HIX_SseMaxSubsPerChannelSet( nMax )
   IF ValType( nMax ) == "N" ; s_nSseMaxSubsPerCh := nMax ; ENDIF
RETURN NIL

FUNCTION HIX_SseMaxSubsPerChannelGet()
RETURN s_nSseMaxSubsPerCh

// ------------------------------------------------------------
// [E13] HIX_SseChannelsActive — numero de canales con al menos una
// suscripcion activa. Diagnostico / tests.
// ------------------------------------------------------------
FUNCTION HIX_SseChannelsActive()

   LOCAL nCount

   _HixSseInit()
   hb_mutexLock( s_hSseMutex )
   nCount := Len( s_hSseBus )
   hb_mutexUnlock( s_hSseMutex )

RETURN nCount

STATIC FUNCTION _HixSseInit()
   // No-op: INIT PROCEDURE _HixSseGlobalInit ya garantiza la inicialización (B1.R5)
RETURN NIL

// ------------------------------------------------------------
// [E3] HIX_SseFormatFrame — serializa un frame SSE respetando el spec:
//   - una linea `data:` por cada line break de cData (\r\n, \r o \n)
//   - event/id: los caracteres \r y \n se filtran (no admitidos por spec)
//   - cierra con doble \n
// Pura: sin efectos. Expuesta para test regression.
// ------------------------------------------------------------
FUNCTION HIX_SseFormatFrame( cData, cEvent, nId )

   LOCAL cFrame := ""
   LOCAL cNorm, aLines, i

   hb_default( @cData, "" )
   hb_default( @cEvent, "" )
   hb_default( @nId, 0 )

   IF nId > 0

      cFrame += "id: " + hb_NToS( nId ) + Chr( 10 )

   ENDIF

   IF ! Empty( cEvent )

      cFrame += "event: " + _HixSseStripCrLf( cEvent ) + Chr( 10 )

   ENDIF

   // Normalizar line endings: CRLF -> LF, CR -> LF.
   cNorm  := StrTran( cData, Chr( 13 ) + Chr( 10 ), Chr( 10 ) )
   cNorm  := StrTran( cNorm, Chr( 13 ), Chr( 10 ) )
   aLines := hb_ATokens( cNorm, Chr( 10 ) )

   IF Empty( aLines )

      cFrame += "data: " + Chr( 10 )
   ELSE
      FOR i := 1 TO Len( aLines )

         cFrame += "data: " + aLines[ i ] + Chr( 10 )

      NEXT

   ENDIF

   cFrame += Chr( 10 )

RETURN cFrame

// Filtra CR (\r) y LF (\n) de un string — para id/event donde el spec
// no admite line breaks.
STATIC FUNCTION _HixSseStripCrLf( cStr )
   LOCAL cOut := StrTran( cStr, Chr( 13 ), "" )
RETURN StrTran( cOut, Chr( 10 ), "" )
