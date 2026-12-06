/*-----------------------------------------------------------
  File ......: hix_test_audit_h10.prg
  Author.....: Charly 9000
  Created....: 2026-11-27
  Description: Regression test for audit finding H10 — Host
               header poisoning.

               Antes: `_HixHostAllowed` devolvía .T. cuando
               `server.allowed_hosts` estaba vacío sin validar
               siquiera que el Host fuera un hostname legal.
               Un atacante podía inyectar valores con CRLF,
               comas o espacios para:
                 - Encajar un segundo Host cuando la petición
                   atravesaba proxies permisivos.
                 - Confundir caches CDN que indexan por Host.
                 - Forzar enlaces absolutos (reset-password,
                   verify-email) a dominios externos.

               Fix v2.5.16:
                 1. Validación de formato siempre — se rechaza
                    cualquier byte fuera del reg-name RFC 3986
                    (letras, dígitos, '-', '.', '_', '~') más
                    ':' para puerto y '[' ']' para IPv6.
                 2. Nuevo `server.strict_host` (opt-in): cuando
                    `.T.` y `allowed_hosts` está vacío, el
                    servidor devuelve 400 Invalid Host. El
                    operador debe declarar la lista.
                 3. Wrapper pública `HIX_HostCheckForTest(cHost)`
                    para testear _HixHostAllowed sin montar un
                    worker completo.
  Usage      : ./app.exe --cli Audit/H10
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"

FUNCTION HIX_TestAuditH10_Run()
   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL cSaveAllowed, lSaveStrict

   HIX_MetricsInit()

   // Snapshot config actual
   cSaveAllowed := UConfig( "server", "allowed_hosts", "" )
   lSaveStrict  := hb_defaultValue( UConfig( "server", "strict_host", .F. ), .F. )

   // Reset a estado "sin whitelist, sin strict" para ejercitar
   // la rama backcompat.
   HIX_ConfigMerge( { "server" => { "allowed_hosts" => "", "strict_host" => .F. } } )

   _TestLegalHostAccepted(      hCtx )
   _TestCrlfRejected(           hCtx )
   _TestCommaRejected(          hCtx )
   _TestSpaceRejected(          hCtx )
   _TestEmptyRejected(          hCtx )
   _TestStrictHostFailClosed(   hCtx )
   _TestWhitelistStillWorks(    hCtx )

   // Restaurar estado inicial
   HIX_ConfigMerge( { "server" => { "allowed_hosts" => cSaveAllowed, ;
                                    "strict_host"   => lSaveStrict } } )

   HIX_MetricsClose()

RETURN hCtx

// ============================================================
// 1. Host legal (incluye puerto) pasa con allowed_hosts vacío
//    + strict_host=.F. — backcompat preservado.
// ============================================================
STATIC PROCEDURE _TestLegalHostAccepted( hCtx )
   LOCAL lRes
   HIX_ConfigMerge( { "server" => { "allowed_hosts" => "", "strict_host" => .F. } } )

   lRes := HIX_HostCheckForTest( "example.com:8080" )

   HixTU_Check( hCtx, lRes, ;
      "H10.1 Host legal aceptado (backcompat sin lista)", ;
      ".T.", hb_ValToStr( lRes ) )
RETURN

// ============================================================
// 2. Host con CRLF — rechazado aunque lista vacía.
// ============================================================
STATIC PROCEDURE _TestCrlfRejected( hCtx )
   LOCAL lRes
   HIX_ConfigMerge( { "server" => { "allowed_hosts" => "", "strict_host" => .F. } } )

   lRes := HIX_HostCheckForTest( "evil.com" + Chr( 13 ) + Chr( 10 ) + "X-Inject: 1" )

   HixTU_Check( hCtx, ! lRes, ;
      "H10.2 Host con CRLF rechazado (format check always-on)", ;
      ".F.", hb_ValToStr( lRes ) )
RETURN

// ============================================================
// 3. Host con coma — Host duplicado fusionado, siempre malicia.
// ============================================================
STATIC PROCEDURE _TestCommaRejected( hCtx )
   LOCAL lRes
   HIX_ConfigMerge( { "server" => { "allowed_hosts" => "", "strict_host" => .F. } } )

   lRes := HIX_HostCheckForTest( "a.com,b.com" )

   HixTU_Check( hCtx, ! lRes, ;
      "H10.3 Host con coma rechazado (poisoning via header merge)", ;
      ".F.", hb_ValToStr( lRes ) )
RETURN

// ============================================================
// 4. Host con espacio interno — no es reg-name legal.
// ============================================================
STATIC PROCEDURE _TestSpaceRejected( hCtx )
   LOCAL lRes
   HIX_ConfigMerge( { "server" => { "allowed_hosts" => "", "strict_host" => .F. } } )

   lRes := HIX_HostCheckForTest( "example .com" )

   HixTU_Check( hCtx, ! lRes, ;
      "H10.4 Host con espacio interno rechazado", ;
      ".F.", hb_ValToStr( lRes ) )
RETURN

// ============================================================
// 5. Host vacío — rechazado (RFC exige Host no vacío en HTTP/1.1).
// ============================================================
STATIC PROCEDURE _TestEmptyRejected( hCtx )
   LOCAL lRes
   HIX_ConfigMerge( { "server" => { "allowed_hosts" => "", "strict_host" => .F. } } )

   lRes := HIX_HostCheckForTest( "" )

   HixTU_Check( hCtx, ! lRes, ;
      "H10.5 Host vacio rechazado", ;
      ".F.", hb_ValToStr( lRes ) )
RETURN

// ============================================================
// 6. strict_host=.T. + lista vacía → fail-closed (todo rechazado
//    aunque el formato sea legal).
// ============================================================
STATIC PROCEDURE _TestStrictHostFailClosed( hCtx )
   LOCAL lRes
   HIX_ConfigMerge( { "server" => { "allowed_hosts" => "", "strict_host" => .T. } } )

   lRes := HIX_HostCheckForTest( "example.com" )

   HixTU_Check( hCtx, ! lRes, ;
      "H10.6 strict_host + lista vacia -> rechazo (fail-closed)", ;
      ".F.", hb_ValToStr( lRes ) )
RETURN

// ============================================================
// 7. Whitelist clásica: con allowed_hosts poblado, solo pasa el
//    hostname declarado.
// ============================================================
STATIC PROCEDURE _TestWhitelistStillWorks( hCtx )
   LOCAL lOk, lKo
   HIX_ConfigMerge( { "server" => { "allowed_hosts" => "good.example", "strict_host" => .F. } } )

   lOk := HIX_HostCheckForTest( "good.example" )
   lKo := HIX_HostCheckForTest( "evil.example" )

   HixTU_Check( hCtx, lOk .AND. ! lKo, ;
      "H10.7 whitelist clasica: buenos pasan, otros rechazados", ;
      "good=.T. evil=.F.", ;
      "good=" + hb_ValToStr( lOk ) + " evil=" + hb_ValToStr( lKo ) )
RETURN
