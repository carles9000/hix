/*-----------------------------------------------------------
  File ......: hix_io.prg
  Author.....: Carles Aubia Floresvi (Charly 9000)
  Created....: 2026-04-23
  Description: THixIO — per-connection read/write channel with optional
               SSL support.
  License....: This Source Code Form is subject to the terms of the
               Mozilla Public License, v. 2.0. (https://mozilla.org/MPL/2.0/).
               Copyright (c) 2026 Carles Aubia Floresví - HIX Server Project
 -----------------------------------------------------------*/

#DEFINE HIX_LOG_MODULE HIX_MOD_IO
#INCLUDE "hix_logger.ch"
#INCLUDE "hbssl.ch"

// ============================================================
// THixSocket — contexto SSL a nivel servidor
// ============================================================
CLASS THixSocket

   DATA lUseSSL    INIT .F.
   DATA cCertFile  INIT ""
   DATA cKeyFile   INIT ""
   DATA hSSLCtx    INIT NIL
   // [Instinct 2.6.4 #3] .F. only when SSL requested but CTX init failed.
   // Start() reads this to refuse bind when TLS is configured but unusable.
   DATA lReady     INIT .T.

   METHOD New()
   METHOD CreateIO( hSocket )

ENDCLASS

METHOD New() CLASS THixSocket

   LOCAL hSrv    := HIX_GetConfig( "server" )
   LOCAL cCerts  := hb_DirSepAdd( UConfig( "paths", "certs", "certs" ) )

   ::lUseSSL   := hSrv[ "ssl" ]
   ::cCertFile := cCerts + hSrv[ "cert_public" ]
   ::cKeyFile  := cCerts + hSrv[ "cert_private" ]

   IF ::lUseSSL

      ::hSSLCtx := _HixSSLCtxInit( ::cCertFile, ::cKeyFile )
      ::lReady  := ( ::hSSLCtx != NIL )

   ENDIF

RETURN Self

METHOD CreateIO( hSocket ) CLASS THixSocket

   LOCAL oIO := THixIO():New( hSocket )

   oIO:lUseSSL := ::lUseSSL

   IF ::lUseSSL .AND. ::hSSLCtx != NIL

      oIO:hSSLSession := _HixSSLAccept( ::hSSLCtx, hSocket )
      // [B1.W2] mutex per-conn: OpenSSL's SSL* NO es thread-safe. Un reader
      // WSS + un broadcaster escribiendo simultáneamente sobre el mismo SSL*
      // corrompen el estado y provocan crashes / errores TLS opacos.
      oIO:oSslMutex := hb_mutexCreate()

   ENDIF

RETURN oIO

// ============================================================
// THixIO — canal por conexión
// ============================================================
CLASS THixIO

   DATA hSocket
   DATA lUseSSL     INIT .F.
   DATA hSSLSession INIT NIL
   DATA lConnClosed INIT .F.
   // [B1.W2] mutex por conexión SSL — serializa Read/Write/Close sobre el SSL*
   DATA oSslMutex   INIT NIL
   // [D11] Buffer por-conexión para bytes leídos "de más" en un recv
   // anterior. ReadHeaders lee en chunks de 1024: cuando el cliente
   // envía request 1 (GET) pegado a request 2 (pipelining), el recv
   // devuelve ambos; sin este buffer, el inicio de request 2 se
   // perdía. También acumula el prefijo del body cuando headers y
   // primeros bytes del body llegan en el mismo recv.
   DATA cPending    INIT ""
   // [D14] Flag set by ReadHeaders cuando la acumulación supera
   // HIX_MAX_HEADER_SIZE sin encontrar CRLFCRLF. El caller
   // (THixRequest:Read) lo observa y promueve el NIL a
   // HIX_REQ_ERR_HEADERS_TOOLARGE para que el worker emita 431.
   DATA lHeadersOverflow INIT .F.

   METHOD New( hSocket )
   METHOD Read( nBytes, nTimeout )
   METHOD ReadHeaders( nTimeout )
   METHOD Drain( nBytes, nTimeout )
   METHOD Write( cData, nTimeout )
   METHOD WriteChunk( cData )
   METHOD WriteChunkEnd()
   METHOD PeerAlive()
   METHOD Close()

ENDCLASS

METHOD New( hSocket ) CLASS THixIO

   ::hSocket := hSocket

RETURN Self

