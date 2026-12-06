/*-----------------------------------------------------------
  File ......: hix_view.prg
  Author.....: Carles Aubia Floresvi (Charly 9000)
  Created....: 2026-04-21
  Description: UView() — main view rendering entry point, compiles and
               executes .view.html templates.
  License....: This Source Code Form is subject to the terms of the
               Mozilla Public License, v. 2.0. (https://mozilla.org/MPL/2.0/).
               Copyright (c) 2026 Carles Aubia Floresví - HIX Server Project
 -----------------------------------------------------------*/
#INCLUDE "hix_const.ch"
#INCLUDE "hix_hrb.ch"

// Global view cache: cViewKey -> { "hrb" => oHrb, "mtime" => tMtime,
//                                    "md5"  => cHash, "lru" => nMs }
// [F8] Eviction LRU por max_entries + max_bytes. Tope por defecto
// 128 entradas / 16 MB. Configurable via hixstyle.cache_ram_max_*.
// Sin tope, un atacante puede inflar el cache incrementalmente
// (vistas con nombres variantes, p.ej. :id dinamico) hasta agotar
// RAM del proceso.
STATIC s_hViewCache     := NIL
STATIC s_hViewMtx       := NIL
STATIC s_nVCacheBytes   := 0
STATIC s_nVCacheMaxEnt  := 128
STATIC s_nVCacheMaxByt  := 16777216   // 16 MB

FUNCTION HIX_ViewCacheInit()

   s_hViewCache     := { => }
   s_hViewMtx       := hb_mutexCreate()
   s_nVCacheBytes   := 0
   // [F8] Permitir override desde config si existe. Mantener los
   // defaults si UConfig no responde con un numero > 0.
   s_nVCacheMaxEnt  := _HixViewCacheMaxInt( "cache_ram_max_entries", 128 )
   s_nVCacheMaxByt  := _HixViewCacheMaxInt( "cache_ram_max_bytes", 16777216 )

RETURN NIL

STATIC FUNCTION _HixViewCacheMaxInt( cKey, nDefault )

   LOCAL xVal := UConfig( "hixstyle", cKey, nDefault )

   IF ValType( xVal ) != "N" .OR. xVal <= 0
      RETURN nDefault
   ENDIF

RETURN Int( xVal )

// [F8] Hooks publicos para tests y runtime tuning.
FUNCTION HIX_ViewCacheSetLimits( nMaxEntries, nMaxBytes )

   IF s_hViewMtx == NIL ; RETURN .F. ; ENDIF
   IF ValType( nMaxEntries ) == "N" .AND. nMaxEntries > 0
      s_nVCacheMaxEnt := Int( nMaxEntries )
   ENDIF
   IF ValType( nMaxBytes ) == "N" .AND. nMaxBytes > 0
      s_nVCacheMaxByt := Int( nMaxBytes )
   ENDIF

RETURN .T.

FUNCTION HIX_ViewCacheStats()

   LOCAL hStats

   IF s_hViewMtx == NIL
      RETURN { "entries" => 0, "bytes" => 0, ;
               "max_entries" => s_nVCacheMaxEnt, "max_bytes" => s_nVCacheMaxByt }
   ENDIF

   hb_mutexLock( s_hViewMtx )
   hStats := { "entries"     => Len( s_hViewCache ), ;
               "bytes"       => s_nVCacheBytes, ;
               "max_entries" => s_nVCacheMaxEnt, ;
               "max_bytes"   => s_nVCacheMaxByt }
   hb_mutexUnlock( s_hViewMtx )

RETURN hStats

FUNCTION HIX_ViewCacheClear()

   IF s_hViewMtx != NIL

      hb_mutexLock( s_hViewMtx )
      s_hViewCache   := { => }
      s_nVCacheBytes := 0
      hb_mutexUnlock( s_hViewMtx )
      HIX_MetricSet( HIXM_VCACHE_ENTRIES, 0 )
      HIX_MetricSet( HIXM_VCACHE_BYTES,   0 )

   ENDIF

