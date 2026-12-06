/*-----------------------------------------------------------
  File ......: hix_test_audit_b10.prg
  Author.....: Charly 9000
  Created....: 2026-11-28
  Description: Regression tests for audit findings B10 and B11 of the
               WebSocket/pool subsystem (v2.5.10):

                 B10 — drain acotado al cerrar el socket.
                       `THixIO:Close` delegaba en un bucle ilimitado que
                       podía ser mantenido indefinidamente por un peer
                       malicioso enviando bytes a goteo. Fix v2.5.8 ya
                       introdujo `HIX_DrainSocket(hSocket)` con tope de
                       bytes (`HIX_DRAIN_MAX_BYTES`) y tiempo
                       (`HIX_DRAIN_MAX_MS`). Este test verifica el guard
                       NIL/Empty, la constante exportada y el early
                       return cuando no hay socket (no cuelga).

                 B11 — clamp defensivo de la seccion pool_ws en la
                       config. Fix v2.5.8 introdujo
                       `HIX_ClampWsConfig(hCfg)` que acota los 4 enteros
                       de pool_ws a rangos sanos (workers [1,512],
                       queue_size [1,4096], ping_interval_s [5,3600],
                       ping_timeout_s [1,300]) con fallback al default
                       cuando el valor no es numerico o es <= 0.

  Usage      : ./app.exe --cli Audit/B10
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_const.ch"
#include "hix_logger.ch"

FUNCTION HIX_TestAuditB10_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   _SafeB10( hCtx, "B10.const",     {|| _B10_Constants(   hCtx ) } )
   _SafeB10( hCtx, "B10.nilguard",  {|| _B10_NilGuard(    hCtx ) } )
   _SafeB10( hCtx, "B10.emptyguard",{|| _B10_EmptyGuard(  hCtx ) } )

   _SafeB10( hCtx, "B11.defaults",  {|| _B11_Defaults(    hCtx ) } )
   _SafeB10( hCtx, "B11.cap",       {|| _B11_CapHigh(     hCtx ) } )
   _SafeB10( hCtx, "B11.floor",     {|| _B11_FloorLow(    hCtx ) } )
   _SafeB10( hCtx, "B11.badtype",   {|| _B11_BadType(     hCtx ) } )
   _SafeB10( hCtx, "B11.zeroneg",   {|| _B11_ZeroNeg(     hCtx ) } )
   _SafeB10( hCtx, "B11.passhash",  {|| _B11_PassthroughHash( hCtx ) } )

   HIX_MetricsClose()

RETURN hCtx

STATIC PROCEDURE _SafeB10( hCtx, cTag, bTest )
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
// B10 — constantes acotadas
// ============================================================
STATIC PROCEDURE _B10_Constants( hCtx )

   HixTU_Check( hCtx, HIX_DRAIN_MAX_BYTES == 65536, ;
      "B10.1 HIX_DRAIN_MAX_BYTES == 64KB", 65536, HIX_DRAIN_MAX_BYTES )

   HixTU_Check( hCtx, HIX_DRAIN_MAX_MS == 1000, ;
      "B10.1 HIX_DRAIN_MAX_MS == 1000ms", 1000, HIX_DRAIN_MAX_MS )

RETURN

// ============================================================
// B10 — HIX_DrainSocket devuelve 0 con NIL (no cuelga)
// ============================================================
STATIC PROCEDURE _B10_NilGuard( hCtx )
   LOCAL tStart := hb_MilliSeconds()
   LOCAL nRet
   LOCAL nElapsed

   nRet := HIX_DrainSocket( NIL )

   nElapsed := hb_MilliSeconds() - tStart

   HixTU_Check( hCtx, nRet == 0, ;
      "B10.2 HIX_DrainSocket(NIL) -> 0", 0, nRet )

   HixTU_Check( hCtx, nElapsed < 100, ;
      "B10.2 guard sin bloqueo (<100 ms)", "<100", nElapsed )
RETURN

// ============================================================
// B10 — HIX_DrainSocket devuelve 0 con string vacio
// ============================================================
STATIC PROCEDURE _B10_EmptyGuard( hCtx )
   LOCAL nRet := HIX_DrainSocket( "" )
   HixTU_Check( hCtx, nRet == 0, ;
      "B10.3 HIX_DrainSocket(Empty) -> 0", 0, nRet )
RETURN

// ============================================================
// B11 — defaults
// ============================================================
STATIC PROCEDURE _B11_Defaults( hCtx )
   LOCAL hCfg := { => }
   HIX_ClampWsConfig( hCfg )

   // Los defaults de pool_ws dependen del build; verificamos solo que
   // queden dentro de los rangos sanos.
   HixTU_Check( hCtx, hCfg[ "workers" ] >= 1 .AND. hCfg[ "workers" ] <= 512, ;
      "B11.1 workers default en [1,512]", "[1,512]", hCfg[ "workers" ] )

   HixTU_Check( hCtx, hCfg[ "queue_size" ] >= 1 .AND. hCfg[ "queue_size" ] <= 4096, ;
      "B11.1 queue_size default en [1,4096]", "[1,4096]", hCfg[ "queue_size" ] )

   HixTU_Check( hCtx, ;
      hCfg[ "ping_interval_s" ] >= 5 .AND. hCfg[ "ping_interval_s" ] <= 3600, ;
      "B11.1 ping_interval_s default en [5,3600]", "[5,3600]", hCfg[ "ping_interval_s" ] )

   HixTU_Check( hCtx, ;
      hCfg[ "ping_timeout_s" ] >= 1 .AND. hCfg[ "ping_timeout_s" ] <= 300, ;
      "B11.1 ping_timeout_s default en [1,300]", "[1,300]", hCfg[ "ping_timeout_s" ] )
RETURN

// ============================================================
// B11 — clamp al techo
// ============================================================
STATIC PROCEDURE _B11_CapHigh( hCtx )
   LOCAL hCfg := { "workers"         => 99999, ;
                   "queue_size"      => 999999, ;
                   "ping_interval_s" => 999999, ;
                   "ping_timeout_s"  => 999999  }
   HIX_ClampWsConfig( hCfg )

   HixTU_Check( hCtx, hCfg[ "workers" ] == 512, ;
      "B11.2 workers 99999 -> cap 512", 512, hCfg[ "workers" ] )
   HixTU_Check( hCtx, hCfg[ "queue_size" ] == 4096, ;
      "B11.2 queue_size 999999 -> cap 4096", 4096, hCfg[ "queue_size" ] )
   HixTU_Check( hCtx, hCfg[ "ping_interval_s" ] == 3600, ;
      "B11.2 ping_interval_s 999999 -> cap 3600", 3600, hCfg[ "ping_interval_s" ] )
   HixTU_Check( hCtx, hCfg[ "ping_timeout_s" ] == 300, ;
      "B11.2 ping_timeout_s 999999 -> cap 300", 300, hCfg[ "ping_timeout_s" ] )
RETURN

// ============================================================
// B11 — clamp al suelo (valores > 0 pero bajo el minimo)
// ============================================================
STATIC PROCEDURE _B11_FloorLow( hCtx )
   LOCAL hCfg := { "workers"         => 1, ;
                   "queue_size"      => 1, ;
                   "ping_interval_s" => 1, ;
                   "ping_timeout_s"  => 1   }
   HIX_ClampWsConfig( hCfg )

   // workers [1,512] — 1 es valido, no se eleva
   HixTU_Check( hCtx, hCfg[ "workers" ] == 1, ;
      "B11.3 workers 1 -> mantiene (min=1)", 1, hCfg[ "workers" ] )
   HixTU_Check( hCtx, hCfg[ "queue_size" ] == 1, ;
      "B11.3 queue_size 1 -> mantiene", 1, hCfg[ "queue_size" ] )

   // ping_interval_s [5,3600] — 1 queda por debajo del min
   HixTU_Check( hCtx, hCfg[ "ping_interval_s" ] == 5, ;
      "B11.3 ping_interval_s 1 -> floor 5", 5, hCfg[ "ping_interval_s" ] )

   HixTU_Check( hCtx, hCfg[ "ping_timeout_s" ] == 1, ;
      "B11.3 ping_timeout_s 1 -> mantiene (min=1)", 1, hCfg[ "ping_timeout_s" ] )
RETURN

// ============================================================
// B11 — tipo invalido -> fallback a default
// ============================================================
STATIC PROCEDURE _B11_BadType( hCtx )
   LOCAL hCfg := { "workers"         => "abc", ;
                   "queue_size"      => NIL, ;
                   "ping_interval_s" => .T., ;
                   "ping_timeout_s"  => "x"   }
   HIX_ClampWsConfig( hCfg )

   // Los valores no-numericos se reemplazan por los defaults. No
   // asumimos un valor concreto (depende del build) — basta con que
   // quede en el rango sano.
   HixTU_Check( hCtx, hCfg[ "workers" ] >= 1 .AND. hCfg[ "workers" ] <= 512, ;
      "B11.4 workers=string -> default valido", "[1,512]", hCfg[ "workers" ] )
   HixTU_Check( hCtx, hCfg[ "queue_size" ] >= 1 .AND. hCfg[ "queue_size" ] <= 4096, ;
      "B11.4 queue_size=NIL -> default valido", "[1,4096]", hCfg[ "queue_size" ] )
   HixTU_Check( hCtx, ;
      hCfg[ "ping_interval_s" ] >= 5 .AND. hCfg[ "ping_interval_s" ] <= 3600, ;
      "B11.4 ping_interval_s=logical -> default valido", ;
      "[5,3600]", hCfg[ "ping_interval_s" ] )
   HixTU_Check( hCtx, ;
      hCfg[ "ping_timeout_s" ] >= 1 .AND. hCfg[ "ping_timeout_s" ] <= 300, ;
      "B11.4 ping_timeout_s=string -> default valido", ;
      "[1,300]", hCfg[ "ping_timeout_s" ] )
RETURN

// ============================================================
// B11 — cero o negativo -> fallback a default
// ============================================================
STATIC PROCEDURE _B11_ZeroNeg( hCtx )
   LOCAL hCfg := { "workers"         => 0, ;
                   "queue_size"      => -100, ;
                   "ping_interval_s" => 0, ;
                   "ping_timeout_s"  => -5    }
   HIX_ClampWsConfig( hCfg )

   HixTU_Check( hCtx, hCfg[ "workers" ] >= 1, ;
      "B11.5 workers=0 -> default (>=1)", ">=1", hCfg[ "workers" ] )
   HixTU_Check( hCtx, hCfg[ "queue_size" ] >= 1, ;
      "B11.5 queue_size=-100 -> default (>=1)", ">=1", hCfg[ "queue_size" ] )
   HixTU_Check( hCtx, hCfg[ "ping_interval_s" ] >= 5, ;
      "B11.5 ping_interval_s=0 -> default (>=5)", ">=5", hCfg[ "ping_interval_s" ] )
   HixTU_Check( hCtx, hCfg[ "ping_timeout_s" ] >= 1, ;
      "B11.5 ping_timeout_s=-5 -> default (>=1)", ">=1", hCfg[ "ping_timeout_s" ] )
RETURN

// ============================================================
// B11 — passthrough si no es hash
// ============================================================
STATIC PROCEDURE _B11_PassthroughHash( hCtx )
   LOCAL uRet

   uRet := HIX_ClampWsConfig( NIL )
   HixTU_Check( hCtx, uRet == NIL, ;
      "B11.6 passthrough NIL", "NIL", ValType( uRet ) )

   uRet := HIX_ClampWsConfig( "not a hash" )
   HixTU_Check( hCtx, uRet == "not a hash", ;
      "B11.6 passthrough string", "not a hash", uRet )
RETURN
