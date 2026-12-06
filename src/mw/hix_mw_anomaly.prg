/*-----------------------------------------------------------
  File ......: hix_mw_anomaly.prg
  Author.....: Charly 9000
  Created....: 2026-07-17
  Modified...: 2026-07-17
  Version....: 1.0.0
  Description: Anomaly detector middleware for HIX.
               Counts "suspicious" response codes (default
               401/403/404) per client IP inside a moving
               window. When the count crosses a threshold,
               the IP is banned for a configurable TTL and
               further requests get HTTP 429 with Retry-After.
  Usage      : HIX_MwAnomalySetup( 20, 60, 300 )
               oSrv:AddRouteGet( "priv", "/api/*", bAct, "HIX_MwAnomaly" )
  Notes      : Web: yes | API: yes
 -----------------------------------------------------------*/

// ============================================================
// Anomaly Detector — fail2ban-style temporary ban per IP
//
// Concept:
// A pre-request check middleware consults an in-memory ban list.
// If the request IP is banned, it responds 429 with
// { "error": "temporarily_blocked" } and a Retry-After header.
// A companion post-hook (HIX_AnomalyRecord) is called from the
// HTTP worker AFTER the dispatch: when the response status is
// in the tracked set (default 401/403/404), it increments the
// per-IP counter. When the counter crosses the threshold inside
// the moving window, the IP is added to the ban list with a TTL.
//
// State is in-process memory. In a multi-instance deployment
// each HIX keeps its own counter (same limitation as RateLimit).
//
// Defaults (if Setup is never called):
//   threshold = 20 bad responses
//   window    = 60 seconds
//   ban       = 300 seconds (5 min)
//   tracked   = { 401, 403, 404 }
//
// Use when:
// - Hardening endpoints against credential stuffing
// - Discouraging path/token enumeration
// - Slowing down bots that probe protected surfaces
//
// Web: yes — protect login pages and admin areas
// API: yes — protect authenticated API endpoints
//
// Example — defaults, on protected API surface:
//   oSrv:AddRouteGet( "priv", "/api/*", bAct, "HIX_MwAnomaly" )
//
// Example — strict: 5 bad responses in 30s => ban 10 min:
//   HIX_MwAnomalySetup( 5, 30, 600 )
// ============================================================

#DEFINE HIX_LOG_MODULE HIX_MOD_ROUTER
#INCLUDE "hix_logger.ch"
#INCLUDE "hix_const.ch"

// [H15] Default-off explicito: el detector permanece inactivo hasta
// que el operador llama a `HIX_MwAnomalySetup` (opt-in explícito).
// Se puede setupear sin activar pasando lEnabled=.F. en el 5º param,
// o pausar temporalmente via `HIX_MwAnomalyDisable()` sin perder la
// configuracion ni el estado de bans acumulado.
STATIC s_lEnabled    := .F.
STATIC s_nThreshold  := 20
STATIC s_nWindowSec  := 60
STATIC s_nBanSec     := 300
STATIC s_aTracked    := { 401, 403, 404 }
STATIC s_hCounter    := {=>}       // hCounter[ cIP ] = { count, window_start_ts }
STATIC s_hBans       := {=>}       // hBans[ cIP ] = expires_ts
STATIC s_mtxAnomaly  := NIL

// INIT PROCEDURE — inicializa mutex antes de cualquier worker (B1.R5).
INIT PROCEDURE _HixAnomalyGlobalInit()
   s_mtxAnomaly := hb_mutexCreate()
RETURN

// ============================================================
// HIX_MwAnomalySetup — configure global parameters.
// All args optional (NIL keeps current value).
//
// [H15] Por defecto Setup habilita el detector (lEnabled=.T.).
// Pasando .F. como 5º arg se puede setupear la configuracion sin
// activar el detector — util para preparar params antes de un
// `HIX_MwAnomalyEnable()` manual o para tests de regresion.
// ============================================================
PROCEDURE HIX_MwAnomalySetup( nThr, nWinSec, nBanSec, aTracked, lEnabled )

   LOCAL i, aNewTracked

   hb_default( @lEnabled, .T. )

   // mutex ya inicializado por INIT PROCEDURE _HixAnomalyGlobalInit (B1.R5)

   // [A3.2.4] construir lista nueva en LOCAL antes del lock — no bloquear workers
   // mientras iteramos el array del caller (puede ser largo).
   IF ValType( aTracked ) == "A" .AND. Len( aTracked ) > 0
      aNewTracked := {}
      FOR i := 1 TO Len( aTracked )
         IF ValType( aTracked[ i ] ) == "N"
            AAdd( aNewTracked, aTracked[ i ] )
         ENDIF
      NEXT
   ENDIF

   // Asignar todos los STATICs bajo un único lock — un worker que lea cualquiera
   // de ellos verá valores consistentes (no parciales). Antes: s_nThreshold y
   // compañía se escribían fuera del mutex; s_aTracked tenía race por el reset.
   hb_mutexLock( s_mtxAnomaly )
   IF ValType( nThr    ) == "N" .AND. nThr    > 0 ; s_nThreshold := nThr       ; ENDIF
   IF ValType( nWinSec ) == "N" .AND. nWinSec > 0 ; s_nWindowSec := nWinSec    ; ENDIF
   IF ValType( nBanSec ) == "N" .AND. nBanSec > 0 ; s_nBanSec    := nBanSec    ; ENDIF
   IF aNewTracked != NIL                           ; s_aTracked   := aNewTracked ; ENDIF
   s_hCounter := { => }
   s_hBans    := { => }
   hb_mutexUnlock( s_mtxAnomaly )

   s_lEnabled := lEnabled