RETURN NIL

STATIC FUNCTION _ViewCacheGet( cKey, cFile )

   LOCAL hEntry, tNow, tCached, oHrb, nEntries, nBytes, lHit
   LOCAL cMd5Now   // [A4.06] hash de contenido para invalidacion sub-ms

   IF s_hViewMtx == NIL ; RETURN NIL ; ENDIF

   lHit    := .F.
   tNow    := hb_vfTimeGet( cFile )
   // Leer y hashear fuera del lock (I/O pesado)
   cMd5Now := hb_MD5( hb_MemoRead( cFile ) )

   hb_mutexLock( s_hViewMtx )

   IF hb_HHasKey( s_hViewCache, cKey )

      hEntry  := s_hViewCache[ cKey ]
      tCached := hEntry[ "mtime" ]

      // [A4.06] mtime Y md5 deben coincidir: dos writes en el mismo ms
      //         tienen el mismo mtime pero distinto hash de contenido.
      IF tNow == tCached .AND. cMd5Now == hEntry[ "md5" ]

         oHrb := hEntry[ "hrb" ]
         lHit := .T.
         // [F8] Touch LRU timestamp — el hit mueve la entry a "mas reciente".
         hEntry[ "lru" ] := hb_MilliSeconds()
      ELSE
         s_nVCacheBytes -= Len( hEntry[ "hrb" ] )
         hb_HDel( s_hViewCache, cKey )

      ENDIF

   ENDIF

   nEntries := Len( s_hViewCache )
   nBytes   := s_nVCacheBytes
   hb_mutexUnlock( s_hViewMtx )

   IF lHit

      HIX_Metric( HIXM_VCACHE_HITS )
   ELSE
      HIX_Metric( HIXM_VCACHE_MISSES )

   ENDIF

   HIX_MetricSet( HIXM_VCACHE_ENTRIES, nEntries )
   HIX_MetricSet( HIXM_VCACHE_BYTES,   nBytes   )

RETURN oHrb

STATIC FUNCTION _ViewCachePut( cKey, oHrb, cFile )

   LOCAL nEntries, nBytes

   IF s_hViewMtx == NIL ; RETURN NIL ; ENDIF

   hb_mutexLock( s_hViewMtx )
   // [A4.06] Guardar mtime + md5 para invalidacion correcta sub-ms
   // [F8] + timestamp LRU para eviction.
   s_hViewCache[ cKey ] := { "hrb" => oHrb, "mtime" => hb_vfTimeGet( cFile ), ;
                              "md5" => hb_MD5( hb_MemoRead( cFile ) ), ;
                              "lru" => hb_MilliSeconds() }
   s_nVCacheBytes       += Len( oHrb )

   // [F8] Eviction LRU hasta que estemos bajo ambos topes.
   _ViewCacheEvictLocked()

   nEntries := Len( s_hViewCache )
   nBytes   := s_nVCacheBytes
   hb_mutexUnlock( s_hViewMtx )
   HIX_MetricSet( HIXM_VCACHE_ENTRIES, nEntries )
   HIX_MetricSet( HIXM_VCACHE_BYTES,   nBytes   )

RETURN NIL

// [F8] Eviction LRU. DEBE invocarse con s_hViewMtx ya bloqueado.
// Elimina la entry mas antigua (menor "lru") repetidamente hasta
// que ambos topes (entries y bytes) queden por debajo del limite.
// Complejidad O(N) por iteracion — aceptable: evictions son raras
// (solo cuando se sobrepasan topes) y N esta acotado por max_entries.
STATIC FUNCTION _ViewCacheEvictLocked()

   LOCAL cKey, cOldestKey, nOldestLru, aKeys, nI, nLen

   DO WHILE Len( s_hViewCache ) > s_nVCacheMaxEnt .OR. ;
            s_nVCacheBytes      > s_nVCacheMaxByt

      cOldestKey := NIL
      nOldestLru := 0
      aKeys      := hb_HKeys( s_hViewCache )
      nLen       := Len( aKeys )

      FOR nI := 1 TO nLen
         cKey := aKeys[ nI ]
         IF cOldestKey == NIL .OR. s_hViewCache[ cKey ][ "lru" ] < nOldestLru
            cOldestKey := cKey
            nOldestLru := s_hViewCache[ cKey ][ "lru" ]
         ENDIF
      NEXT

      IF cOldestKey == NIL ; EXIT ; ENDIF   // defensiva

      s_nVCacheBytes -= Len( s_hViewCache[ cOldestKey ][ "hrb" ] )
      hb_HDel( s_hViewCache, cOldestKey )
   ENDDO

