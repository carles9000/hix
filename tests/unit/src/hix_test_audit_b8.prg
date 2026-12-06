/*-----------------------------------------------------------
  File ......: hix_test_audit_b8.prg
  Author.....: Charly 9000
  Created....: 2026-11-28
  Description: Regression test for audit finding B8 (v2.5.12):

               Antes del fix, THixWsConn:Send() / :SendBinary()
               devolvian Self sin reflejar si el write hacia el
               cliente habia tenido exito. Un peer caido o con el
               buffer SO lleno (back-pressure) quedaba enmascarado
               — el caller no podia detectar el problema hasta la
               siguiente lectura.

               Fix v2.5.12:
                 - Send() / SendBinary() devuelven .T./.F.
                   reflejando el retorno real de oIO:Write().
                 - Nueva funcion HIX_WsSendTimeoutMs() lee
                   pool_ws.send_timeout_ms (default 1000 ms) y lo
                   pasa a oIO:Write como timeout de send(), de
                   forma que un socket colapsado no bloquea al
                   worker indefinidamente.
                 - Si la conexion esta lClosed o lClosing (B7),
                   Send/SendBinary devuelven .F. sin tocar el oIO
                   — comportamiento idempotente post-handshake.

  Usage      : ./app.exe --cli Audit/B08
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_const.ch"
#include "hix_logger.ch"

// ============================================================
// Mock IO — duck-type Write(cData, nTimeout). Captura la ultima
// llamada y permite forzar el valor de retorno.
// ============================================================
CLASS THixB8MockIO

   DATA lWriteOk     INIT .T.    // valor que devuelve Write
   DATA cLastWritten INIT ""     // ultimo payload recibido
   DATA nLastTimeout INIT 0      // ultimo timeout recibido
   DATA nWriteCalls  INIT 0      // contador de invocaciones

   METHOD New()
   METHOD Write( cData, nTimeout )
   METHOD Close()

ENDCLASS

METHOD New() CLASS THixB8MockIO
RETURN Self

METHOD Write( cData, nTimeout ) CLASS THixB8MockIO
   ::cLastWritten := cData
   ::nLastTimeout := hb_defaultValue( nTimeout, 0 )
   ::nWriteCalls  += 1
RETURN ::lWriteOk

METHOD Close() CLASS THixB8MockIO
RETURN Self

// ============================================================
// Suite
// ============================================================
FUNCTION HIX_TestAuditB8_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   _SafeB8( hCtx, "B8.send.ok",     {|| _B8_SendOk(          hCtx ) } )
   _SafeB8( hCtx, "B8.send.fail",   {|| _B8_SendWriteFails(  hCtx ) } )
   _SafeB8( hCtx, "B8.send.closed", {|| _B8_SendWhenClosed(  hCtx ) } )
   _SafeB8( hCtx, "B8.send.closing",{|| _B8_SendWhenClosing( hCtx ) } )
   _SafeB8( hCtx, "B8.bin.ok",      {|| _B8_SendBinaryOk(    hCtx ) } )
   _SafeB8( hCtx, "B8.bin.closing", {|| _B8_SendBinaryClosing(hCtx) } )
   _SafeB8( hCtx, "B8.timeout",     {|| _B8_TimeoutHelper(   hCtx ) } )
   _SafeB8( hCtx, "B8.config",      {|| _B8_ConfigDefault(   hCtx ) } )

   HIX_MetricsClose()

RETURN hCtx

STATIC PROCEDURE _SafeB8( hCtx, cTag, bTest )
   LOCAL oErr
   TRY
      Eval( bTest )
   CATCH oErr
      HixTU_Check( hCtx, .F., ;
         cTag + " exception: " + hb_defaultValue( oErr:description, "?" ) + ;
         " @" + hb_defaultValue( oErr:operation, "?" ), ;
         "sin excepcion", "EXC" )
   END
RETURN

// ============================================================
// Send() devuelve .T. cuando el write subyacente tiene exito
// ============================================================
STATIC PROCEDURE _B8_SendOk( hCtx )

   LOCAL oMock := THixB8MockIO():New()
   LOCAL oConn := THixWsConn():New( oMock, "127.0.0.1" )
   LOCAL lRet

   oMock:lWriteOk := .T.
   lRet := oConn:Send( "hola" )

   HixTU_Check( hCtx, lRet == .T., ;
      "B8.1 Send() devuelve .T. cuando Write OK", .T., lRet )
   HixTU_Check( hCtx, oMock:nWriteCalls == 1, ;
      "B8.1 Write llamado exactamente una vez", 1, oMock:nWriteCalls )
   HixTU_Check( hCtx, ! Empty( oMock:cLastWritten ), ;
      "B8.1 payload del frame no vacio", ".T.", ! Empty( oMock:cLastWritten ) )

RETURN

// ============================================================
// Send() devuelve .F. cuando el write subyacente falla (peer caido)
// ============================================================
STATIC PROCEDURE _B8_SendWriteFails( hCtx )

   LOCAL oMock := THixB8MockIO():New()
   LOCAL oConn := THixWsConn():New( oMock, "127.0.0.1" )
   LOCAL lRet

   oMock:lWriteOk := .F.     // simula peer caido / back-pressure
   lRet := oConn:Send( "hola" )

   HixTU_Check( hCtx, lRet == .F., ;
      "B8.2 Send() propaga .F. cuando Write falla", .F., lRet )
   HixTU_Check( hCtx, oMock:nWriteCalls == 1, ;
      "B8.2 Write intentado una vez aun fallando", 1, oMock:nWriteCalls )

RETURN

// ============================================================
// Send() sobre conexion cerrada devuelve .F. sin tocar oIO
// ============================================================
STATIC PROCEDURE _B8_SendWhenClosed( hCtx )

   LOCAL oMock := THixB8MockIO():New()
   LOCAL oConn := THixWsConn():New( oMock, "127.0.0.1" )
   LOCAL lRet

   oConn:lClosed := .T.
   lRet := oConn:Send( "hola" )

   HixTU_Check( hCtx, lRet == .F., ;
      "B8.3 Send sobre lClosed devuelve .F.", .F., lRet )
   HixTU_Check( hCtx, oMock:nWriteCalls == 0, ;
      "B8.3 Send sobre lClosed no toca oIO", 0, oMock:nWriteCalls )

RETURN

// ============================================================
// Send() tras CLOSE handshake (lClosing) devuelve .F. — B7 + B8
// ============================================================
STATIC PROCEDURE _B8_SendWhenClosing( hCtx )

   LOCAL oMock := THixB8MockIO():New()
   LOCAL oConn := THixWsConn():New( oMock, "127.0.0.1" )
   LOCAL lRet

   oConn:lClosing := .T.
   lRet := oConn:Send( "hola" )

   HixTU_Check( hCtx, lRet == .F., ;
      "B8.4 Send sobre lClosing devuelve .F.", .F., lRet )
   HixTU_Check( hCtx, oMock:nWriteCalls == 0, ;
      "B8.4 Send sobre lClosing no toca oIO", 0, oMock:nWriteCalls )

RETURN

// ============================================================
// SendBinary() devuelve .T./.F. igual que Send()
// ============================================================
STATIC PROCEDURE _B8_SendBinaryOk( hCtx )

   LOCAL oMock := THixB8MockIO():New()
   LOCAL oConn := THixWsConn():New( oMock, "127.0.0.1" )
   LOCAL lRet

   oMock:lWriteOk := .T.
   lRet := oConn:SendBinary( hb_bChar( 0x01 ) + hb_bChar( 0x02 ) + hb_bChar( 0x03 ) )

   HixTU_Check( hCtx, lRet == .T., ;
      "B8.5 SendBinary OK devuelve .T.", .T., lRet )

   oMock:lWriteOk := .F.
   lRet := oConn:SendBinary( "x" )

   HixTU_Check( hCtx, lRet == .F., ;
      "B8.5 SendBinary propaga fallo de Write", .F., lRet )

RETURN

// ============================================================
// SendBinary() tras CLOSE handshake devuelve .F.
// ============================================================
STATIC PROCEDURE _B8_SendBinaryClosing( hCtx )

   LOCAL oMock := THixB8MockIO():New()
   LOCAL oConn := THixWsConn():New( oMock, "127.0.0.1" )
   LOCAL lRet

   oConn:lClosing := .T.
   lRet := oConn:SendBinary( "payload" )

   HixTU_Check( hCtx, lRet == .F., ;
      "B8.6 SendBinary sobre lClosing devuelve .F.", .F., lRet )
   HixTU_Check( hCtx, oMock:nWriteCalls == 0, ;
      "B8.6 SendBinary sobre lClosing no toca oIO", 0, oMock:nWriteCalls )

RETURN

// ============================================================
// Helper HIX_WsSendTimeoutMs — safe aunque la config no este cargada
// ============================================================
STATIC PROCEDURE _B8_TimeoutHelper( hCtx )

   LOCAL n := HIX_WsSendTimeoutMs()

   HixTU_Check( hCtx, HB_ISNUMERIC( n ), ;
      "B8.7 HIX_WsSendTimeoutMs devuelve numero", ".T.", HB_ISNUMERIC( n ) )
   HixTU_Check( hCtx, n >= 0, ;
      "B8.7 timeout >= 0 (0=sin timeout; >0=ms)", ">= 0", n )

RETURN

// ============================================================
// Default de config — pool_ws.send_timeout_ms == 1000
// ============================================================
STATIC PROCEDURE _B8_ConfigDefault( hCtx )

   LOCAL hCfg   := HIX_InitDefault()
   LOCAL hPool

   HixTU_Check( hCtx, HB_ISHASH( hCfg ) .AND. hb_HHasKey( hCfg, "pool_ws" ), ;
      "B8.8 defaults contienen pool_ws", ".T., .T.", ;
      hb_StrFormat( "%1$s, %2$s", HB_ISHASH( hCfg ), ;
                    iif( HB_ISHASH( hCfg ), hb_HHasKey( hCfg, "pool_ws" ), "n/a" ) ) )

   IF HB_ISHASH( hCfg ) .AND. hb_HHasKey( hCfg, "pool_ws" )
      hPool := hCfg[ "pool_ws" ]
      HixTU_Check( hCtx, hb_HHasKey( hPool, "send_timeout_ms" ), ;
         "B8.8 pool_ws.send_timeout_ms declarado", .T., ;
         hb_HHasKey( hPool, "send_timeout_ms" ) )
      HixTU_Check( hCtx, hb_HGetDef( hPool, "send_timeout_ms", 0 ) == 1000, ;
         "B8.8 default send_timeout_ms == 1000", 1000, ;
         hb_HGetDef( hPool, "send_timeout_ms", 0 ) )
   ENDIF

RETURN