// ------------------------------------------------------------
// Read — leer exactamente nBytes del socket o sesión SSL.
// TCP entrega el stream fragmentado: un solo recv() devuelve lo que haya
// en el buffer del kernel en ese instante, no bloquea hasta llenar nBytes.
// Bucle hasta acumular nBytes o hasta que el peer cierre / haya error /
// una espera parcial supere nTimeout (stall detector por-recv, mantiene
// la semántica original del syscall para llamadores existentes).
// ------------------------------------------------------------
METHOD Read( nBytes, nTimeout ) CLASS THixIO

   LOCAL cBuf   := ""
   LOCAL nGot   := 0
   LOCAL cChunk, nRead, lErr, nStartMs

   hb_default( @nTimeout, HIX_DEFAULT_READ_TIMEOUT )

   // [D11] Consumir primero lo pendiente del recv anterior. Si cubre
   // nBytes, retornamos sin tocar el socket. Si sobra, deja el resto
   // en el buffer para el siguiente Read/ReadHeaders.
   IF Len( ::cPending ) > 0
      IF Len( ::cPending ) >= nBytes
         cBuf       := Left( ::cPending, nBytes )
         ::cPending := SubStr( ::cPending, nBytes + 1 )
         RETURN cBuf
      ELSE
         cBuf       := ::cPending
         nGot       := Len( cBuf )
         ::cPending := ""
      ENDIF
   ENDIF

   // Slowloris guard (A1.22): absolute cap on total time reading nBytes.
   nStartMs := hb_MilliSeconds()

   DO WHILE nGot < nBytes

      IF hb_MilliSeconds() - nStartMs > HIX_BODY_DEADLINE_MS

         lw( "Read: body total deadline exceeded (A1.22)" )
         ::lConnClosed := .T.
         EXIT

      ENDIF

      IF ::lUseSSL .AND. ::hSSLSession != NIL

         lErr   := .F.
         // [B4] El mutex se adquiere dentro de _MySslRead solo durante
         // SSL_READ/SSL_GET_ERROR; el select-wait corre SIN lock. Esto
         // deja a los writers (p.ej. broadcaster WS) progresar en paralelo.
         BEGIN SEQUENCE WITH {| oE | Break( oE ) }
            cChunk := _HixSSLRead( ::hSSLSession, ::hSocket, nBytes - nGot, nTimeout, @lErr, ::oSslMutex )
         END SEQUENCE

         IF lErr
            ::lConnClosed := .T.
            EXIT
         ENDIF

         IF cChunk == NIL .OR. Len( cChunk ) == 0
            EXIT      // timeout sin bytes o peer cerró
         ENDIF

         cBuf += cChunk
         nGot += Len( cChunk )

      ELSE

         cChunk := Space( nBytes - nGot )
         nRead  := hb_socketRecv( ::hSocket, @cChunk, nBytes - nGot, 0, nTimeout )

         IF nRead < 0
            // A timeout with no bytes is not a closed connection — the peer
            // is simply idle. Only mark closed on a real socket error or on
            // a partial read that timed out (nGot>0 means a broken frame).
            IF hb_socketGetError() != HB_SOCKET_ERR_TIMEOUT .OR. nGot > 0
               ::lConnClosed := .T.
            ENDIF
            EXIT
         ELSEIF nRead == 0
            ::lConnClosed := .T.   // [B1.W4] FIN: peer cerró limpio
            EXIT
         ENDIF

         cBuf += Left( cChunk, nRead )
         nGot += nRead

      ENDIF

   ENDDO

RETURN iif( nGot == 0, NIL, cBuf )

// ------------------------------------------------------------
// Drain — leer y descartar nBytes en chunks pequeños (64 KB).
// Se usa cuando la request tiene un body que no vamos a procesar
// (payload_too_large, ruta rechazada por middleware, etc). Sin drenar,
// los bytes pendientes en el socket bloquean al proxy upstream
// (Cloudflare Tunnel, nginx) que sigue subiendo hacia un origen que
// ya respondió → deadlock del canal.
// Devuelve los bytes efectivamente drenados. Corta si el peer cierra
// o se supera nTimeout entre chunks.
// ------------------------------------------------------------
METHOD Drain( nBytes, nTimeout ) CLASS THixIO

   LOCAL nDrained := 0
   LOCAL cChunk, nChunk

   hb_default( @nTimeout, HIX_DEFAULT_READ_TIMEOUT )

   DO WHILE nDrained < nBytes

      nChunk := Min( 65536, nBytes - nDrained )
      cChunk := ::Read( nChunk, nTimeout )

      IF cChunk == NIL .OR. Len( cChunk ) == 0
         EXIT
      ENDIF

      nDrained += Len( cChunk )

      // Si Read devolvió menos del chunk pedido (timeout parcial), salimos
      // para no quedarnos bombeando si el peer se paró.
      IF Len( cChunk ) < nChunk
         EXIT
      ENDIF

   ENDDO

RETURN nDrained

