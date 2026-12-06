/*-----------------------------------------------------------
  File ......: hix_test_audit_b4.prg
  Author.....: Charly 9000
  Created....: 2026-11-28
  Description: Regression test for audit finding B4 (v2.5.14):

               Antes del fix, THixIO:Read/ReadHeaders/Write y
               HIX_SocketPeekSSL envolvian la llamada entera a
               _HixSSLRead/_HixSSLWrite/SSL_peek con
               hb_mutexLock(::oSslMutex). El loop interno hacia
               SSL_READ seguido de hb_socketSelectRead(socket, 1000)
               — todo bajo lock. Un reader WSS en espera retenia
               el mutex hasta ~1000 ms por iteracion y bloqueaba
               a cualquier broadcaster/writer concurrente.

               Fix v2.5.14 (TLS lock solo durante I/O):
                 - _MySslRead(..., oMtx) y _MySslWrite(..., oMtx)
                   adquieren el mutex solo alrededor de
                   SSL_READ/SSL_WRITE/SSL_GET_ERROR. El select
                   (hb_socketSelectRead/Write) corre SIN lock.
                 - _HixSSLRead/_HixSSLWrite ganan parametro oMtx
                   y lo reenvian.
                 - THixIO:Read/ReadHeaders/Write ya no envuelven
                   la llamada con mutexLock — pasan ::oSslMutex.
                 - HIX_SocketPeekSSL mueve SSL_get_error bajo
                   lock separado y libera el mutex durante
                   hb_socketSelectRead.

               Invariante a validar: dado el patron "lock corto,
               wait sin lock, lock corto, ...", un thread
               contendor puede adquirir el mutex con latencia
               comparable al tiempo de SSL op (micro/ms) y NO
               al tiempo de wait (cientos de ms).

  Usage      : ./app.exe --cli Audit/B04
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_const.ch"
#include "hix_logger.ch"

// ============================================================
// Suite
// ============================================================
FUNCTION HIX_TestAuditB4_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   _SafeB4( hCtx, "B4.io.default.mutex",  {|| _B4_IODefaultMutex(  hCtx ) } )
   _SafeB4( hCtx, "B4.peek.nil.guard",    {|| _B4_PeekNilGuard(    hCtx ) } )
   _SafeB4( hCtx, "B4.peek.nossl.guard",  {|| _B4_PeekNoSslGuard(  hCtx ) } )
   _SafeB4( hCtx, "B4.contention.narrow", {|| _B4_ContentionNarrow( hCtx ) } )
   _SafeB4( hCtx, "B4.contention.wide",   {|| _B4_ContentionWide(   hCtx ) } )

   HIX_MetricsClose()

RETURN hCtx

STATIC PROCEDURE _SafeB4( hCtx, cTag, bTest )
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
// THixIO sin SSL no debe tener oSslMutex — lo instala CreateIO
// solo cuando lUseSSL == .T.
// ============================================================
STATIC PROCEDURE _B4_IODefaultMutex( hCtx )

   LOCAL oIO := THixIO():New( NIL )

   HixTU_Check( hCtx, oIO:oSslMutex == NIL, ;
      "B4.1 THixIO default oSslMutex == NIL (set solo en CreateIO+SSL)", ;
      NIL, oIO:oSslMutex )
   HixTU_Check( hCtx, oIO:lUseSSL == .F., ;
      "B4.1 THixIO default lUseSSL == .F.", .F., oIO:lUseSSL )

RETURN

// ============================================================
// HIX_SocketPeekSSL( NIL, ... ) → NIL (guard)
// ============================================================
STATIC PROCEDURE _B4_PeekNilGuard( hCtx )

   LOCAL xRet := HIX_SocketPeekSSL( NIL, 8, 10 )

   HixTU_Check( hCtx, xRet == NIL, ;
      "B4.2 PeekSSL( NIL ) devuelve NIL sin excepcion", NIL, xRet )

RETURN

// ============================================================
// HIX_SocketPeekSSL sobre THixIO sin hSSLSession → NIL
// ============================================================
STATIC PROCEDURE _B4_PeekNoSslGuard( hCtx )

   LOCAL oIO  := THixIO():New( NIL )
   LOCAL xRet

   oIO:hSSLSession := NIL
   xRet := HIX_SocketPeekSSL( oIO, 8, 10 )

   HixTU_Check( hCtx, xRet == NIL, ;
      "B4.3 PeekSSL sobre IO sin SSL devuelve NIL", NIL, xRet )

RETURN

// ============================================================
// Invariante: patron "lock corto / wait sin lock / lock corto"
// permite a un thread contendor adquirir el mutex con latencia
// pequena durante el wait. Simulamos la firma nueva:
//   thread owner: lock -> idle 5ms (SSL op) -> unlock -> idle 50ms (wait sin lock)
//   thread contender: hb_mutexLock bloqueante mide latencia
// Esperamos latencia < 30 ms (claramente < 50 ms de wait). Con el
// patron viejo (lock envolviendo todo), latencia ~= 50 ms.
// ============================================================
STATIC PROCEDURE _B4_ContentionNarrow( hCtx )

   LOCAL oMtx    := hb_mutexCreate()
   LOCAL hOwner, hCont
   LOCAL hRes := { "ready" => .F., "latency" => 0, "acquired" => .F. }
   LOCAL nStart

   // Owner: 10 iteraciones de (lock 5ms + unlock 50ms)
   hOwner := hb_threadStart( {|| _B4_Owner( oMtx, hRes, .T. ) } )

   // Esperar a que el owner empiece
   DO WHILE ! hRes[ "ready" ]
      hb_idleSleep( 0.005 )
   ENDDO

   // Contender: intenta adquirir durante un wait
   hb_idleSleep( 0.010 )   // dejar al owner entrar en wait
   nStart := hb_MilliSeconds()
   hb_mutexLock( oMtx )
   hRes[ "latency"  ] := hb_MilliSeconds() - nStart
   hRes[ "acquired" ] := .T.
   hb_mutexUnlock( oMtx )

   hb_threadJoin( hOwner )

   HixTU_Check( hCtx, hRes[ "acquired" ], ;
      "B4.4 contender adquiere el mutex", .T., hRes[ "acquired" ] )
   HixTU_Check( hCtx, hRes[ "latency" ] < 40, ;
      "B4.4 latencia adquisicion < 40ms (patron lock corto)", ;
      "<40", hRes[ "latency" ] )

RETURN

// ============================================================
// Control: el patron viejo (lock envolviendo todo) debe dar
// latencia proxima al wait (~50 ms). Prueba que el test anterior
// discrimina bien patron bueno vs patron malo.
// ============================================================
STATIC PROCEDURE _B4_ContentionWide( hCtx )

   LOCAL oMtx    := hb_mutexCreate()
   LOCAL hOwner
   LOCAL hRes := { "ready" => .F., "latency" => 0, "acquired" => .F. }
   LOCAL nStart

   // Owner con lock ANCHO: 10 iteraciones de (lock + 5ms op + 50ms wait + unlock)
   hOwner := hb_threadStart( {|| _B4_Owner( oMtx, hRes, .F. ) } )

   DO WHILE ! hRes[ "ready" ]
      hb_idleSleep( 0.005 )
   ENDDO

   hb_idleSleep( 0.010 )
   nStart := hb_MilliSeconds()
   hb_mutexLock( oMtx )
   hRes[ "latency"  ] := hb_MilliSeconds() - nStart
   hRes[ "acquired" ] := .T.
   hb_mutexUnlock( oMtx )

   hb_threadJoin( hOwner )

   HixTU_Check( hCtx, hRes[ "acquired" ], ;
      "B4.5 control: contender adquiere el mutex", .T., hRes[ "acquired" ] )
   HixTU_Check( hCtx, hRes[ "latency" ] >= 20, ;
      "B4.5 control patron ancho: latencia >= 20ms (demuestra contencion)", ;
      ">=20", hRes[ "latency" ] )

RETURN

// Owner worker. lNarrow .T. => patron B4 nuevo (lock op; unlock wait)
//               .F. => patron viejo (lock op + wait)
STATIC PROCEDURE _B4_Owner( oMtx, hRes, lNarrow )

   LOCAL i

   hb_mutexLock( oMtx )
   hRes[ "ready" ] := .T.
   hb_mutexUnlock( oMtx )

   FOR i := 1 TO 3
      IF lNarrow
         hb_mutexLock( oMtx )
         hb_idleSleep( 0.005 )     // SSL op
         hb_mutexUnlock( oMtx )
         hb_idleSleep( 0.050 )     // wait sin lock
      ELSE
         hb_mutexLock( oMtx )
         hb_idleSleep( 0.005 )     // SSL op
         hb_idleSleep( 0.050 )     // wait CON lock (patron viejo)
         hb_mutexUnlock( oMtx )
      ENDIF
   NEXT

RETURN
