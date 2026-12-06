/*-----------------------------------------------------------
  File ......: hix_zombie.prg
  Author.....: Carles Aubia Floresvi (Charly 9000)
  Created....: 2026-05-06
  Description: Zombie thread registry — tracks timed-out HRB threads for
               monitoring and cleanup.
  License....: This Source Code Form is subject to the terms of the
               Mozilla Public License, v. 2.0. (https://mozilla.org/MPL/2.0/).
               Copyright (c) 2026 Carles Aubia Floresví - HIX Server Project
 -----------------------------------------------------------*/
#DEFINE HIX_LOG_MODULE HIX_MOD_DISPATCHER

#INCLUDE "hix_logger.ch"

STATIC s_hZombies := NIL   // hash { nID => aRec }
STATIC s_hMutex   := NIL
STATIC s_nNextID  := 1

// [D9/D10] Umbrales del scan lazy
// Un ZOMBIE más viejo que esto pasa a STUCK y deja de contar para el
// freno 503. El contador alimenta HIX_ZOMBIE_THROTTLE/CRITICAL; si no
// cambiamos de estado, 10 zombies colgados en CPU puro dejarían el
// server rechazando requests para siempre.
#DEFINE HIX_ZOMBIE_STUCK_SECS        120   // D10: ZOMBIE > 2min → STUCK
#DEFINE HIX_ZOMBIE_DEAD_PURGE_SECS   300   // D9:  DEAD > 5min → borrar
#DEFINE HIX_ZOMBIE_STUCK_PURGE_SECS  3600  // D9:  STUCK > 1h → borrar
#DEFINE HIX_ZOMBIE_MAX_ENTRIES       500   // D9:  cap duro total

// Índices del registro
#DEFINE ZB_PATH      1
#DEFINE ZB_START     2
#DEFINE ZB_TIMEOUT   3
#DEFINE ZB_BORN      4
#DEFINE ZB_DEAD      5
#DEFINE ZB_STATUS    6

// ------------------------------------------------------------
FUNCTION HIX_ZombieInit()

   s_hMutex   := hb_mutexCreate()
   s_hZombies := hb_Hash()
   s_nNextID  := 1

RETURN NIL

// ------------------------------------------------------------
// Añadir zombie → retorna nID para pasarlo al hilo
// ------------------------------------------------------------
FUNCTION HIX_ZombieAdd( cPath, nTimeoutMs, tStart )

   LOCAL nID

   hb_default( @tStart, hb_DateTime() )

   hb_mutexLock( s_hMutex )
   nID := s_nNextID++
   s_hZombies[ nID ] := { ;
      cPath,          ;  // ZB_PATH
      tStart,         ;  // ZB_START
      nTimeoutMs,     ;  // ZB_TIMEOUT
      hb_DateTime(),  ;  // ZB_BORN
      NIL,            ;  // ZB_DEAD
      "ZOMBIE"        ;  // ZB_STATUS
      }
   hb_mutexUnlock( s_hMutex )

   lw( "ZOMBIE #" + hb_NToS( nID ) + ;
      " | " + cPath + ;
      " | timeout: " + hb_NToS( nTimeoutMs ) + "ms" )

RETURN nID

// ------------------------------------------------------------
// El zombie terminó → actualizar su entrada en el hash
// ------------------------------------------------------------
FUNCTION HIX_ZombieDead( nID )

   LOCAL aRec, nElapsed

   IF nID == NIL ; RETURN NIL ; ENDIF

   hb_mutexLock( s_hMutex )

   IF hb_HHasKey( s_hZombies, nID )

      aRec                := s_hZombies[ nID ]
      aRec[ ZB_DEAD   ]   := hb_DateTime()
      aRec[ ZB_STATUS ]   := "DEAD"
      nElapsed := ( aRec[ ZB_DEAD ] - aRec[ ZB_START ] ) * 86400000

   ENDIF

   hb_mutexUnlock( s_hMutex )

   IF aRec != NIL

      lw( "ZOMBIE #" + hb_NToS( nID ) + " MUERTO" + ;
         " | " + aRec[ ZB_PATH ] + ;
         " | total: " + hb_NToS( Int( nElapsed ) ) + "ms" )

   ENDIF

RETURN NIL