RETURN NIL

// ------------------------------------------------- //

FUNCTION UView( cView, ... )

   LOCAL cHtml  := ""
   LOCAL oError

   IF procname( 1 ) == "HIX_TEMPLATE"

      HIX_DoErrorView( NIL, 9009, "Sintax error: use @view directive inside a template", NIL, NIL, "hix_view" )
      RETURN NIL

   ENDIF

   TRY

      cHtml := UView_Exec( cView, ... )
   CATCH oError
      HIX_EchoClear()
      HIX_Throw( oError )

   END

RETURN cHtml

// ------------------------------------------------- //

FUNCTION UView_Exec( cView, ... )

   LOCAL cPathView, oView, oError, cHtml, lCache, lDebug, lHixStyle, lStyleCacheRam
   LOCAL oHrbCached, cPhysFile

   lHixStyle      := UConfig( "hixstyle", "enabled",    .F. )
   lCache         := UConfig( "hixstyle", "cache_disk", .T. )
   lDebug         := UConfig( "hixstyle", "trace",      .F. )
   lStyleCacheRam := UConfig( "hixstyle", "cache_ram",  .F. )

   IF lHixStyle

      cPathView := HIX_GetRootAbsolute() + "views/"
   ELSE
      cPathView := hb_dirBase() + HIX_GetRoot()

   ENDIF

   cPathView := hb_DirSepToOS( cPathView )

   IF Left( cView, 1 ) != "/" .AND. Left( cView, 1 ) != "\"

      cView := hb_ps() + cView

   ENDIF

   cView := hb_DirSepToOS( cView )

   // [C7] rechazar traversal + extensiones no-view ANTES de tocar el FS.
   // UView_Exec llega aquí con cView ya con un hb_ps() inicial; HIX_ViewPathSafe
   // normaliza "/" y rechaza .., rutas absolutas, drive letters y extensiones
   // distintas de .html / .view.html.
   IF ! HIX_ViewPathSafe( cView, cPathView )
      HIX_DoErrorView( NIL, 9099, "View path rejected: " + cView, NIL, NIL, "hix_view" )
      RETURN ""
   ENDIF

   TRY

      oView                  := HIX_View_Viewer():New()
      oView:lCache           := lCache
      oView:lDebug           := lDebug
      oView:lStrictMode      := .T.
      oView:llSaveTranspiled := .F.
      oView:SetPathView( cPathView )

      // Global in-memory cache (cache_view = true)

      IF lStyleCacheRam .AND. s_hViewMtx != NIL

         // [F10] Clave = path absoluto (no cView del usuario). Dos
         // montajes con el mismo cView apuntan a ficheros fisicos
         // distintos; usar cView como clave provoca cross-cache.
         cPhysFile    := cPathView + cView
         oHrbCached   := _ViewCacheGet( Lower( cPhysFile ), cPhysFile )

         IF oHrbCached != NIL

            oView:SetHrb( NIL, oHrbCached )
         ELSE
            oView:SetPrg( cView )

         ENDIF

      ELSE
         oView:SetPrg( cView )

      ENDIF

      cHtml := oView:Render( ... )

      IF lStyleCacheRam .AND. s_hViewMtx != NIL .AND. ! Empty( oView:oHrb ) .AND. oHrbCached == NIL

         _ViewCachePut( Lower( cPhysFile ), oView:oHrb, cPhysFile )

      ENDIF

   CATCH oError
      break oError

   END

