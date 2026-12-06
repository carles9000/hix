/*-----------------------------------------------------------
  File ......: hix_test_audit_e12.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding E12 — "Broadcast SSE
               serie con lock: el worker loop iteraba la lista bajo
               `s_hSseMutex` + `oConn:oMutex`, bloqueando lecturas del
               bus durante writes lentos".

               Fix v2.5.42: nueva primitiva HIX_SseBroadcastSnapshot
               que ya devuelve una copia filtrada a conns activas. El
               bus mutex se libera inmediatamente; el loop solo mantiene
               oConn:oMutex per-conn durante el write (correcto para
               evitar frames interleavados con el keep-alive).

               Este test valida los invariantes:
                 - Snapshot devuelve AClone (no es alias del bus)
                 - Solo incluye conns con lActive = .T.
                 - Canal inexistente -> array vacio
                 - El bus permanece intacto tras mutar el snapshot

  Usage      : ./app.exe --cli Audit/E12
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_const.ch"
#include "hix_logger.ch"

CLASS _E12StubIO
   METHOD Write( cData )  INLINE .T.
   METHOD Close()         INLINE NIL
ENDCLASS


FUNCTION HIX_TestAuditE12_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL aRegistered := {}

   HIX_MetricsInit()

   TRY
      _SafeE12( hCtx, "E12.empty.channel",   {|| _E12_Empty(      hCtx ) } )
      _SafeE12( hCtx, "E12.all.active",      {|| _E12_AllActive(  hCtx, @aRegistered ) } )
      _SafeE12( hCtx, "E12.filter.inactive", {|| _E12_Filter(     hCtx, @aRegistered ) } )
      _SafeE12( hCtx, "E12.snapshot.clone",  {|| _E12_Clone(      hCtx, @aRegistered ) } )
   FINALLY
      _E12_Cleanup( aRegistered )
   END

   HIX_MetricsClose()

RETURN hCtx


STATIC PROCEDURE _SafeE12( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


STATIC PROCEDURE _E12_Empty( hCtx )
   LOCAL aSnap := HIX_SseBroadcastSnapshot( "e12_nonexistent_channel" )
   HixTU_Check( hCtx, ValType( aSnap ) == "A" .AND. Len( aSnap ) == 0, ;
      "E12: canal inexistente -> [] vacio", "empty array", ;
      "Len=" + hb_NToS( Len( aSnap ) ) )
RETURN

STATIC PROCEDURE _E12_AllActive( hCtx, aRegistered )
   LOCAL aSnap, oConn1, oConn2, oConn3
   oConn1 := _HixSseRegister( _E12StubIO():New(), "e12_test", 0 )
   oConn2 := _HixSseRegister( _E12StubIO():New(), "e12_test", 0 )
   oConn3 := _HixSseRegister( _E12StubIO():New(), "e12_test", 0 )
   AAdd( aRegistered, oConn1 )
   AAdd( aRegistered, oConn2 )
   AAdd( aRegistered, oConn3 )

   aSnap := HIX_SseBroadcastSnapshot( "e12_test" )
   HixTU_Check( hCtx, Len( aSnap ) == 3, ;
      "E12: 3 conns activas -> snapshot de 3", 3, Len( aSnap ) )
RETURN

STATIC PROCEDURE _E12_Filter( hCtx, aRegistered )
   LOCAL aSnap

   // Flip la segunda conn a inactiva
   aRegistered[ 2 ]:lActive := .F.

   aSnap := HIX_SseBroadcastSnapshot( "e12_test" )
   HixTU_Check( hCtx, Len( aSnap ) == 2, ;
      "E12: 1 inactiva de 3 -> snapshot de 2", 2, Len( aSnap ) )

   // Verificar que ninguna de las devueltas es la inactiva
   HixTU_Check( hCtx, AScan( aSnap, {|o| ! o:lActive } ) == 0, ;
      "E12: snapshot filtrada excluye lActive=.F.", ;
      "sin inactivas", "scan match=" + hb_NToS( AScan( aSnap, {|o| ! o:lActive } ) ) )
RETURN

STATIC PROCEDURE _E12_Clone( hCtx, aRegistered )
   LOCAL aSnap, nBefore
   aSnap   := HIX_SseBroadcastSnapshot( "e12_test" )
   nBefore := HIX_SseCount( "e12_test" )

   // Mutar el snapshot — el bus no debe cambiar
   ASize( aSnap, 0 )

   HixTU_Check( hCtx, HIX_SseCount( "e12_test" ) == nBefore, ;
      "E12: mutar snapshot no afecta al bus", nBefore, HIX_SseCount( "e12_test" ) )
RETURN

STATIC PROCEDURE _E12_Cleanup( aRegistered )
   LOCAL i
   FOR i := 1 TO Len( aRegistered )
      _HixSseUnregister( aRegistered[ i ] )
   NEXT
RETURN