// ------------------------------------------------------------
// ReadHeaders — leer hasta CRLFCRLF (headers HTTP completos)
// ------------------------------------------------------------
METHOD ReadHeaders( nTimeout ) CLASS THixIO

   LOCAL cHeaders
   LOCAL cBuf, nRead, nStartMs, nSep
   LOCAL cDelim := Chr( 13 ) + Chr( 10 ) + Chr( 13 ) + Chr( 10 )

   hb_default( @nTimeout, HIX_DEFAULT_READ_TIMEOUT )

   // [D11] Empezar consumiendo lo pendiente del recv anterior. En HTTP
   // pipelining el recv() previo pudo devolver "request 1 + request 2"
   // juntos; en requests con body pequeño pudo devolver "headers + body".
   // En ambos casos el sobrante quedó en ::cPending. Si ya tenemos los
   // headers completos ahí, devolvemos sin tocar el socket.
   cHeaders   := ::cPending
   ::cPending := ""
   ::lHeadersOverflow := .F.

   nSep := At( cDelim, cHeaders )
   IF nSep > 0
      ::cPending := SubStr( cHeaders, nSep + 4 )
      RETURN Left( cHeaders, nSep + 3 )
   ENDIF

   // [D14] Si lo pendiente del recv anterior ya rebasa el límite sin
   // CRLFCRLF, el peer está haciendo header-flood. No tiene sentido
   // seguir leyendo del socket.
   IF Len( cHeaders ) >= HIX_MAX_HEADER_SIZE
      ::lHeadersOverflow := .T.
      lw( "ReadHeaders: pending buffer exceeds HIX_MAX_HEADER_SIZE (D14)" )
      RETURN NIL
   ENDIF

   // Slowloris guard (A1.22): total elapsed budget on top of the per-recv
   // stall timeout. A slow attacker cannot trickle bytes forever below
   // nTimeout and hold the worker for the full keep-alive window.
   nStartMs := hb_MilliSeconds()

   DO WHILE Len( cHeaders ) < HIX_MAX_HEADER_SIZE

      IF hb_MilliSeconds() - nStartMs > HIX_HEADERS_DEADLINE_MS

         lw( "ReadHeaders: total deadline exceeded (A1.22)" )
         EXIT

      ENDIF

      IF ::lUseSSL .AND. ::hSSLSession != NIL

         // [B4] Lock granular dentro de _MySslRead; wait sin lock.
         BEGIN SEQUENCE WITH {| oE | Break( oE ) }
            cBuf := _HixSSLRead( ::hSSLSession, ::hSocket, 1024, nTimeout, , ::oSslMutex )
         END SEQUENCE

         IF cBuf == NIL

            EXIT

         ENDIF

      ELSE
         cBuf  := Space( 1024 )
         nRead := hb_socketRecv( ::hSocket, @cBuf, 1024, 0, nTimeout )

         IF nRead <= 0

            EXIT

         ENDIF

         cBuf := Left( cBuf, nRead )

      ENDIF

      cHeaders += cBuf

      nSep := At( cDelim, cHeaders )
      IF nSep > 0

         // [D11] Guardar sobrante (body prefix o siguiente request pipelined)
         // en ::cPending para que lo consuman futuros Read/ReadHeaders.
         ::cPending := SubStr( cHeaders, nSep + 4 )
         RETURN Left( cHeaders, nSep + 3 )

      ENDIF

   ENDDO

   // [D14] Loop salió sin encontrar CRLFCRLF. Si fue por sobrepasar el
   // límite, marcamos overflow para que el worker emita 431 en lugar de
   // cerrar silenciosamente — un atacante haciendo header-flood ve 431;
   // un cliente legítimo con cookie gigante también.
   IF Len( cHeaders ) >= HIX_MAX_HEADER_SIZE
      ::lHeadersOverflow := .T.
      lw( "ReadHeaders: max header size exceeded (D14) bytes=" + hb_NToS( Len( cHeaders ) ) )
   ENDIF

RETURN NIL

// ------------------------------------------------------------
// Write — enviar todos los bytes con reintento
// ------------------------------------------------------------
METHOD Write( cData, nTimeout ) CLASS THixIO

   LOCAL nTotal, nSent, nResult, nRetry, lWrOk

   hb_default( @nTimeout, HIX_DEFAULT_READ_TIMEOUT )

   IF Empty( cData )

      RETURN .T.

   ENDIF

   IF ::lUseSSL .AND. ::hSSLSession != NIL

      // [B4] Lock granular dentro de _MySslWrite — cada SSL_WRITE corre
      // bajo lock, el select-wait entre reintentos corre SIN lock para
      // no bloquear a readers concurrentes. SSL_write queda atómico a
      // nivel de chunk (MODE_ENABLE_PARTIAL_WRITE) — un writer completa
      // su chunk antes de ceder el mutex.
      BEGIN SEQUENCE WITH {| oE | Break( oE ) }
         lWrOk := _HixSSLWrite( ::hSSLSession, ::hSocket, cData, ::oSslMutex )
      END SEQUENCE
      RETURN lWrOk

   ENDIF

   nTotal := Len( cData )
   nSent  := 0
   nRetry := 0

   DO WHILE nSent < nTotal .AND. nRetry < 5

      nResult := hb_socketSend( ::hSocket, SubStr( cData, nSent + 1 ), ;
         nTotal - nSent, 0, nTimeout )

      IF nResult <= 0

         nRetry++
         // [A2.13] backoff mínimo entre reintentos para evitar busy-wait
         // consumiendo 100% CPU cuando el socket devuelve EAGAIN antes
         // de que el timeout de hb_socketSend expire.
         hb_idleSleep( 0.001 )
         LOOP

      ENDIF

      nSent  += nResult
      nRetry := 0

   ENDDO

   IF nSent < nTotal

      RETURN .F.

   ENDIF

   HIX_Metric( HIXM_BYTES_OUT, nTotal )

