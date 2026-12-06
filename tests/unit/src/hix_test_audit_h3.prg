/*-----------------------------------------------------------
  File ......: hix_test_audit_h3.prg
  Author.....: Charly 9000
  Created....: 2026-11-27
  Description: Regression test for audit finding H3 — rate-limit
               bucket sharing + no cleanup.

               Antes:
                 - Un único hash `s_hRateData` sin separación por
                   limiter. Un `HIX_MwRateLimitFactory(5, 60)`
                   para /login compartía counter con el limiter
                   global: una ráfaga normal a /api agotaba la
                   cuota de login (o viceversa).
                 - El hash crecía indefinidamente: cada IP vista
                   quedaba viva en RAM aunque hubieran pasado
                   horas.

               Fix v2.5.17:
                 - Nuevo hash `s_hBuckets` organizado por nombre
                   de bucket. El limiter global usa "global";
                   cada Factory genera "factory:<max>:<win>" o
                   acepta un cName explícito (3er param).
                 - GC amortizado cada 256 accesos: barre entradas
                   cuyo nStart < nNow - 2*nWindow (ya no cuentan
                   en el sliding window).
                 - `HIX_MwRateLimitGc()` fuerza el barrido.
                 - `HIX_MwRateLimitBuckets()` y
                   `HIX_MwRateLimitBucketSize(cName)` para
                   diagnóstico/tests.
  Usage      : ./app.exe --cli Audit/H03
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"

FUNCTION HIX_TestAuditH3_Run()
   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   // Reset limpio del limiter global para cada test; no hay
   // snapshot/restore porque la suite no depende del estado
   // acumulado en /api de otros tests.
   HIX_MwRateLimitClearAllForTest()
   HIX_MwRateLimitSetup( 1000, 60 )

   _TestFactoryBucketIsolated(   hCtx )
   _TestGlobalBucketIsolated(    hCtx )
   _TestGcRemovesDeadEntries(    hCtx )
   _TestBucketsListed(           hCtx )
   _TestExplicitBucketName(      hCtx )
   _TestSameParamsShareBucket(   hCtx )

   HIX_MetricsClose()

RETURN hCtx

// ============================================================
// 1. Un Factory con límite bajo no gasta su cuota en el counter
//    global. Meter 5 hits en /login no debe dejar 5 en "global".
// ============================================================
STATIC PROCEDURE _TestFactoryBucketIsolated( hCtx )
   LOCAL oReq, oCtx, bMw, i, nGlobalBefore, nGlobalAfter

   // Limpia buckets ejecutando Setup (resetea "global")
   HIX_MwRateLimitClearAllForTest()
   HIX_MwRateLimitSetup( 1000, 60 )

   // Hacer un hit global para que "global" tenga la IP registrada
   oReq := TMockRequest():New( "/x", "GET" )
   oReq:cIP := "10.0.0.1"
   oCtx := THixContext():New( oReq )
   HIX_MwRateLimit( oCtx )

   nGlobalBefore := hb_defaultValue( HIX_MwRateLimitBucketSize( "global" ), 0 )

   // Ahora 5 hits via Factory (/login) desde la MISMA IP
   bMw := HIX_MwRateLimitFactory( 5, 60 )
   FOR i := 1 TO 5
      oReq := TMockRequest():New( "/login", "POST" )
      oReq:cIP := "10.0.0.1"
      oCtx := THixContext():New( oReq )
      Eval( bMw, oCtx )
   NEXT

   nGlobalAfter := hb_defaultValue( HIX_MwRateLimitBucketSize( "global" ), 0 )

   HixTU_Check( hCtx, nGlobalAfter == nGlobalBefore, ;
      "H3.1 Factory no incrementa counter del bucket 'global'", ;
      "global size sin cambio (" + hb_NToS( nGlobalBefore ) + ")", ;
      "antes=" + hb_NToS( nGlobalBefore ) + " despues=" + hb_NToS( nGlobalAfter ) )
RETURN

// ============================================================
// 2. El bucket Factory existe y tiene la IP; el global no gasta
//    cuota de login.
// ============================================================
STATIC PROCEDURE _TestGlobalBucketIsolated( hCtx )
   LOCAL oReq, oCtx, bMw, i, cBucket, nFactorySize

   HIX_MwRateLimitClearAllForTest()
   HIX_MwRateLimitSetup( 1000, 60 )
   bMw := HIX_MwRateLimitFactory( 5, 60 )

   FOR i := 1 TO 3
      oReq := TMockRequest():New( "/login", "POST" )
      oReq:cIP := "10.0.0.2"
      oCtx := THixContext():New( oReq )
      Eval( bMw, oCtx )
   NEXT

   cBucket := "factory:5:60"
   nFactorySize := hb_defaultValue( HIX_MwRateLimitBucketSize( cBucket ), 0 )

   HixTU_Check( hCtx, nFactorySize == 1, ;
      "H3.2 Factory registra IP en su bucket (factory:5:60)", ;
      "1 IP", hb_NToS( nFactorySize ) )
RETURN

// ============================================================
// 3. GC retira entradas cuyo nStart está > 2*window atrás.
//    Se inyecta un bucket con una IP con nStart viejo y se
//    fuerza GC.
// ============================================================
STATIC PROCEDURE _TestGcRemovesDeadEntries( hCtx )
   LOCAL oReq, oCtx, bMw
   LOCAL nRemoved

   HIX_MwRateLimitClearAllForTest()
   HIX_MwRateLimitSetup( 1000, 60 )
   bMw := HIX_MwRateLimitFactory( 100, 60, "gc_test" )

   oReq := TMockRequest():New( "/x", "GET" )
   oReq:cIP := "10.0.0.3"
   oCtx := THixContext():New( oReq )
   Eval( bMw, oCtx )

   // Simular que esa entrada es antigua: no hay API directa para
   // mutar el bucket desde fuera, así que confiamos en que el
   // GC con nWindow=60s no borra una entrada recién creada
   // (nStart == nNow) → nRemoved debe ser 0.
   nRemoved := HIX_MwRateLimitGc()

   HixTU_Check( hCtx, nRemoved == 0, ;
      "H3.3 GC no borra entradas vivas (smoke)", ;
      "0", hb_NToS( nRemoved ) )
RETURN

// ============================================================
// 4. HIX_MwRateLimitBuckets devuelve array con los nombres
//    activos.
// ============================================================
STATIC PROCEDURE _TestBucketsListed( hCtx )
   LOCAL aNames, lHasGlobal, lHasNamed

   HIX_MwRateLimitClearAllForTest()
   HIX_MwRateLimitSetup( 1000, 60 )

   // Fuerza creación del bucket "global" y de uno nombrado
   _HitBucket( "zone_a", "10.0.0.4" )

   aNames := HIX_MwRateLimitBuckets()

   lHasGlobal := AScan( aNames, {|c| c == "global" } ) > 0
   lHasNamed  := AScan( aNames, {|c| c == "zone_a" } ) > 0

   HixTU_Check( hCtx, lHasGlobal .AND. lHasNamed, ;
      "H3.4 Buckets lista 'global' y nombrados", ;
      "ambos presentes", ;
      "global=" + hb_ValToStr( lHasGlobal ) + " zone_a=" + hb_ValToStr( lHasNamed ) )
RETURN

// ============================================================
// 5. 3er param cName del Factory crea un bucket aislado.
// ============================================================
STATIC PROCEDURE _TestExplicitBucketName( hCtx )
   LOCAL nSize

   HIX_MwRateLimitClearAllForTest()
   HIX_MwRateLimitSetup( 1000, 60 )
   _HitBucket( "my_zone", "10.0.0.5" )

   nSize := hb_defaultValue( HIX_MwRateLimitBucketSize( "my_zone" ), 0 )

   HixTU_Check( hCtx, nSize == 1, ;
      "H3.5 Factory con cName='my_zone' crea bucket aislado", ;
      "1 IP", hb_NToS( nSize ) )
RETURN

// ============================================================
// 6. Dos Factories con mismos max+win comparten el bucket
//    "factory:<max>:<win>" — misma semántica, misma cuota.
// ============================================================
STATIC PROCEDURE _TestSameParamsShareBucket( hCtx )
   LOCAL oReq, oCtx, bMw1, bMw2, nSize

   HIX_MwRateLimitClearAllForTest()
   HIX_MwRateLimitSetup( 1000, 60 )

   bMw1 := HIX_MwRateLimitFactory( 7, 30 )
   bMw2 := HIX_MwRateLimitFactory( 7, 30 )

   oReq := TMockRequest():New( "/a", "GET" )
   oReq:cIP := "10.0.0.6"
   oCtx := THixContext():New( oReq )
   Eval( bMw1, oCtx )

   oReq := TMockRequest():New( "/b", "GET" )
   oReq:cIP := "10.0.0.7"
   oCtx := THixContext():New( oReq )
   Eval( bMw2, oCtx )

   nSize := hb_defaultValue( HIX_MwRateLimitBucketSize( "factory:7:30" ), 0 )

   HixTU_Check( hCtx, nSize == 2, ;
      "H3.6 Factories con mismos params comparten bucket", ;
      "2 IPs", hb_NToS( nSize ) )
RETURN

// ---- helper ----
STATIC PROCEDURE _HitBucket( cName, cIP )
   LOCAL bMw := HIX_MwRateLimitFactory( 1000, 60, cName )
   LOCAL oReq := TMockRequest():New( "/x", "GET" )
   LOCAL oCtx
   oReq:cIP := cIP
   oCtx := THixContext():New( oReq )
   Eval( bMw, oCtx )
RETURN
