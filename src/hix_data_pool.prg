/*-----------------------------------------------------------
  File ......: hix_data_pool.prg
  Author.....: Charly 9000
  Created....: 2026-07-23
  Version....: 1.0.0
  Description: Named in-memory data pools with per-pool mutex.
               Each pool is an independent thread-safe key-value
               store accessible from any HRB without STATIC
               isolation issues.

               Two operation layers:
                 - Atomic (locked internally): HIX_PoolSet/Get/Del/Has/Keys/Size
                 - Batch (manual lock):        HIX_PoolLock + HIX_Pool*Raw + HIX_PoolUnlock

               IMPORTANT: never call atomic ops while holding the
               pool lock -- use *Raw variants inside the batch block.

  Usage      : HIX_PoolCreate( "tokens" )
               HIX_PoolSet( "tokens", cKey, hEntry )
               hEntry := HIX_PoolGet( "tokens", cKey, NIL )
               HIX_PoolDel( "tokens", cKey )

               // Batch (atomic block):
               HIX_PoolLock( "tokens" )
               aKeys := HIX_PoolKeysRaw( "tokens" )
               FOR EACH cK IN aKeys
                  hEntry := HIX_PoolGetRaw( "tokens", cK )
                  // ... mutate ...
                  HIX_PoolSetRaw( "tokens", cK, hEntry )
               NEXT
               HIX_PoolUnlock( "tokens" )
  License....: This Source Code Form is subject to the terms of the
               Mozilla Public License, v. 2.0. (https://mozilla.org/MPL/2.0/).
               Copyright (c) 2026 Carles Aubia Floresví - HIX Server Project
 -----------------------------------------------------------*/

#INCLUDE "hix_logger.ch"

STATIC s_hPools := NIL
STATIC s_mtxMgr := NIL

//  [G9] Thread-local map of locked pools: cPoolName → mtx handle.
//  HIX_PoolLock caches the mtx here so HIX_PoolUnlock can release
//  it even if another thread Destroyed the pool while we held it.
THREAD STATIC t_hHeld := NIL


// ============================================================
// _HixDataPoolBoot -- [G9] init-once. INIT PROCEDUREs are run
// serially before Main() so s_mtxMgr/s_hPools can never race.
// Keeping _PoolMgrInit() below as a no-op for callers that
// pre-dated this change (idempotent + cheap).
// ============================================================
INIT PROCEDURE _HixDataPoolBoot()
   s_hPools := { => }
   s_mtxMgr := hb_mutexCreate()
RETURN


STATIC PROCEDURE _PoolMgrInit()
   //  [G9] Defense in depth: if the INIT didn't run (e.g. the
   //  module is called before INIT ordering completes in a
   //  dynamic .hrb load), create the mutex once. hb_mutexCreate
   //  itself is thread-safe to call; the race window on the first
   //  assignment is harmless since we only read/write pointers.
   IF s_mtxMgr == NIL
      s_hPools := { => }
      s_mtxMgr := hb_mutexCreate()
   ENDIF
RETURN


// ============================================================
// HIX_PoolCreate -- create a named pool (idempotent).
// [A3.4.9] nMaxSize: limite de entries (0 = sin limite, default).
// ============================================================
FUNCTION HIX_PoolCreate( cName, nMaxSize )

   _PoolMgrInit()

   hb_default( @nMaxSize, 0 )

   hb_mutexLock( s_mtxMgr )
   IF ! hb_HHasKey( s_hPools, cName )
      s_hPools[ cName ] := { "data" => { => }, "mtx" => hb_mutexCreate(), "max" => nMaxSize }
   ENDIF
   hb_mutexUnlock( s_mtxMgr )

RETURN NIL


