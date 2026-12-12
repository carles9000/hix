/*-----------------------------------------------------------
  File ......: hix_test_audit_i.prg
  Author.....: Charly 9000
  Created....: 2026-12-12
  Description: Regression tests for v2.7.0 — config HTTP sincera
               (Instinct 2.6.3 review §#4, deferred from 2.6.4).

               Antes del fix:
                 pool_http.read_timeout_ms / keep_alive / keep_alive_max
                 eran claves declaradas en el schema pero el hot path
                 tenía literales. El operador tocaba hix.json y no pasaba
                 nada.

               Fix v2.7.0:
                 1) HIX_WorkerHTTP cachea las tres claves al arrancar y
                    las pasa por el hot path.
                 2) THixRequest:Read( nTimeout ) honra el timeout del
                    worker en lugar del default HIX_DEFAULT_READ_MS.
                 3) _HixKeepAliveContinue( nReqs, nMax, lEnabled )
                    extraído como helper testable.

  Usage      : ./app.exe --cli Audit/I
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hbsocket.ch"
#include "hix_const.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditI_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _SafeI( hCtx, "I01.read_timeout_param.honored.short",  {|| _I01_ReadTimeoutShort( hCtx ) } )
      _SafeI( hCtx, "I01.read_timeout_param.honored.long",   {|| _I01_ReadTimeoutLong(  hCtx ) } )
      _SafeI( hCtx, "I02.keep_alive_max.honored",            {|| _I02_KeepAliveMax(     hCtx ) } )
      _SafeI( hCtx, "I03.keep_alive_disabled.honored",       {|| _I03_KeepAliveDisabled(hCtx ) } )
   FINALLY
   END

   HIX_MetricsClose()

RETURN hCtx


STATIC PROCEDURE _SafeI( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


// ============================================================
// Par TCP loopback — mismo patron que D17/D11.
// ============================================================
STATIC FUNCTION _MakePair( nPort )

   LOCAL hServer, hClient, hAccepted

   hServer := hb_socketOpen( HB_SOCKET_AF_INET, HB_SOCKET_PT_STREAM )
   hb_socketSetReuseAddr( hServer, .T. )
   hb_socketBind( hServer, { HB_SOCKET_AF_INET, "127.0.0.1", nPort } )
   hb_socketListen( hServer, 1 )

   hClient := hb_socketOpen( HB_SOCKET_AF_INET, HB_SOCKET_PT_STREAM )
   hb_socketConnect( hClient, { HB_SOCKET_AF_INET, "127.0.0.1", nPort }, 2000 )

   hAccepted := hb_socketAccept( hServer, 2000 )

RETURN { hServer, hClient, hAccepted }


// ============================================================
// I01 — THixRequest:Read( nTimeout ) propaga el timeout al oIO.
// Hoy el worker cachea UConfig(pool_http, read_timeout_ms) y
// lo pasa; aquí validamos la plumería: con nTimeout=150ms y un
// peer que no envía nada, Read devuelve en <500ms. Antes del
// fix siempre esperaba HIX_DEFAULT_READ_MS (2000ms).
// ============================================================
STATIC PROCEDURE _I01_ReadTimeoutShort( hCtx )

   LOCAL aPair, oIO, oReq, tStart, nElapsed, lResult

   aPair := _MakePair( 19181 )
   oIO   := THixIO():New( aPair[ 3 ] )
   oReq  := THixRequest():New( oIO, "127.0.0.1", .F. )

   tStart   := hb_MilliSeconds()
   lResult  := oReq:Read( 150 )
   nElapsed := hb_MilliSeconds() - tStart

   HixTU_Check( hCtx, ! lResult, ;
      "I01.short: Read returns .F. on empty socket", ".F.", hb_ValToExp( lResult ) )

   HixTU_Check( hCtx, nElapsed < 1000, ;
      "I01.short: Read(150ms) returns under 1000ms (not default 2000ms)", ;
      "<1000ms", hb_NToS( nElapsed ) + "ms" )

   hb_socketClose( aPair[ 2 ] )
   hb_socketClose( aPair[ 3 ] )
   hb_socketClose( aPair[ 1 ] )

RETURN


// ============================================================
// I01 variante — con nTimeout=800ms Read debe esperar >=500ms
// antes de desistir. Confirma que el param no se ignora.
// ============================================================
STATIC PROCEDURE _I01_ReadTimeoutLong( hCtx )

   LOCAL aPair, oIO, oReq, tStart, nElapsed, lResult

   aPair := _MakePair( 19182 )
   oIO   := THixIO():New( aPair[ 3 ] )
   oReq  := THixRequest():New( oIO, "127.0.0.1", .F. )

   tStart   := hb_MilliSeconds()
   lResult  := oReq:Read( 800 )
   nElapsed := hb_MilliSeconds() - tStart

   HixTU_Check( hCtx, ! lResult, ;
      "I01.long: Read returns .F. on empty socket", ".F.", hb_ValToExp( lResult ) )

   HixTU_Check( hCtx, nElapsed >= 500, ;
      "I01.long: Read(800ms) waits at least 500ms (not sub-default)", ;
      ">=500ms", hb_NToS( nElapsed ) + "ms" )

   hb_socketClose( aPair[ 2 ] )
   hb_socketClose( aPair[ 3 ] )
   hb_socketClose( aPair[ 1 ] )

RETURN


// ============================================================
// I02 — _HixKeepAliveContinue aplica nMax.
// Casos: dentro del cap (sigue), justo en el cap (cierra),
// por encima del cap (cierra).
// ============================================================
STATIC PROCEDURE _I02_KeepAliveMax( hCtx )

   HixTU_Check( hCtx, _HixKeepAliveContinue( 1, 3, .T. ), ;
      "I02: nReqs=1 nMax=3 enabled -> continue", ".T.", ;
      hb_ValToExp( _HixKeepAliveContinue( 1, 3, .T. ) ) )

   HixTU_Check( hCtx, _HixKeepAliveContinue( 2, 3, .T. ), ;
      "I02: nReqs=2 nMax=3 enabled -> continue", ".T.", ;
      hb_ValToExp( _HixKeepAliveContinue( 2, 3, .T. ) ) )

   HixTU_Check( hCtx, ! _HixKeepAliveContinue( 3, 3, .T. ), ;
      "I02: nReqs=3 nMax=3 enabled -> close (cap reached)", ".F.", ;
      hb_ValToExp( _HixKeepAliveContinue( 3, 3, .T. ) ) )

   HixTU_Check( hCtx, ! _HixKeepAliveContinue( 100, 100, .T. ), ;
      "I02: nReqs=100 nMax=100 enabled -> close (prod default)", ".F.", ;
      hb_ValToExp( _HixKeepAliveContinue( 100, 100, .T. ) ) )

   HixTU_Check( hCtx, _HixKeepAliveContinue( 99, 100, .T. ), ;
      "I02: nReqs=99 nMax=100 enabled -> continue", ".T.", ;
      hb_ValToExp( _HixKeepAliveContinue( 99, 100, .T. ) ) )

RETURN


// ============================================================
// I03 — lEnabled=.F. es kill-switch server-side: cierra siempre.
// El operador pone pool_http.keep_alive=.F. para reciclar sockets
// tras cada request (debugging, escenarios con sockets zombie).
// ============================================================
STATIC PROCEDURE _I03_KeepAliveDisabled( hCtx )

   HixTU_Check( hCtx, ! _HixKeepAliveContinue( 1, 100, .F. ), ;
      "I03: nReqs=1 disabled -> close (kill switch)", ".F.", ;
      hb_ValToExp( _HixKeepAliveContinue( 1, 100, .F. ) ) )

   HixTU_Check( hCtx, ! _HixKeepAliveContinue( 1, 1000, .F. ), ;
      "I03: disabled wins over generous nMax", ".F.", ;
      hb_ValToExp( _HixKeepAliveContinue( 1, 1000, .F. ) ) )

RETURN