// ------------------------------------------------------------
// [D9/D10] Scan lazy: clasifica/purga sobre el registro.
//   - ZOMBIE joven      → cuenta en "young" (alimenta el freno 503)
//   - ZOMBIE viejo      → se promociona a STUCK (ya no cuenta)
//   - DEAD / STUCK muy antiguos → se eliminan del hash
//
// Se llama desde HIX_ZombieCount en cada dispatch, así que debe ser
// barato: O(N) sobre el hash con lock corto. N queda acotado por
// HIX_ZOMBIE_MAX_ENTRIES (cap duro al final).
//
// Retorna { "young", "stuck", "dead", "purged" }.
// ------------------------------------------------------------
FUNCTION HIX_ZombieScan()

   LOCAL h          := { "young" => 0, "stuck" => 0, "dead" => 0, "purged" => 0 }
   LOCAL tNow       := hb_DateTime()
   LOCAL tStuck     := tNow - ( HIX_ZOMBIE_STUCK_SECS       / 86400 )
   LOCAL tPurgeD    := tNow - ( HIX_ZOMBIE_DEAD_PURGE_SECS  / 86400 )
   LOCAL tPurgeS    := tNow - ( HIX_ZOMBIE_STUCK_PURGE_SECS / 86400 )
   LOCAL aPurge     := {}
   LOCAL aExtra, i

   IF s_hMutex == NIL ; RETURN h ; ENDIF

   hb_mutexLock( s_hMutex )

   hb_HEval( s_hZombies, {| nID, aRec | _HixZombieClassify( nID, aRec, h, aPurge, tStuck, tPurgeD, tPurgeS ) } )

   // Fase 1: purga las entradas acumuladas (DEAD y STUCK antiguos)
   FOR i := 1 TO Len( aPurge )
      hb_HDel( s_hZombies, aPurge[ i ] )
   NEXT

   // Fase 2: cap duro. Si tras la purga sigue habiendo demasiadas
   // entradas (ataque sostenido, miles de timeouts en poco tiempo),
   // tira los STUCK más viejos. Nunca toca ZOMBIE jóvenes — esos
   // son los que llevan recursos vivos del handler.
   IF Len( s_hZombies ) > HIX_ZOMBIE_MAX_ENTRIES
      aExtra := _HixZombieOldestStuck( Len( s_hZombies ) - HIX_ZOMBIE_MAX_ENTRIES )
      FOR i := 1 TO Len( aExtra )
         hb_HDel( s_hZombies, aExtra[ i ] )
      NEXT
      lw( "ZombieScan: cap " + hb_NToS( HIX_ZOMBIE_MAX_ENTRIES ) + ;
          " excedido, drop " + hb_NToS( Len( aExtra ) ) + " STUCK antiguos" )
      h[ "purged" ] += Len( aExtra )
   ENDIF

   hb_mutexUnlock( s_hMutex )

   h[ "purged" ] += Len( aPurge )

   IF h[ "purged" ] > 0
      ld( "ZombieScan: purged " + hb_NToS( h[ "purged" ] ) + ;
          " (young=" + hb_NToS( h[ "young" ] ) + ;
          " stuck="  + hb_NToS( h[ "stuck" ] ) + ;
          " dead="   + hb_NToS( h[ "dead"  ] ) + ")" )
   ENDIF

RETURN h

STATIC FUNCTION _HixZombieClassify( nID, aRec, h, aPurge, tStuck, tPurgeD, tPurgeS )

   HB_SYMBOL_UNUSED( nID )

   DO CASE
      CASE aRec[ ZB_STATUS ] == "DEAD"
         IF aRec[ ZB_DEAD ] != NIL .AND. aRec[ ZB_DEAD ] <= tPurgeD
            AAdd( aPurge, nID )
         ELSE
            h[ "dead" ]++
         ENDIF

      CASE aRec[ ZB_STATUS ] == "ZOMBIE"
         IF aRec[ ZB_BORN ] <= tStuck
            // [D10] Promoción a STUCK: deja de contar para el freno 503.
            aRec[ ZB_STATUS ] := "STUCK"
            h[ "stuck" ]++
         ELSE
            h[ "young" ]++
         ENDIF

      CASE aRec[ ZB_STATUS ] == "STUCK"
         IF aRec[ ZB_BORN ] <= tPurgeS
            AAdd( aPurge, nID )
         ELSE
            h[ "stuck" ]++
         ENDIF
   ENDCASE

RETURN NIL

STATIC FUNCTION _HixZombieOldestStuck( nTarget )

   LOCAL aAll := {}
   LOCAL aOut := {}
   LOCAL i

   hb_HEval( s_hZombies, {| nID, aRec | iif( aRec[ ZB_STATUS ] == "STUCK", AAdd( aAll, { nID, aRec[ ZB_BORN ] } ), NIL ) } )

   ASort( aAll, , , {| x, y | x[ 2 ] < y[ 2 ] } )

   nTarget := Min( nTarget, Len( aAll ) )
   FOR i := 1 TO nTarget
      AAdd( aOut, aAll[ i ][ 1 ] )
   NEXT

