/*-----------------------------------------------------------
  File ......: hix_test_audit_e13.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding E13 — "Canales
               SSE/LongPoll crecen sin GC y sin cap".

               Fix v2.5.43:
                 - hix_sse.prg / hix_longpoll.prg: caps s_nSse/LpMax*
                   enforced bajo bus lock (atomic check-and-insert).
                 - Register rechaza (NIL / "overcap") cuando se supera
                   el cap de canales o de subs/waiters por canal.
                 - Unregister hace hb_hDel del canal cuando queda vacio
                   (evita leak de claves si un atacante alterna
                   channel=X_$(rand) con 1M peticiones).
                 - Setters/getters publicos: HIX_SseMaxChannelsSet/Get,
                   HIX_SseMaxSubsPerChannelSet/Get, HIX_SseChannelsActive;
                   analogos para LongPoll.

               Este test valida:
                 - GC: tras unregister de la ultima conn, el canal
                   desaparece de s_hBus (HIX_*ChannelsActive decrementa).
                 - Cap de canales SSE: al llegar al cap, register devuelve
                   NIL y no suma canal.
                 - Cap de subs por canal SSE: al llegar al cap, register
                   devuelve NIL (canal existe, slot rechazado).
                 - Cap de waiters por canal LongPoll: _HixLpWait devuelve
                   { .F., NIL, "overcap" } sin bloquear.
                 - Setters/getters round-trip.

  Usage      : ./app.exe --cli Audit/E13
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_const.ch"
#include "hix_logger.ch"

CLASS _E13StubIO
   METHOD Write( cData )  INLINE .T.
   METHOD Close()         INLINE NIL
ENDCLASS


FUNCTION HIX_TestAuditE13_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   _SafeE13( hCtx, "E13.sse.getset",         {|| _E13_SseGetSet(      hCtx ) } )
   _SafeE13( hCtx, "E13.sse.gc.empty",       {|| _E13_SseGcEmpty(     hCtx ) } )
   _SafeE13( hCtx, "E13.sse.cap.channels",   {|| _E13_SseCapChannels( hCtx ) } )
   _SafeE13( hCtx, "E13.sse.cap.subs",       {|| _E13_SseCapSubs(     hCtx ) } )
   _SafeE13( hCtx, "E13.lp.getset",          {|| _E13_LpGetSet(       hCtx ) } )
   _SafeE13( hCtx, "E13.lp.cap.waiters",     {|| _E13_LpCapWaiters(   hCtx ) } )

   HIX_MetricsClose()

RETURN hCtx


STATIC PROCEDURE _SafeE13( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


// ---------- SSE ----------

STATIC PROCEDURE _E13_SseGetSet( hCtx )
   LOCAL nChSave   := HIX_SseMaxChannelsGet()
   LOCAL nSubsSave := HIX_SseMaxSubsPerChannelGet()

   HIX_SseMaxChannelsSet( 7 )
   HixTU_Check( hCtx, HIX_SseMaxChannelsGet() == 7, ;
      "E13: SseMaxChannelsSet/Get round-trip", 7, HIX_SseMaxChannelsGet() )

   HIX_SseMaxSubsPerChannelSet( 11 )
   HixTU_Check( hCtx, HIX_SseMaxSubsPerChannelGet() == 11, ;
      "E13: SseMaxSubsPerChannelSet/Get round-trip", 11, HIX_SseMaxSubsPerChannelGet() )

   // Restaurar
   HIX_SseMaxChannelsSet( nChSave )
   HIX_SseMaxSubsPerChannelSet( nSubsSave )
RETURN

STATIC PROCEDURE _E13_SseGcEmpty( hCtx )
   LOCAL oConn
   LOCAL nBefore := HIX_SseChannelsActive()

   oConn := _HixSseRegister( _E13StubIO():New(), "e13_gc_channel", 0 )
   HixTU_Check( hCtx, oConn != NIL, ;
      "E13: register OK bajo cap", "oConn", iif( oConn == NIL, "NIL", "ok" ) )

   HixTU_Check( hCtx, HIX_SseChannelsActive() == nBefore + 1, ;
      "E13: register +1 canal activo", nBefore + 1, HIX_SseChannelsActive() )

   _HixSseUnregister( oConn )

   HixTU_Check( hCtx, HIX_SseChannelsActive() == nBefore, ;
      "E13: unregister de la ultima conn GC canal (hb_hDel)", nBefore, HIX_SseChannelsActive() )

   HixTU_Check( hCtx, HIX_SseCount( "e13_gc_channel" ) == 0, ;
      "E13: canal GC'd -> count=0", 0, HIX_SseCount( "e13_gc_channel" ) )
RETURN

STATIC PROCEDURE _E13_SseCapChannels( hCtx )
   LOCAL aConns   := {}
   LOCAL nChSave  := HIX_SseMaxChannelsGet()
   LOCAL nActive  := HIX_SseChannelsActive()
   LOCAL oConn, oBlocked, i

   // Cap = canales activos + 2. Llenamos 2 nuevos canales y el 3o rebota.
   HIX_SseMaxChannelsSet( nActive + 2 )

   FOR i := 1 TO 2
      oConn := _HixSseRegister( _E13StubIO():New(), "e13_cap_ch_" + hb_NToS( i ), 0 )
      IF oConn != NIL ; AAdd( aConns, oConn ) ; ENDIF
   NEXT

   HixTU_Check( hCtx, Len( aConns ) == 2, ;
      "E13: 2 canales nuevos bajo cap OK", 2, Len( aConns ) )

   oBlocked := _HixSseRegister( _E13StubIO():New(), "e13_cap_ch_overflow", 0 )
   HixTU_Check( hCtx, oBlocked == NIL, ;
      "E13: canal #N+1 supera cap -> NIL", "NIL", iif( oBlocked == NIL, "NIL", "oConn" ) )

   HixTU_Check( hCtx, HIX_SseCount( "e13_cap_ch_overflow" ) == 0, ;
      "E13: canal rechazado NO queda en bus", 0, HIX_SseCount( "e13_cap_ch_overflow" ) )

   // Cleanup
   FOR i := 1 TO Len( aConns )
      _HixSseUnregister( aConns[ i ] )
   NEXT
   HIX_SseMaxChannelsSet( nChSave )
RETURN

STATIC PROCEDURE _E13_SseCapSubs( hCtx )
   LOCAL aConns     := {}
   LOCAL nSubsSave  := HIX_SseMaxSubsPerChannelGet()
   LOCAL oConn, oBlocked, i

   HIX_SseMaxSubsPerChannelSet( 3 )

   FOR i := 1 TO 3
      oConn := _HixSseRegister( _E13StubIO():New(), "e13_cap_subs", 0 )
      IF oConn != NIL ; AAdd( aConns, oConn ) ; ENDIF
   NEXT

   HixTU_Check( hCtx, Len( aConns ) == 3, ;
      "E13: 3 subs bajo cap OK", 3, Len( aConns ) )

   oBlocked := _HixSseRegister( _E13StubIO():New(), "e13_cap_subs", 0 )
   HixTU_Check( hCtx, oBlocked == NIL, ;
      "E13: sub #4 supera cap por canal -> NIL", "NIL", iif( oBlocked == NIL, "NIL", "oConn" ) )

   HixTU_Check( hCtx, HIX_SseCount( "e13_cap_subs" ) == 3, ;
      "E13: cap por canal mantiene N=cap, no agrega", 3, HIX_SseCount( "e13_cap_subs" ) )

   // Cleanup
   FOR i := 1 TO Len( aConns )
      _HixSseUnregister( aConns[ i ] )
   NEXT
   HIX_SseMaxSubsPerChannelSet( nSubsSave )
RETURN


// ---------- LongPoll ----------

STATIC PROCEDURE _E13_LpGetSet( hCtx )
   LOCAL nChSave := HIX_LpMaxChannelsGet()
   LOCAL nWSave  := HIX_LpMaxWaitersPerChannelGet()

   HIX_LpMaxChannelsSet( 5 )
   HixTU_Check( hCtx, HIX_LpMaxChannelsGet() == 5, ;
      "E13: LpMaxChannelsSet/Get round-trip", 5, HIX_LpMaxChannelsGet() )

   HIX_LpMaxWaitersPerChannelSet( 9 )
   HixTU_Check( hCtx, HIX_LpMaxWaitersPerChannelGet() == 9, ;
      "E13: LpMaxWaitersPerChannelSet/Get round-trip", 9, HIX_LpMaxWaitersPerChannelGet() )

   HIX_LpMaxChannelsSet( nChSave )
   HIX_LpMaxWaitersPerChannelSet( nWSave )
RETURN

STATIC PROCEDURE _E13_LpCapWaiters( hCtx )
   LOCAL nWSave := HIX_LpMaxWaitersPerChannelGet()
   LOCAL hBg, aResult

   // Cap = 1 waiter/canal: primer waiter se registra, segundo rebota overcap.
   HIX_LpMaxWaitersPerChannelSet( 1 )

   // Lanzar un waiter en thread separado (timeout 2s) para que ocupe el slot.
   hBg := hb_threadStart( {|| _HixLpWait( "e13_cap_lp", 2 ) } )

   // Dar tiempo al thread a registrarse en el bus.
   hb_idleSleep( 0.2 )

   // Desde el main: segundo wait debe volver overcap inmediatamente.
   aResult := _HixLpWait( "e13_cap_lp", 1 )

   HixTU_Check( hCtx, Len( aResult ) >= 3 .AND. aResult[ 3 ] == "overcap", ;
      "E13: 2o waiter sobre cap=1 -> { .F., NIL, 'overcap' }", ;
      "overcap", "len=" + hb_NToS( Len( aResult ) ) + " flag=" + ;
         iif( Len( aResult ) >= 3, hb_CStr( aResult[ 3 ] ), "<2-elem>" ) )

   HixTU_Check( hCtx, ! aResult[ 1 ], ;
      "E13: overcap marca lGot=.F.", .F., aResult[ 1 ] )

   // Esperar que el thread background acabe (2s timeout).
   hb_threadJoin( hBg )

   HIX_LpMaxWaitersPerChannelSet( nWSave )
RETURN