// ============================================================
// HIX_PoolDestroy -- remove a named pool and release resources.
// [G9] Two-phase:
//   1. Under s_mtxMgr: remove from map and capture mtx ref.
//      New callers of _PoolEntry(cName) now throw 'not found'.
//   2. Release s_mtxMgr, then lock+unlock the captured mtx to
//      drain any in-flight atomic op / batch. The caller that
//      still holds the pool mtx (via HIX_PoolLock + Raw ops)
//      finishes its work on the now-orphaned hash before we
//      return. The orphan is GC'd when no references remain.
// ============================================================
FUNCTION HIX_PoolDestroy( cName )

   LOCAL hPool
   LOCAL mtx := NIL

   _PoolMgrInit()

   hb_mutexLock( s_mtxMgr )
   hPool := hb_HGetDef( s_hPools, cName, NIL )
   IF hPool != NIL
      hb_HDel( s_hPools, cName )
      mtx := hPool[ "mtx" ]
   ENDIF
   hb_mutexUnlock( s_mtxMgr )

   IF mtx != NIL
      //  Drain: wait for any in-flight operation/batch to finish.
      //  Nothing new can enter (pool is already off the map), so
      //  this acquire is bounded by the worst in-flight caller.
      hb_mutexLock( mtx )
      hb_mutexUnlock( mtx )
   ENDIF

RETURN NIL


// ============================================================
// HIX_PoolExists -- .T. if a pool with this name was created.
// ============================================================
FUNCTION HIX_PoolExists( cName )

   LOCAL lExists

   _PoolMgrInit()

   hb_mutexLock( s_mtxMgr )
   lExists := hb_HHasKey( s_hPools, cName )
   hb_mutexUnlock( s_mtxMgr )

RETURN lExists


// ============================================================
// Atomic ops -- each call acquires and releases the pool mutex.
// ============================================================
FUNCTION HIX_PoolSet( cName, cKey, xValue )

   LOCAL hPool := _PoolEntry( cName )
   LOCAL lOk   := .T.

   hb_mutexLock( hPool[ "mtx" ] )
   // [A3.4.9] Enforce max size: reject NEW keys when pool is full (updates allowed)
   IF hPool[ "max" ] > 0 .AND. ! hb_HHasKey( hPool[ "data" ], cKey ) .AND. ;
         Len( hPool[ "data" ] ) >= hPool[ "max" ]
      lOk := .F.
      le( "HIX_PoolSet: pool '" + hb_CStr( cName ) + "' full (" + hb_NToS( hPool[ "max" ] ) + ")" )
   ELSE
      hPool[ "data" ][ cKey ] := xValue
   ENDIF
   hb_mutexUnlock( hPool[ "mtx" ] )

RETURN lOk


FUNCTION HIX_PoolGet( cName, cKey, xDef )

   LOCAL hPool := _PoolEntry( cName )
   LOCAL xVal

   hb_mutexLock( hPool[ "mtx" ] )
   xVal := hb_HGetDef( hPool[ "data" ], cKey, xDef )
   hb_mutexUnlock( hPool[ "mtx" ] )

RETURN xVal


FUNCTION HIX_PoolDel( cName, cKey )

   LOCAL hPool := _PoolEntry( cName )

   hb_mutexLock( hPool[ "mtx" ] )
   IF hb_HHasKey( hPool[ "data" ], cKey )
      hb_HDel( hPool[ "data" ], cKey )
   ENDIF
   hb_mutexUnlock( hPool[ "mtx" ] )

RETURN NIL


FUNCTION HIX_PoolHas( cName, cKey )

   LOCAL hPool := _PoolEntry( cName )
   LOCAL lHas

   hb_mutexLock( hPool[ "mtx" ] )
   lHas := hb_HHasKey( hPool[ "data" ], cKey )
   hb_mutexUnlock( hPool[ "mtx" ] )

RETURN lHas


FUNCTION HIX_PoolKeys( cName )

   LOCAL hPool := _PoolEntry( cName )
   LOCAL aKeys

   hb_mutexLock( hPool[ "mtx" ] )
   aKeys := hb_HKeys( hPool[ "data" ] )
   hb_mutexUnlock( hPool[ "mtx" ] )

RETURN aKeys