RETURN aOut

// ------------------------------------------------------------
// Contar zombies vivos — solo "young" cuenta para el freno 503.
// Delega en HIX_ZombieScan que además hace housekeeping lazy.
// ------------------------------------------------------------
FUNCTION HIX_ZombieCount()

   LOCAL h := HIX_ZombieScan()

RETURN h[ "young" ]

// ------------------------------------------------------------
FUNCTION HIX_ZombieOverload( nMax )

   hb_default( @nMax, 10 )

RETURN HIX_ZombieCount() >= nMax

// ------------------------------------------------------------
// Reporte completo para /hix/status
// ------------------------------------------------------------
FUNCTION HIX_ZombieReport()

   LOCAL aReport := {}
   LOCAL nElapsed

   hb_mutexLock( s_hMutex )
   hb_HEval( s_hZombies, {| nID, aRec |
   nElapsed := ( hb_DateTime() - aRec[ ZB_START ] ) * 86400000
   AAdd( aReport, { ;
      "id"         => nID, ;
      "path"       => aRec[ ZB_PATH    ], ;
      "status"     => aRec[ ZB_STATUS  ], ;
      "timeout_ms" => aRec[ ZB_TIMEOUT ], ;
      "start"      => hb_TToS( aRec[ ZB_START ] ), ;
      "born"       => hb_TToS( aRec[ ZB_BORN  ] ), ;
      "dead"       => iif( aRec[ ZB_DEAD ] != NIL, ;
      hb_TToS( aRec[ ZB_DEAD ] ), "alive" ), ;
      "elapsed_ms" => Int( nElapsed ) ;
      } )

RETURN NIL
} )
hb_mutexUnlock( s_hMutex )

RETURN aReport

// ------------------------------------------------------------
// Purgar entradas DEAD antiguas (housekeeping legacy, mantenido
// por compatibilidad). HIX_ZombieScan ya hace esto automáticamente
// cada vez que se cuenta — llamar manualmente es idempotente.
// ------------------------------------------------------------
FUNCTION HIX_ZombiePurge( nMaxAgeSecs )

   LOCAL aKeys := {}, i, nPurged := 0
   LOCAL tLimit

   hb_default( @nMaxAgeSecs, 300 )
   tLimit := hb_DateTime() - ( nMaxAgeSecs / 86400 )

   hb_mutexLock( s_hMutex )
   // Recopilar keys a borrar (no modificar el hash mientras se itera)
   hb_HEval( s_hZombies, {| nID, aRec |

   IF aRec[ ZB_STATUS ] == "DEAD" .AND. aRec[ ZB_DEAD ] <= tLimit

      AAdd( aKeys, nID )

   ENDIF

RETURN NIL
} )

FOR i := 1 TO Len( aKeys )

hb_HDel( s_hZombies, aKeys[ i ] )
nPurged++

NEXT

hb_mutexUnlock( s_hMutex )

IF nPurged > 0

ld( "ZombiePurge: " + hb_NToS( nPurged ) + " entradas eliminadas" )

ENDIF

RETURN nPurged

// ------------------------------------------------------------
// [D9/D10 tests] Helper semi-privado: retroceder ZB_BORN de una
// entrada para simular zombies antiguos en tests. NO usar en app.
// ------------------------------------------------------------
FUNCTION HIX_ZombieDebugAge( nID, nAgeSecs )

   LOCAL lOk := .F.
   LOCAL tBack

   IF s_hMutex == NIL ; RETURN .F. ; ENDIF

   tBack := hb_DateTime() - ( nAgeSecs / 86400 )

   hb_mutexLock( s_hMutex )
   IF hb_HHasKey( s_hZombies, nID )
      s_hZombies[ nID ][ ZB_BORN ] := tBack
      IF s_hZombies[ nID ][ ZB_DEAD ] != NIL
         s_hZombies[ nID ][ ZB_DEAD ] := tBack
      ENDIF
      lOk := .T.
   ENDIF
   hb_mutexUnlock( s_hMutex )

RETURN lOk

// ------------------------------------------------------------
// [D9/D10 tests] Resetea el registro completo. Solo para tests.
// ------------------------------------------------------------
FUNCTION HIX_ZombieDebugReset()

   IF s_hMutex == NIL
      HIX_ZombieInit()
      RETURN NIL
   ENDIF

   hb_mutexLock( s_hMutex )
   s_hZombies := hb_Hash()
   s_nNextID  := 1
   hb_mutexUnlock( s_hMutex )

RETURN NIL
