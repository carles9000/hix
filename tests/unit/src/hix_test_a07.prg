/*-----------------------------------------------------------
  File .......: hix_test_a07.prg
  Author.....: Charly 9000
  Created....: 2026-12-12
  Description: Integration test for security audit finding A-07 —
               `/hix-slow` is a public DoS amplifier.

               Root cause: hix_router.prg:105 registers
               '/hix-slow' outside the `IF UConfig("admin","enabled")`
               guard and without any HIX_AdminCheck. The handler is
               literally `hb_idleSleep(3)` + 200 OK. An unauthenticated
               client can tie up N worker threads for 3s each by
               opening N connections.

               Invariantes (post-fix):
                 1) /hix-slow no debe responder 200 a un cliente
                    sin credenciales admin (debe dar 403 o 404).
                 2) Alternativa aceptable: el handler respeta
                    HIX_AdminCheck como el resto de endpoints de
                    diagnóstico (status/info/bench).

               Bug actual: devuelve 200 OK a cualquier cliente.

  Usage      : ./app.exe --cli A07
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hbsocket.ch"
#include "hix_const.ch"
#include "hix_logger.ch"

#define CRLF  ( Chr( 13 ) + Chr( 10 ) )


FUNCTION HIX_TestA07_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL oSrv
   LOCAL hCfg
   LOCAL nPort := 18212
   LOCAL nOldPort, lOldAutostart, lOldSSL

   HIX_LoadConfig( , .T. )
   hCfg          := HIX_GetConfig()
   nOldPort      := hCfg[ "server" ][ "port" ]
   lOldAutostart := hCfg[ "server" ][ "autostart" ]
   lOldSSL       := hCfg[ "server" ][ "ssl" ]

   HIX_MetricsInit()

   hCfg[ "server" ][ "port" ]      := nPort
   hCfg[ "server" ][ "autostart" ] := .F.
   hCfg[ "server" ][ "ssl" ]       := .F.

   oSrv := THixServer():New()
   oSrv:lShowInfo := .F.

   TRY
      oSrv:Start( .F. )
      hb_idleSleep( 0.4 )

      _SafeA07( hCtx, "A07.slow_public",      {|| _A07_SlowPublic( hCtx, nPort )      } )
      _SafeA07( hCtx, "A07.slow_blocks_worker",{|| _A07_SlowBlocksWorker( hCtx, nPort )} )
   FINALLY
      oSrv:Stop()

      hCfg[ "server" ][ "port" ]      := nOldPort
      hCfg[ "server" ][ "autostart" ] := lOldAutostart
      hCfg[ "server" ][ "ssl" ]       := lOldSSL

      HIX_MetricsClose()
   END

RETURN hCtx


STATIC PROCEDURE _SafeA07( hCtx, cTag, bTest )

   LOCAL oError, cDetail

   TRY
      Eval( bTest )
   CATCH oError
      cDetail := oError:description
      HixTU_Check( hCtx, .F., cTag + " threw: " + cDetail, "no throw", cDetail )
   END

RETURN


// ============================================================
// _A07_SlowPublic — /hix-slow no debe ser accesible sin admin.
// Esperado post-fix: != 200 (403 o 404). Actual: 200.
// ============================================================
STATIC PROCEDURE _A07_SlowPublic( hCtx, nPort )

   LOCAL nStatus

   nStatus := _HttpStatus( nPort, "GET /hix-slow HTTP/1.1" + CRLF + ;
      "Host: 127.0.0.1" + CRLF + "Connection: close" + CRLF + CRLF, 6000 )

   HixTU_Check( hCtx, nStatus != 200, ;
      "A07: /hix-slow sin admin NO debe devolver 200", "!= 200", hb_NToS( nStatus ) )

RETURN


// ============================================================
// _A07_SlowBlocksWorker — demuestra la amplificación: /hix-slow
// tarda >= 2.5s en responder. Un worker queda ocupado todo ese
// tiempo. Esto no es un "fix", es evidencia del impacto.
// ============================================================
STATIC PROCEDURE _A07_SlowBlocksWorker( hCtx, nPort )

   LOCAL nT0, nElapsed, nStatus

   nT0      := hb_MilliSeconds()
   nStatus  := _HttpStatus( nPort, "GET /hix-slow HTTP/1.1" + CRLF + ;
      "Host: 127.0.0.1" + CRLF + "Connection: close" + CRLF + CRLF, 6000 )
   nElapsed := hb_MilliSeconds() - nT0

   // Post-fix invariant: tras eliminar la ruta, la respuesta debe
   // ser rápida (<1s) o 404/403 — no debe seguir bloqueando un
   // worker 3s. Pasa cuando EL FIX ESTÁ APLICADO.
   HixTU_Check( hCtx, nStatus != 200 .OR. nElapsed < 1000, ;
      "A07: /hix-slow ya no bloquea worker ni responde 200", ;
      "status!=200 o elapsed<1000ms", ;
      hb_NToS( nElapsed ) + "ms / " + hb_NToS( nStatus ) )

RETURN


// ============================================================
// _HttpStatus — abre socket, envia request, parsea status.
// ============================================================
STATIC FUNCTION _HttpStatus( nPort, cReq, nTimeout )

   LOCAL oSock, cBuf, nRead, cResp, nSp1, nSp2, cCode

   oSock := hb_socketOpen()
   IF ! hb_socketConnect( oSock, { HB_SOCKET_AF_INET, "127.0.0.1", nPort }, 3000 )
      hb_socketClose( oSock )
      RETURN 0
   ENDIF

   hb_socketSend( oSock, cReq, Len( cReq ), 0, 3000 )

   cResp := ""
   DO WHILE .T.
      cBuf  := Space( 4096 )
      nRead := hb_socketRecv( oSock, @cBuf, 4096, 0, nTimeout )
      IF nRead <= 0 ; EXIT ; ENDIF
      cResp += Left( cBuf, nRead )
      IF At( CRLF + CRLF, cResp ) > 0 ; EXIT ; ENDIF
   ENDDO

   hb_socketClose( oSock )

   IF Empty( cResp ) .OR. ! "HTTP/" $ Upper( Left( cResp, 5 ) )
      RETURN 0
   ENDIF
   nSp1 := At( " ", cResp )
   IF nSp1 == 0 ; RETURN 0 ; ENDIF
   nSp2 := At( " ", SubStr( cResp, nSp1 + 1 ) )
   IF nSp2 == 0 ; RETURN 0 ; ENDIF
   cCode := SubStr( cResp, nSp1 + 1, nSp2 - 1 )

RETURN Val( cCode )
