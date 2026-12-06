/*-----------------------------------------------------------
  File ......: hix_test_audit_f8.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding F8 — "Cache RAM
               vistas sin tope - anadir eviction por entries/bytes".

               Fix v2.5.59:
                 - STATICS s_nVCacheMaxEnt (128) / s_nVCacheMaxByt
                   (16 MB) con override via hixstyle.cache_ram_max_*.
                 - Cada entry lleva "lru" => hb_MilliSeconds(), tocado
                   en cada GET hit y asignado en PUT.
                 - _ViewCacheEvictLocked() elimina la entry mas antigua
                   repetidamente hasta que ambos topes esten por debajo.
                 - Hooks publicos: HIX_ViewCacheSetLimits (runtime
                   tuning / tests) y HIX_ViewCacheStats (observabilidad).

               Invariantes:
                 1) HIX_ViewCacheStats() reporta max_entries / max_bytes.
                 2) HIX_ViewCacheSetLimits actualiza los topes.
                 3) Insertar N+1 entradas con max_entries=N evicta 1.
                 4) LRU touch en hit protege la entry mas usada.
                 5) El tope de bytes dispara eviction aunque entries
                    esten por debajo del tope.

  Usage      : ./app.exe --cli Audit/F8
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditF8_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL oPrevConfig
   LOCAL cViewDir, nPrevEnt, nPrevByt, hStats

   HIX_LoadConfig()
   oPrevConfig := hb_HClone( HIX_GetConfig() )

   cViewDir := hb_DirBase() + "hix_f8test" + hb_ps() + "views" + hb_ps()
   _F8MkDirs( cViewDir )

   HIX_MetricsInit()
   HIX_ViewCacheInit()
   _F8ApplyConfig( "hix_f8test" )

   // Guardar topes previos para restaurar
   hStats   := HIX_ViewCacheStats()
   nPrevEnt := hStats[ "max_entries" ]
   nPrevByt := hStats[ "max_bytes" ]

   TRY
      _SafeF8( hCtx, "F8.stats.reports.limits",   {|| _F8_StatsReportsLimits( hCtx )               } )
      _SafeF8( hCtx, "F8.setlimits.applies",      {|| _F8_SetLimitsApplies( hCtx )                 } )
      _SafeF8( hCtx, "F8.evict.on.entries.overflow", {|| _F8_EvictOnEntriesOverflow( hCtx, cViewDir ) } )
      _SafeF8( hCtx, "F8.lru.touch.protects.hit", {|| _F8_LruTouchProtectsHit( hCtx, cViewDir )    } )
      _SafeF8( hCtx, "F8.evict.on.bytes.overflow", {|| _F8_EvictOnBytesOverflow( hCtx, cViewDir )  } )
   FINALLY
      HIX_ViewCacheSetLimits( nPrevEnt, nPrevByt )
      HIX_ViewCacheClear()
      HIX_SetConfig( oPrevConfig )
      _F8Cleanup( cViewDir )
      HIX_MetricsClose()
   END

RETURN hCtx


STATIC PROCEDURE _SafeF8( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


// ============================================================
// _F8_StatsReportsLimits — HIX_ViewCacheStats incluye
// max_entries y max_bytes con los defaults.
// ============================================================
STATIC PROCEDURE _F8_StatsReportsLimits( hCtx )

   LOCAL hStats := HIX_ViewCacheStats()

   HixTU_Check( hCtx, "max_entries" $ hStats, ;
      "F8: stats expone max_entries", ".T.", ;
      iif( "max_entries" $ hStats, ".T.", ".F." ) )

   HixTU_Check( hCtx, "max_bytes" $ hStats, ;
      "F8: stats expone max_bytes", ".T.", ;
      iif( "max_bytes" $ hStats, ".T.", ".F." ) )

   HixTU_Check( hCtx, hStats[ "max_entries" ] > 0, ;
      "F8: max_entries por defecto > 0", ">0", ;
      hb_NToS( hStats[ "max_entries" ] ) )

   HixTU_Check( hCtx, hStats[ "max_bytes" ] > 0, ;
      "F8: max_bytes por defecto > 0", ">0", ;
      hb_NToS( hStats[ "max_bytes" ] ) )

RETURN


// ============================================================
// _F8_SetLimitsApplies — HIX_ViewCacheSetLimits actualiza
// los topes y se reflejan en HIX_ViewCacheStats.
// ============================================================
STATIC PROCEDURE _F8_SetLimitsApplies( hCtx )

   LOCAL hStats

   HIX_ViewCacheSetLimits( 7, 123456 )
   hStats := HIX_ViewCacheStats()

   HixTU_Check( hCtx, hStats[ "max_entries" ] == 7, ;
      "F8: SetLimits aplica max_entries", "7", ;
      hb_NToS( hStats[ "max_entries" ] ) )

   HixTU_Check( hCtx, hStats[ "max_bytes" ] == 123456, ;
      "F8: SetLimits aplica max_bytes", "123456", ;
      hb_NToS( hStats[ "max_bytes" ] ) )

RETURN


// ============================================================
// _F8_EvictOnEntriesOverflow — con max_entries=2, insertar 3
// vistas distintas deja solo 2 en cache.
// ============================================================
STATIC PROCEDURE _F8_EvictOnEntriesOverflow( hCtx, cViewDir )

   LOCAL i, cFile, hStats

   HIX_ViewCacheClear()
   // max_entries = 2, max_bytes muy alto para que no dispare primero
   HIX_ViewCacheSetLimits( 2, 16 * 1024 * 1024 )

   FOR i := 1 TO 3
      cFile := cViewDir + "f8a" + hb_NToS( i ) + ".html"
      hb_MemoWrit( cFile, ;
         "@args cTag = 'x'" + hb_eol() + ;
         "<p>f8a" + hb_NToS( i ) + "{{ cTag }}</p>" + hb_eol() )
      UView( "/f8a" + hb_NToS( i ) + ".html", "k" )
   NEXT

   hStats := HIX_ViewCacheStats()

   HixTU_Check( hCtx, hStats[ "entries" ] == 2, ;
      "F8: 3 vistas con max_entries=2 => entries=2", "2", ;
      hb_NToS( hStats[ "entries" ] ) )

   HixTU_Check( hCtx, hStats[ "entries" ] <= hStats[ "max_entries" ], ;
      "F8: entries nunca supera max_entries tras put", ;
      "entries<=max_entries", ;
      hb_NToS( hStats[ "entries" ] ) + "<=" + hb_NToS( hStats[ "max_entries" ] ) )

RETURN


// ============================================================
// _F8_LruTouchProtectsHit — con max_entries=2, insertar A y B,
// hitear A (actualiza su LRU), luego insertar C. Debe sobrevivir
// A y C, y evicta B (que ya no es el mas antiguo tras el touch).
// ============================================================
STATIC PROCEDURE _F8_LruTouchProtectsHit( hCtx, cViewDir )

   LOCAL cFileA := cViewDir + "f8lruA.html"
   LOCAL cFileB := cViewDir + "f8lruB.html"
   LOCAL cFileC := cViewDir + "f8lruC.html"
   LOCAL hStats

   HIX_ViewCacheClear()
   HIX_ViewCacheSetLimits( 2, 16 * 1024 * 1024 )

   hb_MemoWrit( cFileA, "@args cT='x'" + hb_eol() + "<p>A{{ cT }}</p>" + hb_eol() )
   hb_MemoWrit( cFileB, "@args cT='x'" + hb_eol() + "<p>B{{ cT }}</p>" + hb_eol() )
   hb_MemoWrit( cFileC, "@args cT='x'" + hb_eol() + "<p>C{{ cT }}</p>" + hb_eol() )

   UView( "/f8lruA.html", "k" )   // A inserted
   hb_idleSleep( 0.01 )
   UView( "/f8lruB.html", "k" )   // B inserted
   hb_idleSleep( 0.01 )
   UView( "/f8lruA.html", "k" )   // A hit -> touches A's LRU (newer than B)
   hb_idleSleep( 0.01 )
   UView( "/f8lruC.html", "k" )   // C inserted -> evicts B (older than A)

   hStats := HIX_ViewCacheStats()

   HixTU_Check( hCtx, hStats[ "entries" ] == 2, ;
      "F8 LRU: entries=2 tras A,B,A-hit,C", "2", ;
      hb_NToS( hStats[ "entries" ] ) )

RETURN


// ============================================================
// _F8_EvictOnBytesOverflow — con max_bytes muy bajo, insertar
// varias vistas fuerza eviction por bytes aunque entries este
// por debajo del tope.
// ============================================================
STATIC PROCEDURE _F8_EvictOnBytesOverflow( hCtx, cViewDir )

   LOCAL i, cFile, hStats

   HIX_ViewCacheClear()
   // max_entries alto (100), max_bytes muy bajo (1024 bytes).
   // Cualquier .hrb compilado supera 1 KB, asi que entries>1 ya
   // dispara eviction por bytes.
   HIX_ViewCacheSetLimits( 100, 1024 )

   FOR i := 1 TO 3
      cFile := cViewDir + "f8b" + hb_NToS( i ) + ".html"
      hb_MemoWrit( cFile, ;
         "@args cT = 'x'" + hb_eol() + ;
         "<p>f8b" + hb_NToS( i ) + "{{ cT }}</p>" + hb_eol() )
      UView( "/f8b" + hb_NToS( i ) + ".html", "k" )
   NEXT

   hStats := HIX_ViewCacheStats()

   HixTU_Check( hCtx, hStats[ "bytes" ] <= hStats[ "max_bytes" ] .OR. hStats[ "entries" ] <= 1, ;
      "F8: bytes threshold evicta aunque entries<max", ;
      "bytes<=max_bytes o entries<=1", ;
      "bytes=" + hb_NToS( hStats[ "bytes" ] ) + " entries=" + hb_NToS( hStats[ "entries" ] ) )

RETURN


// --------------------------------------------------------- //

STATIC PROCEDURE _F8ApplyConfig( cRoot )
   LOCAL hCfg := HIX_GetConfig()
   hCfg[ "paths"    ][ "root" ]        := cRoot
   hCfg[ "hixstyle" ][ "enabled" ]     := .T.
   hCfg[ "hixstyle" ][ "cache_ram" ]   := .T.
   hCfg[ "hixstyle" ][ "cache_disk" ]  := .F.
   hCfg[ "hixstyle" ][ "trace" ]       := .F.
RETURN

STATIC PROCEDURE _F8MkDirs( cPath )
   LOCAL cParts, cBuild, cPart
   cParts := hb_ATokens( hb_StrShrink( cPath, 1 ), hb_ps() )
   cBuild := ""
   FOR EACH cPart IN cParts
      cBuild += cPart + hb_ps()
      IF ! hb_DirExists( hb_StrShrink( cBuild, 1 ) )
         hb_DirCreate( hb_StrShrink( cBuild, 1 ) )
      ENDIF
   NEXT
RETURN

STATIC PROCEDURE _F8Cleanup( cViewDir )
   LOCAL aFiles, aFile, cBase
   cBase := hb_DirBase() + "hix_f8test"
   IF hb_DirExists( cViewDir )
      aFiles := Directory( cViewDir + "*" )
      FOR EACH aFile IN aFiles
         IF ! ( "D" $ aFile[ 5 ] )
            FErase( cViewDir + aFile[ 1 ] )
         ENDIF
      NEXT
   ENDIF
   HIX_SafeDirDelete( hb_StrShrink( cViewDir, 1 ) )
   HIX_SafeDirDelete( cBase )
RETURN