RETURN .T.

// ------------------------------------------------------------
// WriteChunk — envía un trozo en formato chunked (RFC 7230).
// [A4.04] Si cData > HIX_CHUNK_SIZE, se fragmenta en chunks de 64KB
//         para evitar buffers de 1GB en memoria.
// ------------------------------------------------------------
METHOD WriteChunk( cData ) CLASS THixIO

   LOCAL nLen, nOff, nSz, cSlice

   IF Empty( cData ) ; RETURN .T. ; ENDIF

   nLen := Len( cData )

   IF nLen <= HIX_CHUNK_SIZE
      RETURN ::Write( hb_NumToHex( nLen ) + HIX_CRLF + cData + HIX_CRLF )
   ENDIF

   nOff := 1
   DO WHILE nOff <= nLen
      nSz    := Min( HIX_CHUNK_SIZE, nLen - nOff + 1 )
      cSlice := SubStr( cData, nOff, nSz )
      IF ! ::Write( hb_NumToHex( nSz ) + HIX_CRLF + cSlice + HIX_CRLF )
         RETURN .F.
      ENDIF
      nOff += nSz
   ENDDO

RETURN .T.

// ------------------------------------------------------------
// WriteChunkEnd — envía el chunk terminador 0\r\n\r\n
// ------------------------------------------------------------
METHOD WriteChunkEnd() CLASS THixIO
RETURN ::Write( "0" + HIX_CRLF + HIX_CRLF )

// ------------------------------------------------------------
// PeerAlive — non-destructive peek to detect peer FIN/RST.
// Returns .T. if peer still connected, .F. if closed.
// SSL sessions degrade to .T. (TCP peek cannot see decrypted stream).
// ------------------------------------------------------------
METHOD PeerAlive() CLASS THixIO

   LOCAL cBuf, nRead

   IF Empty( ::hSocket ) ; RETURN .F. ; ENDIF

   IF ::lUseSSL .AND. ::hSSLSession != NIL ; RETURN .T. ; ENDIF

   cBuf  := Space( 1 )
   nRead := hb_socketRecv( ::hSocket, @cBuf, 1, HB_SOCKET_MSG_PEEK, 0 )

   DO CASE
   CASE nRead == 0 ; RETURN .F.
   CASE nRead  > 0 ; RETURN .T.
   ENDCASE

RETURN ! _HixIsFatalSocketError( hb_socketGetError() )

STATIC FUNCTION _HixIsFatalSocketError( nErr )
RETURN nErr == HB_SOCKET_ERR_CONNRESET   .OR. ;
       nErr == HB_SOCKET_ERR_CONNABORTED .OR. ;
       nErr == HB_SOCKET_ERR_NOTCONN     .OR. ;
       nErr == HB_SOCKET_ERR_PIPE        .OR. ;
       nErr == HB_SOCKET_ERR_SHUTDOWN

// ------------------------------------------------------------
// Close — drain + cierre limpio
// ------------------------------------------------------------
METHOD Close() CLASS THixIO

   IF ::lUseSSL .AND. ::hSSLSession != NIL

      // [B1.W2] Lock SSL* durante shutdown para no colisionar con Read/Write
      // en curso de otro thread (broadcaster).
      IF ::oSslMutex != NIL
         hb_mutexLock( ::oSslMutex )
      ENDIF
      _HixSSLFree( ::hSSLSession )
      ::hSSLSession := NIL
      IF ::oSslMutex != NIL
         hb_mutexUnlock( ::oSslMutex )
      ENDIF

   ENDIF

   IF ! Empty( ::hSocket )

      hb_socketShutdown( ::hSocket, HB_SOCKET_SHUT_WR )
      HIX_DrainSocket( ::hSocket )

      hb_socketClose( ::hSocket )
      ::hSocket := NIL

   ENDIF

RETURN NIL

