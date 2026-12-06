/*-----------------------------------------------------------
  File ......: hix_mw_ratelimit.prg
  Author.....: Charly 9000
  Created....: 2026-05-25
  Modified...: 2026-11-27
  Version....: 1.1.0
  Description: Fixed-window rate limiter middleware for HIX.
               Counts requests per IP within a time window and
               rejects excess requests with HTTP 429.
  Usage      : HIX_MwRateLimitSetup( 60, 60 )   // 60 req/min
               oSrv:Use( "HIX_MwRateLimit" )
  Notes      : Web: yes | API: yes (essential for public endpoints)
               [H3 v2.5.17] Buckets separados por nombre +
               GC periódico de IPs muertas.
 -----------------------------------------------------------*/

// ============================================================
// Rate Limiting — sliding window per IP, por bucket.
//
// [H3] Antes: un único hash global `s_hRateData` compartido por
// el limiter global y todos los Factory. Si configurabas un
// limit duro en /login vía Factory y otro general vía Setup,
// ambos sumaban en el mismo counter por IP — los 5 intentos de
// login agotaban la cuota general, o al revés. Además nunca se
// barrían las entradas: una IP visitante única se quedaba viva
// en RAM indefinidamente.
//
// Fix: el hash ahora es `{ cBucket => { cIP => {...} } }`.
// Cada limiter recibe un nombre:
//
//   - `HIX_MwRateLimit`               → bucket "global"
//   - `HIX_MwRateLimitFactory(...)`   → bucket autogenerado
//                                        "factory:<max>:<win>"
//     o explícito si se pasa el 3er param cName.
//
// GC: cada `s_nRateGcEvery` accesos (default 256) se barren
// las entradas cuyo `nStart < nNow - 2*nWindow` (ya no aportan
// al sliding). Se puede forzar via `HIX_MwRateLimitGc()`.
// ============================================================

#DEFINE HIX_LOG_MODULE HIX_MOD_ROUTER
#INCLUDE "hix_logger.ch"
#INCLUDE "hix_const.ch"

STATIC s_nRateMax    := 60
STATIC s_nRateWindow := 60
// [H3] hash de buckets: { cBucket => { cIP => { nCount, nStart, nPrev } } }
STATIC s_hBuckets    := NIL
STATIC s_mtxRate     := NIL
// [H3] contador de accesos para GC amortizado
STATIC s_nAccessCnt  := 0
STATIC s_nRateGcEvery := 256

// INIT PROCEDURE — inicializa mutex antes de cualquier worker (B1.R5).
INIT PROCEDURE _HixRateLimitGlobalInit()
   s_mtxRate   := hb_mutexCreate()
   s_hBuckets  := { => }
RETURN

// ============================================================
// HIX_MwRateLimitSetup — set global max requests and window.
// Call before oSrv:Start().
// ============================================================
PROCEDURE HIX_MwRateLimitSetup( nMax, nWindowSecs )

   IF ValType( nMax        ) == "N" .AND. nMax        > 0 ; s_nRateMax    := nMax        ; ENDIF

   IF ValType( nWindowSecs ) == "N" .AND. nWindowSecs > 0 ; s_nRateWindow := nWindowSecs ; ENDIF

   IF s_hBuckets == NIL ; s_hBuckets := { => } ; ENDIF
   // Reset solo del bucket global para no tirar factores en caliente.
   s_hBuckets[ "global" ] := { => }

RETURN

// ============================================================
// HIX_MwRateLimit — applies the global rate limit.
// ============================================================
FUNCTION HIX_MwRateLimit( oCtx )

   IF s_hBuckets == NIL ; s_hBuckets := { => } ; ENDIF

RETURN _HixMwRateLimitRun( oCtx, s_nRateMax, s_nRateWindow, "global" )

// ============================================================
// HIX_MwRateLimitFactory — per-route rate limit codeblock.
// [H3] cName (opcional) separa el bucket. Si no se pasa se
// autogenera "factory:<max>:<win>" — dos factories con mismos
// parámetros comparten counter (semántica "mismo limiter"); dos
// factories con límites distintos quedan aisladas.
// ============================================================
FUNCTION HIX_MwRateLimitFactory( nMax, nWindowSecs, cName )

   LOCAL cBucket

   IF s_hBuckets == NIL ; s_hBuckets := { => } ; ENDIF

   IF ValType( cName ) == "C" .AND. ! Empty( cName )
      cBucket := cName
   ELSE
      cBucket := "factory:" + hb_NToS( nMax ) + ":" + hb_NToS( nWindowSecs )
   ENDIF

RETURN {| oCtx | _HixMwRateLimitRun( oCtx, nMax, nWindowSecs, cBucket ) }

// ---- private helper ----

