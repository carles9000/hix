/*-----------------------------------------------------------
  File ......: hix_test_audit_d9.prg
  Author.....: Charly 9000
  Created....: 2026-11-28
  Description: Regression test for audit findings D9 (zombie
               registry GC) y D10 (freno 503 permanente).

               D10 antes: HIX_ZombieCount contaba todo ZOMBIE,
                  incluso zombies colgados hace horas. >= 10
                  zombies dejaba el freno 503 activado para
                  siempre -- un DoS trivial contra el server.

               D9 antes: HIX_ZombiePurge existia pero nadie lo
                  llamaba. DEAD y ZOMBIE antiguos se acumulaban
                  en el hash hasta OOM.

               Fix v2.5.24:
                  HIX_ZombieScan (llamado desde Count) hace scan
                  lazy que:
                    - promociona ZOMBIE > 120s a STUCK (no cuenta)
                    - purga DEAD > 300s
                    - purga STUCK > 3600s
                    - cap duro 500 entradas (drop STUCK antiguos)

  Usage      : ./app.exe --cli Audit/D9
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditD9_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _SafeD9( hCtx, "D10.stuck.not.counted",   {|| _D10_StuckNotCounted(  hCtx ) } )
      _SafeD9( hCtx, "D10.freno.recovers",      {|| _D10_FrenoRecovers(    hCtx ) } )
      _SafeD9( hCtx, "D9.dead.purge",           {|| _D9_DeadPurge(         hCtx ) } )
      _SafeD9( hCtx, "D9.stuck.purge",          {|| _D9_StuckPurge(        hCtx ) } )
      _SafeD9( hCtx, "D9.cap.max.entries",      {|| _D9_CapMaxEntries(     hCtx ) } )
   FINALLY
   END

   HIX_MetricsClose()

RETURN hCtx


STATIC PROCEDURE _SafeD9( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      HIX_ZombieDebugReset()
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   FINALLY
      HIX_ZombieDebugReset()
   END

RETURN


// D10.stuck.not.counted — 12 zombies, los primeros 10 son viejos
// (>120s). Antes del fix: Count=12 → freno 503 disparado.
// Después del fix: Count=2 (solo jóvenes), freno libre.
STATIC PROCEDURE _D10_StuckNotCounted( hCtx )

   LOCAL i, nID, nYoung, hScan

   // 12 zombies, los primeros 10 marcados como viejos (born hace 200s)
   FOR i := 1 TO 12
      nID := HIX_ZombieAdd( "/slow" + hb_NToS( i ) + ".prg", 1000 )
      IF i <= 10
         HIX_ZombieDebugAge( nID, 200 )   // 200s en el pasado
      ENDIF
   NEXT

   hScan  := HIX_ZombieScan()
   nYoung := hScan[ "young" ]

   HixTU_Check( hCtx, nYoung == 2, ;
      "D10: young zombies (> umbral se promocionan a STUCK)", ;
      "2", hb_NToS( nYoung ) )

   HixTU_Check( hCtx, hScan[ "stuck" ] == 10, ;
      "D10: stuck count refleja viejos promocionados", ;
      "10", hb_NToS( hScan[ "stuck" ] ) )

   // HIX_ZombieCount() == young → freno 503 (>= 10) NO se dispara
   HixTU_Check( hCtx, HIX_ZombieCount() == 2, ;
      "D10: HIX_ZombieCount devuelve solo young", ;
      "2", hb_NToS( HIX_ZombieCount() ) )

   HixTU_Check( hCtx, ! HIX_ZombieOverload( 10 ), ;
      "D10: Overload(10) .F. cuando solo hay 2 jovenes", ;
      ".F.", iif( HIX_ZombieOverload( 10 ), ".T.", ".F." ) )

RETURN


// D10.freno.recovers — simulamos que el server tuvo 15 timeouts
// hace rato y ahora llegan 3 nuevos. Antes: Count=18, freno activo
// para siempre. Después: 15 → STUCK, Count=3, freno libre.
STATIC PROCEDURE _D10_FrenoRecovers( hCtx )

   LOCAL i, nID

   // 15 zombies viejos (simulando ataque DoS hace 5 min)
   FOR i := 1 TO 15
      nID := HIX_ZombieAdd( "/dos" + hb_NToS( i ) + ".prg", 500 )
      HIX_ZombieDebugAge( nID, 300 )    // 5 min
   NEXT

   // Server sigue vivo. Llegan 3 requests legítimos que también
   // timeoutean (son lentas pero recientes).
   FOR i := 1 TO 3
      HIX_ZombieAdd( "/recent" + hb_NToS( i ) + ".prg", 500 )
   NEXT

   HixTU_Check( hCtx, HIX_ZombieCount() == 3, ;
      "D10: tras ataque + requests legitimas, Count=jovenes solo", ;
      "3", hb_NToS( HIX_ZombieCount() ) )

   HixTU_Check( hCtx, ! HIX_ZombieOverload( 10 ), ;
      "D10: freno 503 NO se activa tras stuck old zombies", ;
      ".F.", iif( HIX_ZombieOverload( 10 ), ".T.", ".F." ) )

RETURN


// D9.dead.purge — DEAD > 300s se eliminan del registro.
STATIC PROCEDURE _D9_DeadPurge( hCtx )

   LOCAL nID, hScan

   nID := HIX_ZombieAdd( "/finished.prg", 500 )
   HIX_ZombieDead( nID )
   HIX_ZombieDebugAge( nID, 400 )    // DEAD hace 400s

   hScan := HIX_ZombieScan()

   HixTU_Check( hCtx, hScan[ "purged" ] == 1, ;
      "D9: DEAD antiguo purged", ;
      "1", hb_NToS( hScan[ "purged" ] ) )

   HixTU_Check( hCtx, hScan[ "dead" ] == 0, ;
      "D9: tras purge, dead counter = 0", ;
      "0", hb_NToS( hScan[ "dead" ] ) )

RETURN


// D9.stuck.purge — STUCK > 3600s se eliminan. Un zombie que llevaba
// 1h vivo sin morir se descarta del registro para liberar memoria.
STATIC PROCEDURE _D9_StuckPurge( hCtx )

   LOCAL nID, hScan

   nID := HIX_ZombieAdd( "/forever.prg", 500 )
   HIX_ZombieDebugAge( nID, 4000 )     // nacido hace 4000s

   // Primer scan: promociona ZOMBIE → STUCK (y como pasa de 3600s
   // también, se purga en el mismo pase si el clasificador detecta
   // STUCK > tPurgeS; pero como entra como ZOMBIE se promociona a
   // STUCK y no se purga hasta el siguiente scan).
   hScan := HIX_ZombieScan()
   hScan := HIX_ZombieScan()

   HixTU_Check( hCtx, hScan[ "purged" ] == 1, ;
      "D9: STUCK antiguo purged en segundo scan", ;
      "1", hb_NToS( hScan[ "purged" ] ) )

RETURN


// D9.cap.max.entries — > 500 entradas → drop STUCK más antiguos.
// Simulamos 520 STUCKs, el cap debe tirar al menos 20.
STATIC PROCEDURE _D9_CapMaxEntries( hCtx )

   LOCAL i, nID, hScan
   LOCAL nBefore

   // 520 zombies, todos viejos para que se promocionen a STUCK.
   FOR i := 1 TO 520
      nID := HIX_ZombieAdd( "/cap" + hb_NToS( i ) + ".prg", 500 )
      HIX_ZombieDebugAge( nID, 200 )
   NEXT

   // Primer scan: promociona todos a STUCK y aplica cap
   nBefore := 520
   hScan   := HIX_ZombieScan()

   HixTU_Check( hCtx, hScan[ "purged" ] >= 20, ;
      "D9: cap excedido (520 > 500) drop STUCK antiguos", ;
      ">=20", hb_NToS( hScan[ "purged" ] ) )

   HixTU_Check( hCtx, Len( HIX_ZombieReport() ) <= 500, ;
      "D9: tras cap, registro <= 500 entradas", ;
      "<=500", hb_NToS( Len( HIX_ZombieReport() ) ) )

RETURN