// ------------------------------------------------------------
// [B10] Drain acotado: lee hasta HIX_DRAIN_MAX_BYTES o
// HIX_DRAIN_MAX_MS, lo que ocurra primero. Previene que un peer
// malicioso mantenga el Close() bloqueado enviando bytes a goteo.
// ------------------------------------------------------------
FUNCTION HIX_DrainSocket( hSocket )

   LOCAL cDrain, nRead, nStart, nTotal

   nTotal := 0

   IF Empty( hSocket )

      RETURN 0

   ENDIF

   nStart := hb_MilliSeconds()
   cDrain := Space( 256 )

   DO WHILE .T.

      IF hb_MilliSeconds() - nStart >= HIX_DRAIN_MAX_MS
         EXIT
      ENDIF

      nRead := hb_socketRecv( hSocket, @cDrain, 256, 0, 50 )

      IF nRead <= 0
         EXIT
      ENDIF

      nTotal += nRead

      IF nTotal >= HIX_DRAIN_MAX_BYTES
         EXIT
      ENDIF

   ENDDO

RETURN nTotal


// ============================================================
// HIX_SocketPeekSSL — peek no destructivo de bytes descifrados.
// [B1.W5] Usado por el worker HTTP tras el handshake TLS para clasificar
// el protocolo real (HTTP/WS/LongPoll) y decidir si re-despachar la
// conexión a oPoolWS/oPoolOtros, liberando el slot del pool HTTP.
// SSL_peek es equivalente a MSG_PEEK pero opera sobre el stream ya
// descifrado. Devuelve NIL si no hay bytes en nTimeoutMs o si el peer
// cerró antes de enviar la primera petición.
// ============================================================
FUNCTION HIX_SocketPeekSSL( oIO, nBytes, nTimeoutMs )

   LOCAL cBuf, nRead, nErr, nStart, nWait

   hb_default( @nBytes,     HIX_DEFAULT_PEEK_BYTES   )
   hb_default( @nTimeoutMs, HIX_DEFAULT_PEEK_TIMEOUT )

   IF oIO == NIL .OR. oIO:hSSLSession == NIL .OR. Empty( oIO:hSocket )

      RETURN NIL

   ENDIF

   cBuf   := Space( nBytes )
   nStart := hb_MilliSeconds()

   DO WHILE .T.

      // [B4] lock SSL* solo durante SSL_peek + SSL_get_error. El
      // hb_socketSelectRead posterior corre SIN lock para no bloquear
      // writers concurrentes (p.ej. broadcaster WS).
      hb_mutexLock( oIO:oSslMutex )
      BEGIN SEQUENCE WITH {| oE | Break( oE ) }
         nRead := SSL_peek( oIO:hSSLSession, @cBuf, nBytes )
      END SEQUENCE
      hb_mutexUnlock( oIO:oSslMutex )

      IF HB_ISNUMERIC( nRead ) .AND. nRead > 0

         RETURN Left( cBuf, nRead )

      ENDIF

      // 0 o error: consultamos SSL_get_error para saber si esperar más
      hb_mutexLock( oIO:oSslMutex )
      nErr := SSL_get_error( oIO:hSSLSession, iif( HB_ISNUMERIC( nRead ), nRead, 0 ) )
      hb_mutexUnlock( oIO:oSslMutex )

      IF nErr == HB_SSL_ERROR_WANT_READ .OR. nErr == HB_SSL_ERROR_NONE

         nWait := nTimeoutMs - ( hb_MilliSeconds() - nStart )

         IF nWait <= 0

            RETURN NIL

         ENDIF

         // [B4] select SIN lock — writers libres de progresar.
         IF hb_socketSelectRead( oIO:hSocket, Min( nWait, 100 ) ) <= 0

            IF hb_MilliSeconds() - nStart >= nTimeoutMs

               RETURN NIL

            ENDIF

         ENDIF

         LOOP

      ENDIF

      // Cualquier otro error TLS: no hay peek disponible
      RETURN NIL

   ENDDO

RETURN NIL

// ============================================================
// SSL — implementación real via hbssl
// ============================================================

