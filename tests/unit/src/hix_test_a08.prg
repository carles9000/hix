/*-----------------------------------------------------------
  File .......: hix_test_a08.prg
  Author.....: Charly 9000
  Created....: 2026-12-12
  Description: Integration test for security audit finding A-08 —
               pool_http.keep_alive and keep_alive_max remain
               placebo keys in v2.7 ("Config HTTP sincera").

               Root cause: HIX_WorkerHTTP reads the two config
               values and calls _HixKeepAliveContinue() correctly,
               but _HixHTTPProcessOne() then overwrites the result
               with oReq:lKeepAlive (what the client requested) in
               both the success path (hix_worker_http.prg:221) and
               at the end of request processing (:338).

               Existing tests I02/I03 only exercise the pure helper
               _HixKeepAliveContinue; they never run the worker loop
               with two back-to-back requests on the same socket.

               This test is a true integration test:
                 1) Start a real THixServer on a loopback port.
                 2) Set pool_http.keep_alive=.F. (server-side kill).
                 3) Open ONE TCP socket, send two HTTP/1.1 requests
                    with Connection: keep-alive back-to-back.
                 4) The server MUST close after the first response,
                    so the second request must not get a 200.

               Expected behavior post-fix:
                 - With keep_alive=.F.: socket closes after req 1
                   (second recv returns 0 bytes or garbled).
                 - With keep_alive_max=1: same result.

               Current behavior (bug): server processes both
               requests because oReq:lKeepAlive pisses the kill
               switch.

  Usage      : ./app.exe --cli A08
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hbsocket.ch"
#include "hix_const.ch"
#include "hix_logger.ch"

#define CRLF  ( Chr( 13 ) + Chr( 10 ) )


FUNCTION HIX_TestA08_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL oSrv
   LOCAL hCfg
   LOCAL nPort := 18211
   LOCAL nOldPort, lOldAutostart, lOldSSL, lOldKeepAlive, nOldKAMax

   HIX_LoadConfig( , .T. )
   hCfg          := HIX_GetConfig()
   nOldPort      := hCfg[ "server" ][ "port" ]
   lOldAutostart := hCfg[ "server" ][ "autostart" ]
   lOldSSL       := hCfg[ "server" ][ "ssl" ]
   lOldKeepAlive := hCfg[ "pool_http" ][ "keep_alive" ]
   nOldKAMax     := hCfg[ "pool_http" ][ "keep_alive_max" ]

   HIX_MetricsInit()

   hCfg[ "server" ][ "port" ]            := nPort
   hCfg[ "server" ][ "autostart" ]       := .F.
   hCfg[ "server" ][ "ssl" ]             := .F.
   hCfg[ "pool_http" ][ "keep_alive" ]   := .F.   // kill switch ON
   hCfg[ "pool_http" ][ "keep_alive_max" ] := 100

   oSrv := THixServer():New()
   oSrv:lShowInfo := .F.
   oSrv:AddRouteGet( "ma08.ping", "/ma08-ping", {|| USendJson( { "ok" => .T. } ) } )

   TRY
      oSrv:Start( .F. )
      hb_idleSleep( 0.4 )

      _SafeA08( hCtx, "A08.kill_switch",  {|| _A08_KillSwitch(  hCtx, nPort, hCfg ) } )
      _SafeA08( hCtx, "A08.keepalive_max", {|| _A08_KeepAliveMax( hCtx, nPort, hCfg ) } )
   FINALLY
      oSrv:DeleteRoute( "ma08.ping" )
      oSrv:Stop()

      hCfg[ "server" ][ "port" ]              := nOldPort
      hCfg[ "server" ][ "autostart" ]         := lOldAutostart
      hCfg[ "server" ][ "ssl" ]               := lOldSSL
      hCfg[ "pool_http" ][ "keep_alive" ]     := lOldKeepAlive
      hCfg[ "pool_http" ][ "keep_alive_max" ] := nOldKAMax

      HIX_MetricsClose()
   END

RETURN hCtx


STATIC PROCEDURE _SafeA08( hCtx, cTag, bTest )

   LOCAL oError, cDetail

   TRY
      Eval( bTest )
   CATCH oError
      cDetail := oError:description
      IF ! Empty( oError:operation )    ; cDetail += " op=" + oError:operation    ; ENDIF
      IF ! Empty( oError:subsystem )    ; cDetail += " sub=" + oError:subsystem() ; ENDIF
      IF ValType( oError:args ) == "A" .AND. Len( oError:args ) > 0
         cDetail += " argT=" + ValType( oError:args[ 1 ] )
      ENDIF
      HixTU_Check( hCtx, .F., cTag + " threw: " + cDetail, "no throw", cDetail )
   END

RETURN


// ============================================================
// _A08_KillSwitch — keep_alive=.F. debe cerrar tras la primera
// respuesta aunque el cliente pida Connection: keep-alive.
// ============================================================
STATIC PROCEDURE _A08_KillSwitch( hCtx, nPort, hCfg )

   LOCAL aResults

   hCfg[ "pool_http" ][ "keep_alive" ] := .F.

   aResults := _TcpTwoRequests( nPort, "keep-alive" )

   HixTU_Check( hCtx, aResults[ 1 ] == 200, ;
      "A08.kill: req 1 recibe 200 (control)", "200", hb_NToS( aResults[ 1 ] ) )

   // [2a pasada A-08] La cabecera Connection del primer response
   // debe decir "close" para no mentir al cliente. Antes del fix el
   // worker cerraba el socket pero enviaba "Connection: keep-alive"
   // porque oReq:Respond solo miraba la intención del cliente.
   HixTU_Check( hCtx, aResults[ 3 ] == "close", ;
      "A08.kill: req 1 anuncia Connection: close (coherencia header)", ;
      "close", aResults[ 3 ] )

   // Invariante del bug: con keep_alive=.F., la segunda request
   // sobre el mismo socket NO debe completarse con 200. El servidor
   // tendria que cerrar tras la primera, o emitir Connection: close.
   HixTU_Check( hCtx, aResults[ 2 ] != 200, ;
      "A08.kill: req 2 NO debe completar (keep_alive=.F.)", "!= 200", hb_NToS( aResults[ 2 ] ) )

RETURN


// ============================================================
// _A08_KeepAliveMax — keep_alive_max=1 debe cerrar tras la
// primera respuesta.
// ============================================================
STATIC PROCEDURE _A08_KeepAliveMax( hCtx, nPort, hCfg )

   LOCAL aResults

   hCfg[ "pool_http" ][ "keep_alive" ]     := .T.
   hCfg[ "pool_http" ][ "keep_alive_max" ] := 1

   aResults := _TcpTwoRequests( nPort, "keep-alive" )

   HixTU_Check( hCtx, aResults[ 1 ] == 200, ;
      "A08.max: req 1 recibe 200 (control)", "200", hb_NToS( aResults[ 1 ] ) )

   // [2a pasada A-08] Con keep_alive_max=1, la primera respuesta
   // ya debe anunciar "close": el worker va a cerrar tras ella.
   HixTU_Check( hCtx, aResults[ 3 ] == "close", ;
      "A08.max: req 1 anuncia Connection: close (keep_alive_max=1)", ;
      "close", aResults[ 3 ] )

   HixTU_Check( hCtx, aResults[ 2 ] != 200, ;
      "A08.max: req 2 NO debe completar (keep_alive_max=1)", "!= 200", hb_NToS( aResults[ 2 ] ) )

RETURN


// ============================================================
// _TcpTwoRequests — abre UN socket, envia 2 HTTP/1.1 requests
// con Connection: keep-alive, devuelve { statusReq1, statusReq2,
// cConn1 } donde cConn1 es el valor de "Connection:" en el primer
// response (lowercase, trim). [2a pasada A-08]
//
// Si el servidor cierra el socket tras la primera, la segunda
// request se queda sin respuesta (0 bytes). Codificamos "cerrado"
// como statusReq2 = 0 para diferenciarlo claramente de 200.
// ============================================================
STATIC FUNCTION _TcpTwoRequests( nPort, cConnMode )

   LOCAL oSock, cReq1, cReq2, cResp, nStatus1, nStatus2
   LOCAL nPos, cRemaining, cBuf, nRead, nContentLen, cHeaders
   LOCAL nSep, cBody1, nWaitFirst, cConn1

   cReq1  := "GET /ma08-ping HTTP/1.1" + CRLF
   cReq1  += "Host: 127.0.0.1" + CRLF
   cReq1  += "Connection: " + cConnMode + CRLF
   cReq1  += CRLF

   cReq2  := "GET /ma08-ping HTTP/1.1" + CRLF
   cReq2  += "Host: 127.0.0.1" + CRLF
   cReq2  += "Connection: " + cConnMode + CRLF
   cReq2  += CRLF

   oSock := hb_socketOpen()
   IF ! hb_socketConnect( oSock, { HB_SOCKET_AF_INET, "127.0.0.1", nPort }, 3000 )
      hb_socketClose( oSock )
      RETURN { 0, 0, "" }
   ENDIF

   // Enviar request 1 y leer una respuesta completa
   hb_socketSend( oSock, cReq1, Len( cReq1 ), 0, 3000 )

   cResp       := ""
   nWaitFirst  := 3000

   // Leer hasta tener headers + body completo (o socket cerrado).
   DO WHILE .T.
      cBuf  := Space( 8192 )
      nRead := hb_socketRecv( oSock, @cBuf, 8192, 0, nWaitFirst )
      IF nRead <= 0 ; EXIT ; ENDIF
      cResp      += Left( cBuf, nRead )
      nWaitFirst := 300

      // Buscar fin headers
      nSep := At( CRLF + CRLF, cResp )
      IF nSep == 0 ; LOOP ; ENDIF

      cHeaders    := SubStr( cResp, 1, nSep - 1 )
      cBody1      := SubStr( cResp, nSep + 4 )
      nContentLen := _ParseContentLength( cHeaders )

      IF nContentLen >= 0 .AND. Len( cBody1 ) >= nContentLen
         EXIT
      ENDIF
   ENDDO

   nStatus1 := _ParseStatus( cResp )
   cConn1   := _ParseHeader( cHeaders, "connection" )

   // Enviar request 2 por el mismo socket.
   // Si el servidor ya cerro, send puede devolver -1; recv recibira 0.
   hb_socketSend( oSock, cReq2, Len( cReq2 ), 0, 1000 )

   // Reiniciar buffer y leer segunda respuesta (si llega)
   cResp       := ""
   nWaitFirst  := 1500

   DO WHILE .T.
      cBuf  := Space( 8192 )
      nRead := hb_socketRecv( oSock, @cBuf, 8192, 0, nWaitFirst )
      IF nRead <= 0 ; EXIT ; ENDIF
      cResp      += Left( cBuf, nRead )
      nWaitFirst := 300

      nSep := At( CRLF + CRLF, cResp )
      IF nSep == 0 ; LOOP ; ENDIF
      EXIT  // suficiente con tener headers para ver status
   ENDDO

   IF Empty( cResp )
      nStatus2 := 0   // socket cerrado = kill switch funciona
   ELSE
      nStatus2 := _ParseStatus( cResp )
   ENDIF

   hb_socketClose( oSock )

   HB_SYMBOL_UNUSED( nPos )
   HB_SYMBOL_UNUSED( cRemaining )

RETURN { nStatus1, nStatus2, cConn1 }


STATIC FUNCTION _ParseStatus( cResp )

   LOCAL nSp1, nSp2, cCode

   IF Empty( cResp ) .OR. ! "HTTP/" $ Upper( Left( cResp, 5 ) )
      RETURN 0
   ENDIF

   nSp1 := At( " ", cResp )
   IF nSp1 == 0 ; RETURN 0 ; ENDIF
   nSp2 := At( " ", SubStr( cResp, nSp1 + 1 ) )
   IF nSp2 == 0 ; RETURN 0 ; ENDIF
   cCode := SubStr( cResp, nSp1 + 1, nSp2 - 1 )

RETURN Val( cCode )


STATIC FUNCTION _ParseContentLength( cHeaders )

   LOCAL aLines, cLine, cLow, nColon

   aLines := hb_ATokens( cHeaders, CRLF )
   FOR EACH cLine IN aLines
      cLow := Lower( AllTrim( cLine ) )
      IF hb_LeftEq( cLow, "content-length:" )
         nColon := At( ":", cLine )
         RETURN Val( AllTrim( SubStr( cLine, nColon + 1 ) ) )
      ENDIF
   NEXT

RETURN -1


// [2a pasada A-08] Devuelve el valor (lowercase, trim) de la
// cabecera cName en cHeaders. "" si no esta.
STATIC FUNCTION _ParseHeader( cHeaders, cName )

   LOCAL aLines, cLine, cLow, nColon, cPrefix

   cPrefix := Lower( cName ) + ":"
   aLines  := hb_ATokens( cHeaders, CRLF )
   FOR EACH cLine IN aLines
      cLow := Lower( AllTrim( cLine ) )
      IF hb_LeftEq( cLow, cPrefix )
         nColon := At( ":", cLine )
         RETURN Lower( AllTrim( SubStr( cLine, nColon + 1 ) ) )
      ENDIF
   NEXT

RETURN ""
