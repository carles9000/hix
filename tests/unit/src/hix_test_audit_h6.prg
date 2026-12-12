/*-----------------------------------------------------------
  File ......: hix_test_audit_h6.prg
  Author.....: Charly 9000
  Created....: 2026-11-28
  Description: Regression test for audit finding H6 — firewall
               y proxy fallan en silencio cuando el filtro
               esta mal formado.

               Antes:
                 - `HIX_FirewallSetup( "999.999.0.0/16", ... )`
                   llamaba a `HIX_ParseFirewallFilter`, que
                   devolvia .F., pero ningun caller miraba el
                   retorno. La funcion volvia NIL en silencio
                   dejando `slActive = .F.`. El operador leia
                   el hix.json con `firewall.filter` lleno y
                   asumia la lista cargada; en realidad el
                   firewall estaba inerte.
                 - `HIX_ProxyInit` tenia el mismo bug: trusted
                   proxies con una IP invalida hacian que
                   NINGUN proxy quedara trusted, y RealIP()
                   ignoraba X-Forwarded-For sin logearlo.

               Fix v2.5.20:
                 (1) Ambas funciones devuelven `.T.` cuando
                     aplicaron el filtro (o cuando estaba
                     vacio), `.F.` cuando el parse fallo.
                 (2) En fallo emiten `lw` con el filtro
                     ofensor y guardan estado accesible por
                     test hooks: `HIX_FirewallLastOkForTest`
                     / `HIX_ProxyLastOkForTest` +
                     `*LastErrForTest`.
                 (3) `hix_server.prg` `_Init` consume el
                     retorno y escribe una entrada
                     `HIX_BootLogAdd(lOk=.F.)` cuando el
                     parse falla, para que el operador vea
                     el error en el log de arranque.

               Semantica final: si el operador escribe un
               filtro invalido, el firewall queda inactivo
               (fail-open desde la perspectiva de accept;
               fail-closed para IsTrustedProxy) pero el
               fallo se ve en log y boot log.
  Usage      : ./app.exe --cli Audit/H06
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"

FUNCTION HIX_TestAuditH6_Run()
   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_LoadConfig()
   HIX_MetricsInit()

   TRY
      _SafeRun( hCtx, "H6.fw",   {|| _TestFwValidReturnsTrue(     hCtx ) } )
      _SafeRun( hCtx, "H6.fw",   {|| _TestFwEmptyReturnsTrue(     hCtx ) } )
      _SafeRun( hCtx, "H6.fw",   {|| _TestFwInvalidReturnsFalse(  hCtx ) } )
      _SafeRun( hCtx, "H6.fw",   {|| _TestFwInvalidKeepsInactive( hCtx ) } )
      _SafeRun( hCtx, "H6.fw",   {|| _TestFwInvalidRecordsErr(    hCtx ) } )
      _SafeRun( hCtx, "H6.px",   {|| _TestPxValidReturnsTrue(     hCtx ) } )
      _SafeRun( hCtx, "H6.px",   {|| _TestPxInvalidReturnsFalse(  hCtx ) } )
      _SafeRun( hCtx, "H6.px",   {|| _TestPxInvalidKeepsInactive( hCtx ) } )
   FINALLY
      // Restaurar: filtros limpios para no contaminar tests siguientes.
      HIX_FirewallClear()
      HIX_ProxyInit( "" )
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
// 1-5. HIX_FirewallSetup
// ============================================================
STATIC PROCEDURE _TestFwValidReturnsTrue( hCtx )
   LOCAL lOk
   lOk := HIX_FirewallSetup( "10.0.0.0/8", "blacklist" )
   HixTU_Check( hCtx, lOk .AND. HIX_FirewallIsActiveForTest(), ;
      "H6.1 filtro valido -> .T. + active", ;
      "T/T", iif( lOk, "T", "F" ) + "/" + ;
             iif( HIX_FirewallIsActiveForTest(), "T", "F" ) )
RETURN

STATIC PROCEDURE _TestFwEmptyReturnsTrue( hCtx )
   LOCAL lOk
   lOk := HIX_FirewallSetup( "", "blacklist" )
   HixTU_Check( hCtx, lOk .AND. ! HIX_FirewallIsActiveForTest(), ;
      "H6.2 filtro vacio -> .T. + inactive", ;
      "T/F", iif( lOk, "T", "F" ) + "/" + ;
             iif( HIX_FirewallIsActiveForTest(), "T", "F" ) )
RETURN

STATIC PROCEDURE _TestFwInvalidReturnsFalse( hCtx )
   LOCAL lOk
   lOk := HIX_FirewallSetup( "999.888.0.0/16", "blacklist" )
   HixTU_Check( hCtx, ! lOk, ;
      "H6.3 filtro invalido -> .F. (antes NIL silencioso)", ;
      ".F.", iif( lOk, "T", "F" ) )
RETURN

STATIC PROCEDURE _TestFwInvalidKeepsInactive( hCtx )
   // Un filtro invalido no debe dejar el firewall marcado como
   // activo con lista vacia (whitelist vacia bloquearia todo).
   HIX_FirewallSetup( "garbage/??" )
   HixTU_Check( hCtx, ! HIX_FirewallIsActiveForTest(), ;
      "H6.4 tras filtro invalido slActive = .F.", ;
      ".F.", iif( HIX_FirewallIsActiveForTest(), "T", "F" ) )
RETURN

STATIC PROCEDURE _TestFwInvalidRecordsErr( hCtx )
   LOCAL cBad := "notanip/foo"
   HIX_FirewallSetup( cBad )
   // [Instinct 2.6.4 #2] Error msg now wraps the offender ("invalid filter 'xxx'")
   // so operators can distinguish parse failure from unknown-mode errors.
   HixTU_Check( hCtx, ! HIX_FirewallLastOkForTest() .AND. ;
                      cBad $ HIX_FirewallLastErrForTest(), ;
      "H6.5 LastOk=.F. + LastErr registra filtro ofensor", ;
      "F/*" + cBad + "*", ;
      iif( HIX_FirewallLastOkForTest(), "T", "F" ) + "/" + ;
      HIX_FirewallLastErrForTest() )
RETURN

// ============================================================
// 6-8. HIX_ProxyInit
// ============================================================
STATIC PROCEDURE _TestPxValidReturnsTrue( hCtx )
   LOCAL lOk
   lOk := HIX_ProxyInit( "127.0.0.1 10.0.0.0/8" )
   HixTU_Check( hCtx, lOk .AND. HIX_ProxyIsActiveForTest(), ;
      "H6.6 trusted_proxies valido -> .T. + active", ;
      "T/T", iif( lOk, "T", "F" ) + "/" + ;
             iif( HIX_ProxyIsActiveForTest(), "T", "F" ) )
RETURN

STATIC PROCEDURE _TestPxInvalidReturnsFalse( hCtx )
   LOCAL lOk
   // Mezcla IP valida y basura. Antes el parse paraba sin aviso.
   lOk := HIX_ProxyInit( "127.0.0.1 garbage-proxy" )
   HixTU_Check( hCtx, ! lOk, ;
      "H6.7 trusted_proxies invalido -> .F.", ;
      ".F.", iif( lOk, "T", "F" ) )
RETURN

STATIC PROCEDURE _TestPxInvalidKeepsInactive( hCtx )
   LOCAL lTrusted
   HIX_ProxyInit( "127.0.0.1 garbage-proxy" )
   // Fail-closed: con parse fallido, HIX_IsTrustedProxy devuelve .F.
   // para cualquier IP — incluso para una IP que si figuraba en la lista.
   lTrusted := HIX_IsTrustedProxy( "127.0.0.1" )
   HixTU_Check( hCtx, ! HIX_ProxyIsActiveForTest() .AND. ! lTrusted, ;
      "H6.8 tras parse fallido ninguna IP queda trusted (fail-closed)", ;
      "F/F", iif( HIX_ProxyIsActiveForTest(), "T", "F" ) + "/" + ;
             iif( lTrusted, "T", "F" ) )
RETURN
