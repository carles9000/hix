/*-----------------------------------------------------------
  File ......: hix_test_audit_h15.prg
  Author.....: Charly 9000
  Created....: 2026-11-28
  Description: Regression test for audit finding H15 — anomaly
               detector debe estar OFF por defecto y permitir
               pausar/reanudar sin perder configuracion.

               Antes:
                 - `s_lEnabled` ya era `.F.` por defecto, pero
                   `HIX_MwAnomalySetup` siempre activaba el
                   detector y no habia manera de pausarlo sin
                   reiniciar el proceso.

               Fix v2.5.24:
                 (1) Nuevo 5º param `lEnabled` en Setup. Default
                     `.T.` (comportamiento historico); pasar
                     `.F.` permite setupear parametros sin activar.
                 (2) Nuevas APIs `HIX_MwAnomalyDisable()` y
                     `HIX_MwAnomalyEnable()` para pausa/reanuda
                     sin perder counters ni bans.
                 (3) Hook `HIX_MwAnomalyEnabledForTest`.

               Semantica final blindada por este test: sin
               Setup, el middleware es siempre no-op; con Setup
               + lEnabled=.F., el middleware queda inactivo
               aunque la configuracion este cargada.
  Usage      : ./app.exe --cli Audit/H15
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"

FUNCTION HIX_TestAuditH15_Run()
   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_LoadConfig()
   HIX_MetricsInit()

   TRY
      _SafeRun( hCtx, "H15.nop",    {|| _TestMwNoopWithoutSetup( hCtx ) } )
      _SafeRun( hCtx, "H15.setup0", {|| _TestSetupDisabled(      hCtx ) } )
      _SafeRun( hCtx, "H15.setup1", {|| _TestSetupEnabledDefault( hCtx ) } )
      _SafeRun( hCtx, "H15.disable",{|| _TestDisableAfterEnable( hCtx ) } )
      _SafeRun( hCtx, "H15.enable", {|| _TestEnableAfterDisable( hCtx ) } )
      _SafeRun( hCtx, "H15.stats",  {|| _TestStatsReflectsState( hCtx ) } )
   FINALLY
      HIX_MwAnomalyDisable()
   END

   HIX_MetricsClose()

RETURN hCtx

STATIC PROCEDURE _SafeRun( hCtx, cTag, bTest )
   LOCAL oErr
   TRY
      Eval( bTest )
   CATCH oErr
      HixTU_Check( hCtx, .F., ;
         cTag + " exception: " + hb_defaultValue( oErr:description, "?" ) + ;
         " @" + hb_defaultValue( oErr:operation, "?" ), ;
         "sin excepcion", "EXC" )
   END
RETURN

// ============================================================
// 1. Sin Setup, HIX_MwAnomaly siempre retorna .T. (no bloquea)
// ============================================================
STATIC PROCEDURE _TestMwNoopWithoutSetup( hCtx )
   LOCAL oReq, oCtx, lOk

   HIX_MwAnomalyDisable()   // garantizar estado limpio

   oReq := TMockRequest():New( "/x", "GET" )
   oReq:cIP := "10.0.0.99"
   oCtx := THixContext():New( oReq )

   lOk := HIX_MwAnomaly( oCtx )

   HixTU_Check( hCtx, lOk .AND. ! oCtx:lHandled .AND. ! HIX_MwAnomalyEnabledForTest(), ;
      "H15.1 sin Setup/habilitado -> mw no-op (.T., lHandled=.F.)", ;
      "T/F/F", ;
      iif( lOk, "T", "F" ) + "/" + ;
      iif( oCtx:lHandled, "T", "F" ) + "/" + ;
      iif( HIX_MwAnomalyEnabledForTest(), "T", "F" ) )
RETURN

// ============================================================
// 2. Setup con lEnabled=.F. configura params pero no activa
// ============================================================
STATIC PROCEDURE _TestSetupDisabled( hCtx )
   LOCAL hStats

   HIX_MwAnomalySetup( 5, 30, 600, NIL, .F. )

   hStats := HIX_AnomalyStats()
   HixTU_Check( hCtx, ! hStats[ "enabled" ] .AND. hStats[ "threshold" ] == 5, ;
      "H15.2 Setup(...,lEnabled=.F.) aplica params pero enabled=.F.", ;
      "F/5", ;
      iif( hStats[ "enabled" ], "T", "F" ) + "/" + ;
      hb_NToS( hStats[ "threshold" ] ) )
RETURN

// ============================================================
// 3. Setup sin 5º param conserva el comportamiento historico (enabled=.T.)
// ============================================================
STATIC PROCEDURE _TestSetupEnabledDefault( hCtx )
   LOCAL hStats

   HIX_MwAnomalyDisable()
   HIX_MwAnomalySetup( 10, 60, 300 )   // sin 5º param

   hStats := HIX_AnomalyStats()
   HixTU_Check( hCtx, hStats[ "enabled" ], ;
      "H15.3 Setup sin 5º param -> enabled=.T. (compat historica)", ;
      ".T.", iif( hStats[ "enabled" ], "T", "F" ) )
RETURN

// ============================================================
// 4. Disable despues de Setup habilitado -> inactivo
// ============================================================
STATIC PROCEDURE _TestDisableAfterEnable( hCtx )
   HIX_MwAnomalySetup( 10, 60, 300 )
   HIX_MwAnomalyDisable()

   HixTU_Check( hCtx, ! HIX_MwAnomalyEnabledForTest(), ;
      "H15.4 Disable tras Setup -> enabled=.F.", ;
      ".F.", iif( HIX_MwAnomalyEnabledForTest(), "T", "F" ) )
RETURN

// ============================================================
// 5. Enable tras Disable sin perder configuracion
// ============================================================
STATIC PROCEDURE _TestEnableAfterDisable( hCtx )
   LOCAL hStats

   HIX_MwAnomalySetup( 7, 45, 450 )
   HIX_MwAnomalyDisable()
   HIX_MwAnomalyEnable()

   hStats := HIX_AnomalyStats()
   HixTU_Check( hCtx, hStats[ "enabled" ] .AND. hStats[ "threshold" ] == 7, ;
      "H15.5 Enable tras Disable preserva configuracion", ;
      "T/7", ;
      iif( hStats[ "enabled" ], "T", "F" ) + "/" + ;
      hb_NToS( hStats[ "threshold" ] ) )
RETURN

// ============================================================
// 6. Stats refleja el flag enabled
// ============================================================
STATIC PROCEDURE _TestStatsReflectsState( hCtx )
   LOCAL hStats

   HIX_MwAnomalyDisable()
   hStats := HIX_AnomalyStats()

   HixTU_Check( hCtx, hb_HHasKey( hStats, "enabled" ) .AND. ! hStats[ "enabled" ], ;
      "H15.6 Stats[enabled] = .F. tras Disable", ;
      ".F.", iif( hStats[ "enabled" ], "T", "F" ) )
RETURN
