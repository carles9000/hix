/*-----------------------------------------------------------
  File ......: hix_test_audit_b6.prg
  Author.....: Charly 9000
  Created....: 2026-11-28
  Description: Regression test for audit finding B6 (v2.5.11):

               WebSocket handshake previo al fix aceptaba conexiones
               sin limite alguno. Un atacante podia abrir miles de
               sockets WS desde una misma IP (o distribuido) y agotar
               el pool completo — denial of service trivial.

               Fix v2.5.11:
                 - Config pool_ws gana tres claves:
                     max_connections (default 1024 — 0 = sin limite)
                     max_per_ip      (default 64   — 0 = sin limite)
                     max_lifetime_s  (default 3600 — reservado, no
                                      enforced todavia)
                 - API publica:
                     HIX_WsConnReserve( cIP, nMaxTotal, nMaxPerIp ) -> lLogical
                     HIX_WsConnRelease( cIP )
                     HIX_WsConnActive() -> n
                     HIX_WsConnActiveForIp( cIP ) -> n
                     HIX_WsConnResetTracking()   (tests only)
                 - HIX_HandleWSUpgrade llama Reserve antes del handshake;
                   si Reserve devuelve .F. emite 503 y cierra.
                 - Release al terminar el frame loop (y en caso de
                   fallo de handshake).
                 - Operaciones atomicas bajo s_oWsConnMtx.

  Usage      : ./app.exe --cli Audit/B06
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_const.ch"
#include "hix_logger.ch"

FUNCTION HIX_TestAuditB6_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   _SafeB6( hCtx, "B6.reset",      {|| _B6_ResetBaseline(   hCtx ) } )
   _SafeB6( hCtx, "B6.reserve",    {|| _B6_BasicReserve(    hCtx ) } )
   _SafeB6( hCtx, "B6.perip",      {|| _B6_PerIpLimit(      hCtx ) } )
   _SafeB6( hCtx, "B6.total",      {|| _B6_TotalLimit(      hCtx ) } )
   _SafeB6( hCtx, "B6.release",    {|| _B6_ReleaseFlow(     hCtx ) } )
   _SafeB6( hCtx, "B6.zero",       {|| _B6_ZeroMeansNoLimit( hCtx ) } )
   _SafeB6( hCtx, "B6.multiip",    {|| _B6_MultipleIps(     hCtx ) } )
   _SafeB6( hCtx, "B6.config",     {|| _B6_ConfigDefaults(  hCtx ) } )

   HIX_MetricsClose()

RETURN hCtx

STATIC PROCEDURE _SafeB6( hCtx, cTag, bTest )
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
// Reset baseline — el tracking es STATIC global del proceso
// ============================================================
STATIC PROCEDURE _B6_ResetBaseline( hCtx )
   HIX_WsConnResetTracking()
   HixTU_Check( hCtx, HIX_WsConnActive() == 0, ;
      "B6.0 tras reset active == 0", 0, HIX_WsConnActive() )
   HixTU_Check( hCtx, HIX_WsConnActiveForIp( "1.1.1.1" ) == 0, ;
      "B6.0 tras reset per-IP == 0", 0, HIX_WsConnActiveForIp( "1.1.1.1" ) )
RETURN

// ============================================================
// Reserve basica: dentro de limites acepta
// ============================================================
STATIC PROCEDURE _B6_BasicReserve( hCtx )
   LOCAL lOk

   HIX_WsConnResetTracking()

   lOk := HIX_WsConnReserve( "10.0.0.1", 10, 5 )
   HixTU_Check( hCtx, lOk, "B6.1 reserve dentro de limites -> .T.", .T., lOk )

   HixTU_Check( hCtx, HIX_WsConnActive() == 1, ;
      "B6.1 contador global incrementa", 1, HIX_WsConnActive() )
   HixTU_Check( hCtx, HIX_WsConnActiveForIp( "10.0.0.1" ) == 1, ;
      "B6.1 contador IP incrementa", 1, HIX_WsConnActiveForIp( "10.0.0.1" ) )

   HIX_WsConnRelease( "10.0.0.1" )
   HixTU_Check( hCtx, HIX_WsConnActive() == 0, ;
      "B6.1 release decrementa global", 0, HIX_WsConnActive() )
   HixTU_Check( hCtx, HIX_WsConnActiveForIp( "10.0.0.1" ) == 0, ;
      "B6.1 release decrementa IP", 0, HIX_WsConnActiveForIp( "10.0.0.1" ) )
RETURN

// ============================================================
// Limite por IP
// ============================================================
STATIC PROCEDURE _B6_PerIpLimit( hCtx )
   LOCAL i, lOk

   HIX_WsConnResetTracking()

   // 3 reservas con limite per-IP = 3 => todas aceptan
   FOR i := 1 TO 3
      lOk := HIX_WsConnReserve( "2.2.2.2", 100, 3 )
      HixTU_Check( hCtx, lOk, ;
         "B6.2 reserve #" + hb_NToS( i ) + " dentro de limite IP", .T., lOk )
   NEXT

   // La 4a desde la misma IP debe rechazar
   lOk := HIX_WsConnReserve( "2.2.2.2", 100, 3 )
   HixTU_Check( hCtx, ! lOk, ;
      "B6.2 reserve #4 excede limite IP -> rechaza", .F., lOk )

   HixTU_Check( hCtx, HIX_WsConnActiveForIp( "2.2.2.2" ) == 3, ;
      "B6.2 contador IP capped en 3", 3, HIX_WsConnActiveForIp( "2.2.2.2" ) )

   // Release una y vuelve a aceptar
   HIX_WsConnRelease( "2.2.2.2" )
   lOk := HIX_WsConnReserve( "2.2.2.2", 100, 3 )
   HixTU_Check( hCtx, lOk, ;
      "B6.2 tras release vuelve a aceptar", .T., lOk )

   // Cleanup
   HIX_WsConnResetTracking()
RETURN

// ============================================================
// Limite total
// ============================================================
STATIC PROCEDURE _B6_TotalLimit( hCtx )
   LOCAL i, lOk, cIp

   HIX_WsConnResetTracking()

   // Limit total = 5, per-ip = 100 (no bloquea) — con 5 IPs distintas
   FOR i := 1 TO 5
      cIp := "10.0.0." + hb_NToS( i )
      lOk := HIX_WsConnReserve( cIp, 5, 100 )
      HixTU_Check( hCtx, lOk, ;
         "B6.3 reserve global #" + hb_NToS( i ), .T., lOk )
   NEXT

   // La 6a desde otra IP debe rechazar por total
   lOk := HIX_WsConnReserve( "10.0.0.99", 5, 100 )
   HixTU_Check( hCtx, ! lOk, ;
      "B6.3 reserve #6 excede limite total -> rechaza", .F., lOk )

   HixTU_Check( hCtx, HIX_WsConnActive() == 5, ;
      "B6.3 contador global capped en 5", 5, HIX_WsConnActive() )

   HIX_WsConnResetTracking()
RETURN

// ============================================================
// Release limpia entrada per-IP cuando cae a 0
// ============================================================
STATIC PROCEDURE _B6_ReleaseFlow( hCtx )

   HIX_WsConnResetTracking()

   HIX_WsConnReserve( "3.3.3.3", 10, 10 )
   HIX_WsConnReserve( "3.3.3.3", 10, 10 )
   HixTU_Check( hCtx, HIX_WsConnActiveForIp( "3.3.3.3" ) == 2, ;
      "B6.4 doble reserve same IP == 2", 2, HIX_WsConnActiveForIp( "3.3.3.3" ) )

   HIX_WsConnRelease( "3.3.3.3" )
   HixTU_Check( hCtx, HIX_WsConnActiveForIp( "3.3.3.3" ) == 1, ;
      "B6.4 release #1 IP == 1", 1, HIX_WsConnActiveForIp( "3.3.3.3" ) )

   HIX_WsConnRelease( "3.3.3.3" )
   HixTU_Check( hCtx, HIX_WsConnActiveForIp( "3.3.3.3" ) == 0, ;
      "B6.4 release #2 IP == 0", 0, HIX_WsConnActiveForIp( "3.3.3.3" ) )

   // Release extra no rompe (idempotencia defensiva)
   HIX_WsConnRelease( "3.3.3.3" )
   HixTU_Check( hCtx, HIX_WsConnActive() == 0, ;
      "B6.4 release de IP ya en 0 no decrementa global bajo 0", ;
      0, HIX_WsConnActive() )

   HIX_WsConnResetTracking()
RETURN

// ============================================================
// 0 = sin limite
// ============================================================
STATIC PROCEDURE _B6_ZeroMeansNoLimit( hCtx )
   LOCAL i, lOk

   HIX_WsConnResetTracking()

   // nMaxTotal=0, nMaxPerIp=0 — acepta todo
   FOR i := 1 TO 50
      lOk := HIX_WsConnReserve( "127.0.0.1", 0, 0 )
      IF ! lOk
         EXIT
      ENDIF
   NEXT

   HixTU_Check( hCtx, HIX_WsConnActive() == 50, ;
      "B6.5 maxTotal=0 + maxPerIp=0 -> 50 reservas aceptadas", ;
      50, HIX_WsConnActive() )

   HIX_WsConnResetTracking()
RETURN

// ============================================================
// Multiples IPs independientes
// ============================================================
STATIC PROCEDURE _B6_MultipleIps( hCtx )
   LOCAL i, lOk

   HIX_WsConnResetTracking()

   // 2 reservas por cada una de 3 IPs = 6 conexiones total, limit=100
   FOR i := 1 TO 2
      lOk := HIX_WsConnReserve( "1.0.0.1", 100, 5 ) ; HB_SYMBOL_UNUSED( lOk )
      lOk := HIX_WsConnReserve( "1.0.0.2", 100, 5 ) ; HB_SYMBOL_UNUSED( lOk )
      lOk := HIX_WsConnReserve( "1.0.0.3", 100, 5 ) ; HB_SYMBOL_UNUSED( lOk )
   NEXT

   HixTU_Check( hCtx, HIX_WsConnActive() == 6, ;
      "B6.6 total == 6", 6, HIX_WsConnActive() )
   HixTU_Check( hCtx, HIX_WsConnActiveForIp( "1.0.0.1" ) == 2, ;
      "B6.6 IP1 == 2", 2, HIX_WsConnActiveForIp( "1.0.0.1" ) )
   HixTU_Check( hCtx, HIX_WsConnActiveForIp( "1.0.0.2" ) == 2, ;
      "B6.6 IP2 == 2", 2, HIX_WsConnActiveForIp( "1.0.0.2" ) )
   HixTU_Check( hCtx, HIX_WsConnActiveForIp( "1.0.0.3" ) == 2, ;
      "B6.6 IP3 == 2", 2, HIX_WsConnActiveForIp( "1.0.0.3" ) )
   HixTU_Check( hCtx, HIX_WsConnActiveForIp( "1.0.0.99" ) == 0, ;
      "B6.6 IP no reservada -> 0", 0, HIX_WsConnActiveForIp( "1.0.0.99" ) )

   HIX_WsConnResetTracking()
RETURN

// ============================================================
// Config: defaults de pool_ws vienen de HIX_InitDefault. En el
// runner de tests no hay config cargada; invocamos el helper
// directamente para verificar los defaults.
// ============================================================
STATIC PROCEDURE _B6_ConfigDefaults( hCtx )
   LOCAL hAll := HIX_InitDefault()
   LOCAL hPoolWs

   HixTU_Check( hCtx, hb_HHasKey( hAll, "pool_ws" ), ;
      "B6.7 config tiene seccion pool_ws", .T., hb_HHasKey( hAll, "pool_ws" ) )

   hPoolWs := hAll[ "pool_ws" ]

   HixTU_Check( hCtx, hb_HHasKey( hPoolWs, "max_connections" ), ;
      "B6.7 pool_ws.max_connections presente", .T., hb_HHasKey( hPoolWs, "max_connections" ) )

   HixTU_Check( hCtx, hb_HHasKey( hPoolWs, "max_per_ip" ), ;
      "B6.7 pool_ws.max_per_ip presente", .T., hb_HHasKey( hPoolWs, "max_per_ip" ) )

   HixTU_Check( hCtx, hb_HHasKey( hPoolWs, "max_lifetime_s" ), ;
      "B6.7 pool_ws.max_lifetime_s presente", .T., hb_HHasKey( hPoolWs, "max_lifetime_s" ) )

   HixTU_Check( hCtx, hPoolWs[ "max_connections" ] == 1024, ;
      "B6.7 max_connections default = 1024", 1024, hPoolWs[ "max_connections" ] )
   HixTU_Check( hCtx, hPoolWs[ "max_per_ip" ] == 64, ;
      "B6.7 max_per_ip default = 64", 64, hPoolWs[ "max_per_ip" ] )
   HixTU_Check( hCtx, hPoolWs[ "max_lifetime_s" ] == 3600, ;
      "B6.7 max_lifetime_s default = 3600", 3600, hPoolWs[ "max_lifetime_s" ] )

RETURN