STATIC FUNCTION _HixMwRateLimitRun( oCtx, nMax, nWindowSecs, cBucket )

   // [A3.2.3] sliding window counter — evita burst en el boundary.
   // Data: { nCurCount, nWinStart, nPrevCount }
   LOCAL cIP, nNow, aEntry, nCount, nStart, nPrevCount, lAllow
   LOCAL nPrevWeight, nEstimated, hBucket, lRunGc

   cIP  := oCtx:oReq:RealIP()
   nNow := Int( hb_TToSec( hb_DateTime() ) )

   hb_mutexLock( s_mtxRate )

   IF ! hb_HHasKey( s_hBuckets, cBucket )
      s_hBuckets[ cBucket ] := { => }
   ENDIF
   hBucket := s_hBuckets[ cBucket ]

   IF hb_HHasKey( hBucket, cIP )

      aEntry     := hBucket[ cIP ]
      nCount     := aEntry[ 1 ]
      nStart     := aEntry[ 2 ]
      nPrevCount := iif( Len( aEntry ) >= 3, aEntry[ 3 ], 0 )

      IF ( nNow - nStart ) >= nWindowSecs

         // Inicio de nueva ventana — la actual pasa a ser "previa"
         IF ( nNow - nStart ) >= 2 * nWindowSecs
            nPrevCount := 0   // ventana previa ya expiró
         ELSE
            nPrevCount := nCount
         ENDIF
         nCount := 1
         nStart := nNow

      ELSE
         nCount++

      ENDIF

   ELSE
      nCount     := 1
      nStart     := nNow
      nPrevCount := 0

   ENDIF

   nPrevWeight := ( nWindowSecs - ( nNow - nStart ) ) * 1.0 / nWindowSecs
   nEstimated  := Int( nPrevCount * nPrevWeight ) + nCount

   hBucket[ cIP ] := { nCount, nStart, nPrevCount }
   lAllow := ( nEstimated <= nMax )

   // [H3] GC amortizado: cada s_nRateGcEvery llamadas purga
   // entradas muertas del bucket actual.
   s_nAccessCnt++
   lRunGc := ( s_nAccessCnt >= s_nRateGcEvery )
   IF lRunGc
      s_nAccessCnt := 0
      _HixRateLimitGcBucket( hBucket, nNow, nWindowSecs )
   ENDIF

   hb_mutexUnlock( s_mtxRate )

   IF ! lAllow

      HIX_HttpError( oCtx:oReq, 429 )
      oCtx:lHandled := .T.
      RETURN .F.

   ENDIF

   oCtx:hData[ "rate_count" ] := nCount

RETURN .T.

// ============================================================
// [H3] _HixRateLimitGcBucket — elimina entradas cuyo nStart
// está más de 2*nWindow atrás (ya no contribuyen al sliding
// window). Llamado bajo lock del mutex.
// ============================================================
STATIC PROCEDURE _HixRateLimitGcBucket( hBucket, nNow, nWindowSecs )

   LOCAL aDead := {}, cIp, aEntry, nCutoff

   nCutoff := nNow - 2 * nWindowSecs

   FOR EACH aEntry IN hBucket
      IF aEntry[ 2 ] < nCutoff
         AAdd( aDead, aEntry:__enumKey() )
      ENDIF
   NEXT

   FOR EACH cIp IN aDead
      hb_HDel( hBucket, cIp )
   NEXT

RETURN

// ============================================================
// [H3] HIX_MwRateLimitGc — fuerza GC sobre todos los buckets.
// Útil para tests y endpoints de mantenimiento.
// ============================================================
FUNCTION HIX_MwRateLimitGc()

   LOCAL hBucket, nNow, nRemoved := 0, nBefore, nAfter

   IF s_hBuckets == NIL ; RETURN 0 ; ENDIF

   nNow := Int( hb_TToSec( hb_DateTime() ) )

   hb_mutexLock( s_mtxRate )
   FOR EACH hBucket IN s_hBuckets
      nBefore := Len( hBucket )
      _HixRateLimitGcBucket( hBucket, nNow, s_nRateWindow )
      nAfter := Len( hBucket )
      nRemoved += ( nBefore - nAfter )
   NEXT
   hb_mutexUnlock( s_mtxRate )

RETURN nRemoved

// ============================================================
// [H3] HIX_MwRateLimitBuckets — snapshot de nombres de bucket
// activos. Para tests y diagnóstico.
// ============================================================
FUNCTION HIX_MwRateLimitBuckets()

   LOCAL aNames := {}, hBucket

   IF s_hBuckets == NIL ; RETURN aNames ; ENDIF

   hb_mutexLock( s_mtxRate )
   FOR EACH hBucket IN s_hBuckets
      AAdd( aNames, hBucket:__enumKey() )
   NEXT
   hb_mutexUnlock( s_mtxRate )

RETURN aNames

// ============================================================
// [H3] HIX_MwRateLimitBucketSize — cuenta entradas (IPs) vivas
// en un bucket concreto. NIL si el bucket no existe.
// ============================================================
FUNCTION HIX_MwRateLimitBucketSize( cBucket )

   LOCAL nSize

   IF s_hBuckets == NIL ; RETURN NIL ; ENDIF

   hb_mutexLock( s_mtxRate )
   nSize := iif( hb_HHasKey( s_hBuckets, cBucket ), Len( s_hBuckets[ cBucket ] ), NIL )
   hb_mutexUnlock( s_mtxRate )

RETURN nSize

// ============================================================
// [H3] HIX_MwRateLimitClearAllForTest — vacía todos los buckets
// (incluido "global"). Pensado para aislar tests unitarios.
// No usar en producción.
// ============================================================
PROCEDURE HIX_MwRateLimitClearAllForTest()
   IF s_hBuckets == NIL ; s_hBuckets := { => } ; RETURN ; ENDIF
   hb_mutexLock( s_mtxRate )
   s_hBuckets   := { => }
   s_nAccessCnt := 0
   hb_mutexUnlock( s_mtxRate )
RETURN

// ============================================================
// HIX_MwRateLimitConfig -- returns current rate-limit configuration.
// Used by tests and diagnostics.
// ============================================================
FUNCTION HIX_MwRateLimitConfig()
RETURN { ;
   "max"      => s_nRateMax,   ;
   "window_s" => s_nRateWindow }

// [A3.2.3] función pura de la fórmula sliding window — expuesta para tests
// nPrev=contador ventana anterior, nCur=contador ventana actual,
// nElapsed=segundos transcurridos en ventana actual, nWindow=tamaño ventana
FUNCTION HIX_RateLimitEstimate( nPrev, nCur, nElapsed, nWindow )
   LOCAL nPrevWeight := ( nWindow - nElapsed ) * 1.0 / nWindow
RETURN Int( nPrev * nPrevWeight ) + nCur