// ------------------------------------------------------------
// _HixSSLCtxInit — crear contexto SSL servidor
// ------------------------------------------------------------
STATIC FUNCTION _HixSSLCtxInit( cCertFile, cKeyFile )

   LOCAL hCtx

   IF ! File( cKeyFile )

      le( "SSL: private key not found: " + cKeyFile )
      RETURN NIL

   ENDIF

   IF ! File( cCertFile )

      le( "SSL: certificate not found: " + cCertFile )
      RETURN NIL

   ENDIF

   SSL_INIT()

   DO WHILE RAND_STATUS() != 1

      RAND_add( Str( hb_Random(), 18, 15 ) + Str( hb_MilliSeconds(), 20 ), 1 )

   ENDDO

   hCtx := SSL_CTX_NEW( HB_SSL_CTX_NEW_METHOD_SSLV23_SERVER )

   // [B12] Versión mínima y cipher list desde server.ssl_min_version /
   // server.ssl_cipher_list (defaults: TLS1.2 + lista moderna AEAD).
   SSL_CTX_SET_OPTIONS( hCtx, HIX_SSLOptionsMask( UConfig( "server", "ssl_min_version", "TLS1.2" ) ) )
   SSL_CTX_SET_CIPHER_LIST( hCtx, HIX_SSLCipherList( UConfig( "server", "ssl_cipher_list", "" ) ) )

   IF SSL_CTX_USE_PRIVATEKEY_FILE( hCtx, cKeyFile, HB_SSL_FILETYPE_PEM ) != 1

      le( "SSL: invalid private key file" )
      RETURN NIL

   ENDIF

   IF SSL_CTX_USE_CERTIFICATE_FILE( hCtx, cCertFile, HB_SSL_FILETYPE_PEM ) != 1

      le( "SSL: invalid certificate file" )
      RETURN NIL

   ENDIF

RETURN hCtx

// ------------------------------------------------------------
// [Instinct 2.6.4 #3] HIX_SSLCtxInitForTest — helper público para
// que un test pueda ejercitar _HixSSLCtxInit con rutas inválidas
// sin necesidad de instanciar THixSocket completo.
// Retorna .T. si el context se habría inicializado, .F. si no.
// ------------------------------------------------------------
FUNCTION HIX_SSLCtxInitForTest( cCertFile, cKeyFile )
RETURN _HixSSLCtxInit( cCertFile, cKeyFile ) != NIL

// ------------------------------------------------------------
// _HixSSLAccept — handshake TLS con timeout absoluto ~30s
// ------------------------------------------------------------
STATIC FUNCTION _HixSSLAccept( hCtx, hSocket )

   LOCAL hSSL, nErr, nStart

   hSSL := SSL_NEW( hCtx )
   SSL_SET_MODE( hSSL, hb_bitOr( SSL_GET_MODE( hSSL ), HB_SSL_MODE_ENABLE_PARTIAL_WRITE ) )
   hb_socketSetBlockingIO( hSocket, .F. )
   SSL_SET_FD( hSSL, hb_socketGetFD( hSocket ) )

   nStart := hb_MilliSeconds()

   DO WHILE .T.

      nErr := _MySslAccept( hSSL, hSocket, 1000 )

      IF nErr == 0

         EXIT
      ELSEIF nErr == HB_SOCKET_ERR_TIMEOUT

         IF hb_MilliSeconds() - nStart > 5000

            le( "SSL: handshake timeout" )
            RETURN NIL

         ENDIF

         LOOP
      ELSE
         le( "SSL: handshake error " + hb_ntos( nErr ) )
         RETURN NIL

      ENDIF

   ENDDO

RETURN hSSL

// ------------------------------------------------------------
// _HixSSLRead — leer nBytes con reintentos WANT_READ/WANT_WRITE
// [B4] oMtx opcional — reenvia a _MySslRead que hace lock/unlock
// granular (lock durante SSL_READ, unlock durante el select-wait).
// ------------------------------------------------------------
STATIC FUNCTION _HixSSLRead( hSSL, hSocket, nBytes, nMaxMs, lConnError, oMtx )

   LOCAL cBuf       := Space( nBytes )
   LOCAL nLen, nErr := 0, nStart, nIterStart, nFastLoops := 0

   hb_default( @nMaxMs,      5000 )
   hb_default( @lConnError, .F.  )
   nStart := hb_MilliSeconds()

   DO WHILE .T.

      nIterStart := hb_MilliSeconds()
      nLen := _MySslRead( hSSL, hSocket, @cBuf, 1000, @nErr, oMtx )

      IF nLen > 0

         RETURN Left( cBuf, nLen )
      ELSEIF nErr == HB_SOCKET_ERR_TIMEOUT

         IF hb_MilliSeconds() - nStart > nMaxMs

            RETURN NIL

         ENDIF

         // Iteración rápida (<50ms) = selectRead retornó inmediatamente = socket cerrado

         IF hb_MilliSeconds() - nIterStart < 50

            nFastLoops++

            IF nFastLoops > 5

               lw( "[SSL] fast-loop fd=" + hb_NToS( hb_socketGetFD( hSocket ) ) + " lConnError" )
               lConnError := .T.
               RETURN NIL

            ENDIF

         ELSE
            nFastLoops := 0

         ENDIF

         LOOP
      ELSE
         lConnError := .T.
         RETURN NIL

      ENDIF

   ENDDO

RETURN NIL