RETURN

// ============================================================
// [H15] HIX_MwAnomalyDisable — pausa el detector sin perder
// configuracion ni counters. Un `HIX_MwAnomalyEnable()` posterior
// lo retoma con el mismo estado.
// ============================================================
PROCEDURE HIX_MwAnomalyDisable()
   s_lEnabled := .F.
RETURN

PROCEDURE HIX_MwAnomalyEnable()
   s_lEnabled := .T.
RETURN

// [H15] Test hook — expone estado interno para hix_test_audit_h15.prg.
FUNCTION HIX_MwAnomalyEnabledForTest()
RETURN s_lEnabled

// ============================================================
// HIX_MwAnomaly — pre-check MW: reject banned IPs with 429.
// ============================================================
FUNCTION HIX_MwAnomaly( oCtx )

   LOCAL cIP     := oCtx:oReq:RealIP()
   LOCAL nNow    := _AnomalyNow()
   LOCAL nExpires
   LOCAL nRemain

   IF ! s_lEnabled ; RETURN .T. ; ENDIF
   // mutex ya inicializado por INIT PROCEDURE _HixAnomalyGlobalInit (B1.R5)

   hb_mutexLock( s_mtxAnomaly )

   IF hb_HHasKey( s_hBans, cIP )
      nExpires := s_hBans[ cIP ]
      IF nNow >= nExpires
         hb_HDel( s_hBans, cIP )
      ELSE
         nRemain := nExpires - nNow
         hb_mutexUnlock( s_mtxAnomaly )
         lw( "Anomaly: banned IP " + cIP + " -> 429 (" + hb_NToS( nRemain ) + "s left)" )
         oCtx:oReq:Respond( ;
            hb_jsonEncode( { "error" => "temporarily_blocked" } ), ;
            429, "json", ;
            { "Retry-After" => hb_NToS( nRemain ) } )
         oCtx:lHandled := .T.
         RETURN .F.
      ENDIF
   ENDIF

   hb_mutexUnlock( s_mtxAnomaly )

RETURN .T.

// ============================================================
// HIX_AnomalyRecord — called by the HTTP worker after dispatch.
// If the status is tracked, increment the per-IP counter and,
// if it crosses the threshold inside the window, ban the IP.
// No-op when the detector was never configured.
// ============================================================
PROCEDURE HIX_AnomalyRecord( cIP, nStatus )

   LOCAL aEntry
   LOCAL nNow

   IF ! s_lEnabled ; RETURN ; ENDIF
   IF Empty( cIP ) ; RETURN ; ENDIF

   // mutex ya inicializado por INIT PROCEDURE _HixAnomalyGlobalInit (B1.R5)

   nNow := _AnomalyNow()

   hb_mutexLock( s_mtxAnomaly )

   // [A3.2.4] AScan dentro del lock — s_aTracked se lee con consistencia garantizada
   // (antes: lectura de s_aTracked sin lock podía ver array vacío durante Setup)
   IF AScan( s_aTracked, {| n | n == nStatus } ) == 0
      hb_mutexUnlock( s_mtxAnomaly )
      RETURN
   ENDIF

   IF hb_HHasKey( s_hCounter, cIP )
      aEntry := s_hCounter[ cIP ]
      IF ( nNow - aEntry[ 2 ] ) >= s_nWindowSec
         aEntry := { 1, nNow }
      ELSE
         aEntry[ 1 ]++
      ENDIF
   ELSE
      aEntry := { 1, nNow }
   ENDIF

   s_hCounter[ cIP ] := aEntry

   IF aEntry[ 1 ] >= s_nThreshold
      s_hBans[ cIP ] := nNow + s_nBanSec
      hb_HDel( s_hCounter, cIP )
      lw( "Anomaly: IP " + cIP + " banned for " + hb_NToS( s_nBanSec ) + "s " + ;
          "(" + hb_NToS( aEntry[ 1 ] ) + " bad responses in " + ;
          hb_NToS( s_nWindowSec ) + "s)" )
   ENDIF

   hb_mutexUnlock( s_mtxAnomaly )

RETURN

// ============================================================
// HIX_AnomalyStats — debug/admin snapshot.
// ============================================================
FUNCTION HIX_AnomalyStats()

   LOCAL hStats

   // mutex ya inicializado por INIT PROCEDURE _HixAnomalyGlobalInit (B1.R5)

   hb_mutexLock( s_mtxAnomaly )
   hStats := { ;
      "enabled"     => s_lEnabled, ;
      "threshold"   => s_nThreshold, ;
      "window_sec"  => s_nWindowSec, ;
      "ban_sec"     => s_nBanSec, ;
      "tracked"     => AClone( s_aTracked ), ;
      "banned"      => Len( s_hBans ), ;
      "tracked_ips" => Len( s_hCounter ) ;
   }
   hb_mutexUnlock( s_mtxAnomaly )

RETURN hStats

// ---- private helper ----

STATIC FUNCTION _AnomalyNow()
RETURN Int( hb_TToSec( hb_DateTime() ) )