FUNCTION HIX_PoolSize( cName )

   LOCAL hPool := _PoolEntry( cName )
   LOCAL nSize

   hb_mutexLock( hPool[ "mtx" ] )
   nSize := Len( hPool[ "data" ] )
   hb_mutexUnlock( hPool[ "mtx" ] )

RETURN nSize


// ============================================================
// Manual lock -- for multi-step operations that must be atomic.
// Use HIX_Pool*Raw inside the locked block; NEVER atomic ops.
// [A3.4.8] Timeout en segundos (default 30) para evitar bloqueo indefinido.
//          Retorna .T. si se adquirio el lock, .F. si expiro el timeout.
// ============================================================
FUNCTION HIX_PoolLock( cName, nTimeoutSec )

   LOCAL mtx := _PoolEntry( cName )[ "mtx" ]
   LOCAL lOk

   hb_default( @nTimeoutSec, 30 )
   lOk := hb_mutexLock( mtx, nTimeoutSec )

   IF lOk
      //  [G9] Cache the mtx thread-locally so Unlock works even
      //  if another thread Destroys the pool while we hold it.
      IF t_hHeld == NIL
         t_hHeld := { => }
      ENDIF
      t_hHeld[ cName ] := mtx
   ELSE
      le( "HIX_PoolLock: timeout (" + hb_NToS( nTimeoutSec ) + "s) en pool '" + hb_CStr( cName ) + "'" )
   ENDIF

RETURN lOk


FUNCTION HIX_PoolUnlock( cName )

   LOCAL mtx

   //  [G9] Prefer the thread-local cache (survives concurrent Destroy).
   IF t_hHeld != NIL .AND. hb_HHasKey( t_hHeld, cName )
      mtx := t_hHeld[ cName ]
      hb_HDel( t_hHeld, cName )
   ELSE
      mtx := _PoolEntry( cName )[ "mtx" ]
   ENDIF

   hb_mutexUnlock( mtx )

RETURN NIL


// ============================================================
// Raw ops -- no locking; MUST be called under HIX_PoolLock.
// ============================================================
FUNCTION HIX_PoolSetRaw( cName, cKey, xValue )
   LOCAL hPool := _PoolEntry( cName )
   // [A3.4.9] Enforce max size (Raw variant — caller holds lock)
   IF hPool[ "max" ] > 0 .AND. ! hb_HHasKey( hPool[ "data" ], cKey ) .AND. ;
         Len( hPool[ "data" ] ) >= hPool[ "max" ]
      le( "HIX_PoolSetRaw: pool '" + hb_CStr( cName ) + "' full (" + hb_NToS( hPool[ "max" ] ) + ")" )
      RETURN .F.
   ENDIF
   hPool[ "data" ][ cKey ] := xValue
RETURN .T.


FUNCTION HIX_PoolGetRaw( cName, cKey, xDef )
RETURN hb_HGetDef( _PoolEntry( cName )[ "data" ], cKey, xDef )


FUNCTION HIX_PoolDelRaw( cName, cKey )
   LOCAL hData := _PoolEntry( cName )[ "data" ]
   IF hb_HHasKey( hData, cKey )
      hb_HDel( hData, cKey )
   ENDIF
RETURN NIL


FUNCTION HIX_PoolHasRaw( cName, cKey )
RETURN hb_HHasKey( _PoolEntry( cName )[ "data" ], cKey )


FUNCTION HIX_PoolKeysRaw( cName )
RETURN hb_HKeys( _PoolEntry( cName )[ "data" ] )


// ============================================================
// _PoolEntry -- return pool hash; throws 500 if not created.
// ============================================================
STATIC FUNCTION _PoolEntry( cName )

   LOCAL hPool

   _PoolMgrInit()

   hb_mutexLock( s_mtxMgr )
   hPool := hb_HGetDef( s_hPools, cName, NIL )
   hb_mutexUnlock( s_mtxMgr )

   IF hPool == NIL
      HIX_Throw( HIX_NewError( "Pool '" + cName + "' not found. Call HIX_PoolCreate() first.", ;
         "DataPool", 500, "_PoolEntry" ) )
   ENDIF

RETURN hPool