RETURN cHtml

FUNCTION HIX_PathViews()
RETURN "views"

// ============================================================
// [C7] HIX_ViewPathSafe — rechaza traversal y extensiones no-view.
// Devuelve .T. si cView, concatenado con cBaseDir y normalizado,
// queda bajo cBaseDir y acaba en .view.html (case-insensitive).
// .F. si contiene NUL, si escapa el base dir (via .., rutas
// absolutas, drive letters) o si la extensión no es *.view.html.
// Público para testabilidad directa (test Audit/C07).
// ============================================================
FUNCTION HIX_ViewPathSafe( cView, cBaseDir )

   LOCAL cNorm, aParts, aStack, cPart, i, cFull, cLow

   IF ValType( cView ) != "C" .OR. Empty( cView )
      RETURN .F.
   ENDIF

   IF Chr( 0 ) $ cView
      RETURN .F.
   ENDIF

   // Rechazo defensivo: drive letter (c:\, D:/, ...) es ruta absoluta.
   // Un "/" o "\" líder NO es absoluto — UView_Exec prepone el separador
   // antes de concatenar al base dir; es parte del contrato.
   cNorm := StrTran( cView, "\", "/" )
   IF Len( cNorm ) >= 2 .AND. SubStr( cNorm, 2, 1 ) == ":"
      RETURN .F.
   ENDIF

   // Strip del "/" líder — es el separador añadido por UView_Exec, no
   // una ruta absoluta. Lo volvemos a añadir manualmente al concatenar
   // con el base dir para evitar doble slash y empty leading tokens.
   IF Left( cNorm, 1 ) == "/"
      cNorm := SubStr( cNorm, 2 )
   ENDIF

   // Composición cBaseDir + cNorm — normalizar separadores
   hb_default( @cBaseDir, "" )
   cFull := StrTran( cBaseDir, "\", "/" )
   IF ! Empty( cFull ) .AND. Right( cFull, 1 ) != "/"
      cFull += "/"
   ENDIF
   cFull += cNorm

   // Resolver ".." y "." — rechazar si escapa el base dir
   aParts := hb_ATokens( cFull, "/" )
   aStack := {}
   FOR i := 1 TO Len( aParts )
      cPart := aParts[ i ]
      DO CASE
      CASE cPart == "" .AND. i > 1
         LOOP
      CASE cPart == "."
         LOOP
      CASE cPart == ".."
         IF Len( aStack ) == 0
            RETURN .F.
         ENDIF
         ASize( aStack, Len( aStack ) - 1 )
      OTHERWISE
         AAdd( aStack, cPart )
      ENDCASE
   NEXT

   // Reconstruir y comprobar prefijo contra base dir normalizada
   cFull := ""
   FOR i := 1 TO Len( aStack )
      cFull += aStack[ i ]
      IF i < Len( aStack )
         cFull += "/"
      ENDIF
   NEXT

   cNorm := StrTran( cBaseDir, "\", "/" )
   IF ! Empty( cNorm ) .AND. Right( cNorm, 1 ) != "/"
      cNorm += "/"
   ENDIF

   // Case-insensitive en Windows
   cLow := iif( hb_osIsWinNT(), Lower( cFull + "/" ), cFull + "/" )
   cNorm := iif( hb_osIsWinNT(), Lower( cNorm ),       cNorm )

   IF ! Empty( cNorm ) .AND. Left( cLow, Len( cNorm ) ) != cNorm
      RETURN .F.
   ENDIF

   // Extensión obligatoria .html / .view.html (case-insensitive).
   // ExecuteFile pasa a UView tanto templates .view.html como estáticos
   // .html que el motor transpila. Lo que rechazamos es .prg / .json /
   // .dbf / .ini / .env — cualquier recurso no renderizable como vista.
   IF Len( cFull ) < 5 .OR. ! Lower( Right( cFull, 5 ) ) == ".html"
      RETURN .F.
   ENDIF

RETURN .T.