// ------------------------------------------------------------
// _HixSSLWrite — escribir cData con reintentos WANT_READ/WANT_WRITE
// [B4] oMtx opcional — reenvia a _MySslWrite que hace lock/unlock
// granular (lock durante SSL_WRITE, unlock durante el select-wait).
// ------------------------------------------------------------
STATIC FUNCTION _HixSSLWrite( hSSL, hSocket, cData, oMtx )

   LOCAL nTotal := Len( cData )
   LOCAL nSent  := 0
   LOCAL nLen, nErr := 0, cChunk, nStart

   nStart := hb_MilliSeconds()

   DO WHILE nSent < nTotal

      cChunk := SubStr( cData, nSent + 1 )
      nLen   := _MySslWrite( hSSL, hSocket, cChunk, 1000, @nErr, oMtx )

      IF nLen > 0

         nSent += nLen
         nStart := hb_MilliSeconds()
      ELSEIF nLen == 0

         IF hb_MilliSeconds() - nStart > 10000

            RETURN .F.

         ENDIF

         LOOP
      ELSE
         RETURN .F.

      ENDIF

   ENDDO

RETURN .T.

// ------------------------------------------------------------
// _HixSSLFree — shutdown limpio
// ------------------------------------------------------------
STATIC FUNCTION _HixSSLFree( hSSL )

   SSL_SHUTDOWN( hSSL )
   HB_SYMBOL_UNUSED( hSSL )   // GC llama SSL_free al salir de scope

RETURN NIL

// ------------------------------------------------------------
// Auxiliares de bajo nivel (adaptadas de uhttpd2/umain.prg)
// ------------------------------------------------------------
// [B4] oMtx opcional — si se pasa, el SSL_READ corre bajo lock y el
//      wait (hb_socketSelect) corre SIN lock. Antes el caller envolvia
//      toda la llamada con hb_mutexLock, lo que retenia el mutex durante
//      el select (hasta nTimeout ms) y bloqueaba writes concurrentes
//      (p.ej. un broadcaster WS). Patron nuevo: lock SSL_READ, unlock
//      para select, el caller re-llama si vuelve con TIMEOUT.
STATIC FUNCTION _MySslRead( hSSL, hSocket, cBuf, nTimeout, nError, oMtx )

   LOCAL nErr, nLen

   IF oMtx != NIL ; hb_mutexLock( oMtx ) ; ENDIF
   BEGIN SEQUENCE WITH {| oE | Break( oE ) }
      nLen := SSL_READ( hSSL, @cBuf )
   END SEQUENCE
   IF oMtx != NIL ; hb_mutexUnlock( oMtx ) ; ENDIF

   IF HB_ISNUMERIC( nLen ) .AND. nLen > 0

      RETURN nLen

   ENDIF

   IF oMtx != NIL ; hb_mutexLock( oMtx ) ; ENDIF
   nErr := SSL_GET_ERROR( hSSL, iif( HB_ISNUMERIC( nLen ), nLen, 0 ) )
   IF oMtx != NIL ; hb_mutexUnlock( oMtx ) ; ENDIF

   DO CASE

      CASE nErr == HB_SSL_ERROR_WANT_READ .OR. nErr == HB_SSL_ERROR_NONE
         // [B4] select SIN lock — otros threads pueden tomar el mutex
         // para SSL_write mientras esperamos bytes.
         nErr := hb_socketSelectRead( hSocket, nTimeout )

      IF nErr < 0

         nError := hb_socketGetError()
      ELSE
         nError := HB_SOCKET_ERR_TIMEOUT

         ENDIF

      CASE nErr == HB_SSL_ERROR_WANT_WRITE
         nErr := hb_socketSelectWrite( hSocket, nTimeout )

      IF nErr < 0

         nError := hb_socketGetError()
      ELSE
         nError := HB_SOCKET_ERR_TIMEOUT

         ENDIF

      OTHERWISE
         nError := 1000 + nErr

   ENDCASE

RETURN -1

// [B4] oMtx opcional — lock SSL_WRITE + SSL_GET_ERROR, select SIN lock.
STATIC FUNCTION _MySslWrite( hSSL, hSocket, cBuf, nTimeout, nError, oMtx )

   LOCAL nErr, nLen

   IF oMtx != NIL ; hb_mutexLock( oMtx ) ; ENDIF
   BEGIN SEQUENCE WITH {| oE | Break( oE ) }
      nLen := SSL_WRITE( hSSL, cBuf )
   END SEQUENCE
   IF oMtx != NIL ; hb_mutexUnlock( oMtx ) ; ENDIF

   IF HB_ISNUMERIC( nLen ) .AND. nLen > 0

      RETURN nLen

   ENDIF

   IF oMtx != NIL ; hb_mutexLock( oMtx ) ; ENDIF
   nErr := SSL_GET_ERROR( hSSL, iif( HB_ISNUMERIC( nLen ), nLen, 0 ) )
   IF oMtx != NIL ; hb_mutexUnlock( oMtx ) ; ENDIF

   IF nErr == HB_SSL_ERROR_WANT_READ

      // [B4] select SIN lock
      nErr := hb_socketSelectRead( hSocket, nTimeout )

      IF nErr < 0

         nError := hb_socketGetError()
         RETURN -1
      ELSE
         RETURN 0

      ENDIF

   ELSEIF nErr == HB_SSL_ERROR_WANT_WRITE
      // [B4] select SIN lock
      nErr := hb_socketSelectWrite( hSocket, nTimeout )

      IF nErr < 0

         nError := hb_socketGetError()
         RETURN -1
      ELSE
         RETURN 0

      ENDIF

   ELSE
      nError := 1000 + nErr
      RETURN -1

   ENDIF

RETURN -1

STATIC FUNCTION _MySslAccept( hSSL, hSocket, nTimeout )

   LOCAL nErr

   nErr := SSL_ACCEPT( hSSL )

   IF nErr > 0

      RETURN 0
   ELSEIF nErr < 0
      nErr := SSL_GET_ERROR( hSSL, nErr )

      IF nErr == HB_SSL_ERROR_WANT_READ

         nErr := hb_socketSelectRead( hSocket, nTimeout )

         IF nErr < 0

            nErr := hb_socketGetError()
         ELSE
            nErr := HB_SOCKET_ERR_TIMEOUT

         ENDIF

      ELSEIF nErr == HB_SSL_ERROR_WANT_WRITE
         nErr := hb_socketSelectWrite( hSocket, nTimeout )

         IF nErr < 0

            nErr := hb_socketGetError()
         ELSE
            nErr := HB_SOCKET_ERR_TIMEOUT

         ENDIF

      ELSE
         nErr := 1000 + nErr

      ENDIF

   ELSE
      nErr := SSL_GET_ERROR( hSSL, nErr )
      nErr := 1000 + nErr

   ENDIF

RETURN nErr

// ============================================================
// HIX_SSLOptionsMask — bitmask OP_NO_* para forzar mínimo TLS.
//
// Defensivo: siempre deshabilita SSLv2 + SSLv3. A partir de cMin
// deshabilita las versiones por debajo (TLS1.0, TLS1.1 y, si
// cMin == "TLS1.3", también TLS1.2).
//
// Valores aceptados: "TLS1.0", "TLS1.1", "TLS1.2" (default), "TLS1.3".
// Cualquier otro cae a "TLS1.2".
// ============================================================
FUNCTION HIX_SSLOptionsMask( cMin )

   LOCAL nMask

   hb_default( @cMin, "TLS1.2" )
   cMin := Upper( AllTrim( cMin ) )

   // Baseline: SSLv2 + SSLv3 siempre fuera.
   nMask := hb_bitOr( HB_SSL_OP_NO_SSLv2, HB_SSL_OP_NO_SSLv3 )

   DO CASE
   CASE cMin == "TLS1.3"
      nMask := hb_bitOr( nMask, HB_SSL_OP_NO_TLSv1 )
      nMask := hb_bitOr( nMask, HB_SSL_OP_NO_TLSv1_1 )
      nMask := hb_bitOr( nMask, HB_SSL_OP_NO_TLSv1_2 )
   CASE cMin == "TLS1.1"
      nMask := hb_bitOr( nMask, HB_SSL_OP_NO_TLSv1 )
   CASE cMin == "TLS1.0"
      // nada — TLS1.0 permitido (uso sólo legacy, NO recomendado).
   OTHERWISE
      // TLS1.2 (default) o valor desconocido.
      nMask := hb_bitOr( nMask, HB_SSL_OP_NO_TLSv1 )
      nMask := hb_bitOr( nMask, HB_SSL_OP_NO_TLSv1_1 )
   ENDCASE

RETURN nMask

// ============================================================
// HIX_SSLCipherList — resuelve la cipher list TLS 1.2.
//
// Si cOverride != "", se usa literal. Si "", devuelve la lista
// recomendada: sólo suites AEAD con PFS (ECDHE + GCM/CHACHA20).
// TLS 1.3 negocia sus propias ciphersuites — no se tocan aquí.
// ============================================================
FUNCTION HIX_SSLCipherList( cOverride )

   hb_default( @cOverride, "" )

   IF ! Empty( cOverride )

      RETURN AllTrim( cOverride )

   ENDIF

RETURN "ECDHE-ECDSA-AES128-GCM-SHA256:" + ;
       "ECDHE-RSA-AES128-GCM-SHA256:"   + ;
       "ECDHE-ECDSA-AES256-GCM-SHA384:" + ;
       "ECDHE-RSA-AES256-GCM-SHA384:"   + ;
       "ECDHE-ECDSA-CHACHA20-POLY1305:" + ;
       "ECDHE-RSA-CHACHA20-POLY1305"
