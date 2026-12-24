/*-----------------------------------------------------------
  File ......: hix_test_instinct.prg
  Author.....: Charly 9000
  Created....: 2026-12-13
  Description: Regression tests for Instinct audit v2.7.3
               (6 findings — I-01..I-06).

               I-01: firewall empty policy bypass
                     Cubierto por predicado `HIX_ServerFirewallRequiredForTest`
                     + A-06. El fix en Start() es flow-level — se cubre
                     con la lectura del commit.
               I-02: SSE/long-poll per-IP uses socket IP behind proxy
                     Verifica que HIX_RestConnUpgradePerIp aplica cap sobre
                     la real-IP y no toca el contador total.
               I-03: A-06 warn opt-out no honrado en prod
                     HIX_KEYS_REQUIRED=warn + env=prod → predicate .F.
               I-04: app.env sin validación enum
                     Whitelist {dev, prod, staging, test}.
               I-05: same-origin WS compara host sin scheme
                     HTTP origin sobre WSS → rechazado.
               I-06: chmod 0600 después del write
                     POSIX: HIX_KeysWriteSecure crea fichero 0600 atómico.
                     Windows: devuelve .F. (fallback al flujo clásico).

  Usage      : ./app.exe --cli Instinct
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestInstinct_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL hCfg, cOldEnv

   HIX_LoadConfig( , .T. )
   hCfg := HIX_GetConfig()
   cOldEnv := hb_HGetDef( hCfg[ "app" ], "env", "dev" )

   HIX_MetricsInit()

   TRY
      _SafeInstinct( hCtx, "I02.upgrade_per_ip", {|| _I02_UpgradePerIp( hCtx ) } )
      _SafeInstinct( hCtx, "I03.keys_warn_env_prod", {|| _I03_KeysWarnEnvProd( hCtx, hCfg ) } )
      _SafeInstinct( hCtx, "I03.keys_abort_env_prod", {|| _I03_KeysAbortEnvProd( hCtx, hCfg ) } )
      _SafeInstinct( hCtx, "I04.app_env_valid", {|| _I04_AppEnvValid( hCtx, hCfg ) } )
      _SafeInstinct( hCtx, "I05.ws_scheme_downgrade", {|| _I05_WsSchemeDowngrade( hCtx ) } )
      _SafeInstinct( hCtx, "I06.keys_write_secure", {|| _I06_KeysWriteSecure( hCtx ) } )
      _SafeInstinct( hCtx, "I07.fw_required_preserved", {|| _I07_FirewallRequiredPreserved( hCtx ) } )
      _SafeInstinct( hCtx, "I08.rest_real_ip_cap", {|| _I08_RestRealIpCap( hCtx ) } )
      _SafeInstinct( hCtx, "I09.firewall_copy_on_write", {|| _I09_FirewallCopyOnWrite( hCtx ) } )
   FINALLY
      hCfg[ "app" ][ "env" ] := cOldEnv
      hb_SetEnv( "HIX_KEYS_REQUIRED", NIL )
      HIX_MetricsClose()
   END

RETURN hCtx


STATIC PROCEDURE _SafeInstinct( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, ;
         "no throw", oError:description )
   END

RETURN


// ============================================================
// I-02 — HIX_RestConnUpgradePerIp aplica cap sobre real-IP.
// ============================================================
STATIC PROCEDURE _I02_UpgradePerIp( hCtx )

   LOCAL lFirst, lSecond, lThird

   HIX_RestConnResetForTest()

   // Hasta 2 streams por real-IP: dos upgrades OK, tercero fuera de cap.
   lFirst  := HIX_RestConnUpgradePerIp( "203.0.113.5", 2 )
   lSecond := HIX_RestConnUpgradePerIp( "203.0.113.5", 2 )
   lThird  := HIX_RestConnUpgradePerIp( "203.0.113.5", 2 )

   HixTU_Check( hCtx, lFirst == .T., "I02: upgrade 1/2 real-IP accept", ".T.", ;
      iif( lFirst, ".T.", ".F." ) )
   HixTU_Check( hCtx, lSecond == .T., "I02: upgrade 2/2 real-IP accept", ".T.", ;
      iif( lSecond, ".T.", ".F." ) )
   HixTU_Check( hCtx, lThird == .F., "I02: upgrade 3/2 real-IP reject", ".F.", ;
      iif( lThird, ".T.", ".F." ) )

   // Real-IP distinta sigue teniendo cupo (cap es per-IP, no global).
   HixTU_Check( hCtx, HIX_RestConnUpgradePerIp( "198.51.100.9", 2 ), ;
      "I02: upgrade distinto real-IP accept", ".T.", "" )

   HIX_RestConnResetForTest()

RETURN


// ============================================================
// I-03 — HIX_KEYS_REQUIRED=warn en prod degrada a warn.
// ============================================================
STATIC PROCEDURE _I03_KeysWarnEnvProd( hCtx, hCfg )

   LOCAL lAbort

   hCfg[ "app" ][ "env" ] := "prod"
   hb_SetEnv( "HIX_KEYS_REQUIRED", "warn" )

   lAbort := HIX_ServerRequiredKeysAbortForTest()

   HixTU_Check( hCtx, lAbort == .F., ;
      "I03: HIX_KEYS_REQUIRED=warn + env=prod → fail-open (doc A-06)", ".F.", ;
      iif( lAbort, ".T.", ".F." ) )

   hb_SetEnv( "HIX_KEYS_REQUIRED", "" )

RETURN

STATIC PROCEDURE _I03_KeysAbortEnvProd( hCtx, hCfg )

   LOCAL lAbort

   hCfg[ "app" ][ "env" ] := "prod"
   hb_SetEnv( "HIX_KEYS_REQUIRED", "abort" )

   lAbort := HIX_ServerRequiredKeysAbortForTest()

   HixTU_Check( hCtx, lAbort == .T., ;
      "I03: HIX_KEYS_REQUIRED=abort + env=prod → fail-closed (control)", ".T.", ;
      iif( lAbort, ".T.", ".F." ) )

   hb_SetEnv( "HIX_KEYS_REQUIRED", "" )

RETURN


// ============================================================
// I-04 — app.env enum whitelist.
// ============================================================
STATIC PROCEDURE _I04_AppEnvValid( hCtx, hCfg )

   LOCAL aValid := { "dev", "prod", "staging", "test" }
   LOCAL aInvalid := { "prd", "production", "qa1", "", "PROD-stage" }
   LOCAL cEnv

   FOR EACH cEnv IN aValid
      hCfg[ "app" ][ "env" ] := cEnv
      HixTU_Check( hCtx, HIX_ServerAppEnvValidForTest() == .T., ;
         "I04: app.env='" + cEnv + "' valid", ".T.", "" )
   NEXT

   FOR EACH cEnv IN aInvalid
      hCfg[ "app" ][ "env" ] := cEnv
      HixTU_Check( hCtx, HIX_ServerAppEnvValidForTest() == .F., ;
         "I04: app.env='" + cEnv + "' invalid", ".F.", "" )
   NEXT

RETURN


// ============================================================
// I-05 — same-origin WS compara scheme+host.
// ============================================================
STATIC PROCEDURE _I05_WsSchemeDowngrade( hCtx )

   // request https + origin http same host → rechazado (downgrade).
   HixTU_Check( hCtx, HIX_WsOriginMatchForTest( "http://x.com",  .T., "x.com" ) == .F., ;
      "I05: origin http sobre WSS rechazado", ".F.", "" )

   // request https + origin https same host → aceptado.
   HixTU_Check( hCtx, HIX_WsOriginMatchForTest( "https://x.com", .T., "x.com" ) == .T., ;
      "I05: origin https sobre WSS aceptado", ".T.", "" )

   // request http + origin http same host → aceptado (control).
   HixTU_Check( hCtx, HIX_WsOriginMatchForTest( "http://x.com",  .F., "x.com" ) == .T., ;
      "I05: origin http sobre WS aceptado", ".T.", "" )

   // request http + origin https same host → rechazado.
   HixTU_Check( hCtx, HIX_WsOriginMatchForTest( "https://x.com", .F., "x.com" ) == .F., ;
      "I05: origin https sobre WS rechazado", ".F.", "" )

   // puerto implícito 443 en origin con https == host sin puerto.
   HixTU_Check( hCtx, HIX_WsOriginMatchForTest( "https://x.com:443", .T., "x.com" ) == .T., ;
      "I05: puerto 443 implícito normaliza", ".T.", "" )

   // host distinto → rechazado.
   HixTU_Check( hCtx, HIX_WsOriginMatchForTest( "https://evil.com", .T., "x.com" ) == .F., ;
      "I05: host distinto rechazado", ".F.", "" )

RETURN


// ============================================================
// I-06 — HIX_KeysWriteSecure crea fichero con 0600 atómico en POSIX.
// En Windows devuelve .F. (fallback al flujo clásico).
// ============================================================
// ============================================================
// I-07 (v2.7.5 encargo) — HIX_ValidConfig preserva firewall.required.
// Antes el schema solo copiaba {mode, filter}; el reload post-validación
// reescribía el JSON sin la clave y el usuario perdía la postura.
// Cubre: .T./.F./"abort"/"warn" preservados; valores inválidos dropeados.
// ============================================================
STATIC PROCEDURE _I07_FirewallRequiredPreserved( hCtx )

   LOCAL hIn, hOut

   // bool true preservado
   hIn  := { "firewall" => { "mode" => "whitelist", "filter" => "", "required" => .T. } }
   hOut := HIX_ValidConfig( hIn )
   HixTU_Check( hCtx, hb_HHasKey( hOut[ "firewall" ], "required" ) .AND. ;
      hOut[ "firewall" ][ "required" ] == .T., ;
      "I07: firewall.required=.T. preservado", ".T.", "" )

   // bool false preservado
   hIn  := { "firewall" => { "mode" => "whitelist", "filter" => "", "required" => .F. } }
   hOut := HIX_ValidConfig( hIn )
   HixTU_Check( hCtx, hb_HHasKey( hOut[ "firewall" ], "required" ) .AND. ;
      hOut[ "firewall" ][ "required" ] == .F., ;
      "I07: firewall.required=.F. preservado", ".F.", "" )

   // string "abort" preservado (normalizado a lower)
   hIn  := { "firewall" => { "mode" => "blacklist", "filter" => "", "required" => "ABORT" } }
   hOut := HIX_ValidConfig( hIn )
   HixTU_Check( hCtx, hb_HHasKey( hOut[ "firewall" ], "required" ) .AND. ;
      hOut[ "firewall" ][ "required" ] == "abort", ;
      "I07: firewall.required='ABORT' preservado como 'abort'", "'abort'", "" )

   // string "warn" preservado
   hIn  := { "firewall" => { "mode" => "blacklist", "filter" => "", "required" => "warn" } }
   hOut := HIX_ValidConfig( hIn )
   HixTU_Check( hCtx, hb_HHasKey( hOut[ "firewall" ], "required" ) .AND. ;
      hOut[ "firewall" ][ "required" ] == "warn", ;
      "I07: firewall.required='warn' preservado", "'warn'", "" )

   // valor inválido no se copia (queda NIL → default env=prod)
   hIn  := { "firewall" => { "mode" => "blacklist", "filter" => "", "required" => "maybe" } }
   hOut := HIX_ValidConfig( hIn )
   HixTU_Check( hCtx, ! hb_HHasKey( hOut[ "firewall" ], "required" ), ;
      "I07: firewall.required='maybe' dropeado (inválido)", "key ausente", "" )

   // sin la clave en input, hash salida tampoco la tiene
   hIn  := { "firewall" => { "mode" => "blacklist", "filter" => "" } }
   hOut := HIX_ValidConfig( hIn )
   HixTU_Check( hCtx, ! hb_HHasKey( hOut[ "firewall" ], "required" ), ;
      "I07: sin firewall.required en input → ausente en output", "key ausente", "" )

RETURN


// ============================================================
// I-08 (v2.7.5 encargo #1) — per-IP cap tras proxy usa RealIP().
// Simula el flujo de HIX_WorkerRest en mode proxied:
//   1. Reserve total con per-IP=0 (porque lProxied=.T.).
//   2. UpgradePerIp sobre la real-IP (RealIP() tras XFF).
//   3. Verifica que el cap per-IP se aplica sobre la real, NO sobre
//      la IP del socket (que es la IP del proxy, compartida).
// ============================================================
STATIC PROCEDURE _I08_RestRealIpCap( hCtx )

   LOCAL cProxyIP := "10.0.0.1"     // IP del reverse proxy (socket)
   LOCAL cRealA   := "203.0.113.5"  // visitante A
   LOCAL cRealB   := "203.0.113.9"  // visitante B
   LOCAL lR1, lR2, lR3, lU1, lU2, lU3

   HIX_RestConnResetForTest()

   // Tres reservas simulando lProxied=.T.: per-IP=0, solo cap total.
   lR1 := HIX_RestConnReserve( cProxyIP, 10, 0 )
   lR2 := HIX_RestConnReserve( cProxyIP, 10, 0 )
   lR3 := HIX_RestConnReserve( cProxyIP, 10, 0 )

   HixTU_Check( hCtx, lR1 .AND. lR2 .AND. lR3, ;
      "I08: reserve proxied no bloquea por per-IP (proxy IP)", "3 OK", "" )

   HixTU_Check( hCtx, HIX_RestConnActiveForIp( cProxyIP ) == 0, ;
      "I08: proxy IP no cuenta en per-IP (reservado con 0)", "0", ;
      hb_NToS( HIX_RestConnActiveForIp( cProxyIP ) ) )

   // Upgrade: dos reservas del visitante A → cap 2 cumplido; tercera rechazada.
   lU1 := HIX_RestConnUpgradePerIp( cRealA, 2 )
   lU2 := HIX_RestConnUpgradePerIp( cRealA, 2 )
   lU3 := HIX_RestConnUpgradePerIp( cRealA, 2 )

   HixTU_Check( hCtx, lU1 .AND. lU2 .AND. ! lU3, ;
      "I08: cap per-IP aplicado sobre real-IP (2/2 acepta, 3 rechaza)", ".T./.T./.F.", ;
      iif( lU1, ".T.", ".F." ) + "/" + iif( lU2, ".T.", ".F." ) + "/" + iif( lU3, ".T.", ".F." ) )

   HixTU_Check( hCtx, HIX_RestConnActiveForIp( cRealA ) == 2, ;
      "I08: real-IP A cuenta 2 streams tras upgrade", "2", ;
      hb_NToS( HIX_RestConnActiveForIp( cRealA ) ) )

   // Visitante B sigue con cupo (per-IP es por IP, no global).
   HixTU_Check( hCtx, HIX_RestConnUpgradePerIp( cRealB, 2 ), ;
      "I08: real-IP B tiene cupo independiente", ".T.", "" )

   // Release limpio: total vuelve a 0 y per-IP[A]/[B] se vacían.
   HIX_RestConnResetForTest()
   HixTU_Check( hCtx, HIX_RestConnActive() == 0, ;
      "I08: reset deja contador total en 0", "0", "" )

RETURN


// ============================================================
// I-09 (v2.7.5 encargo #3) — firewall hot-reload copy-on-write.
// Un reload rechazado (mode inválido o parse fallido) debe preservar
// la política activa anterior. Un reload válido la sustituye.
// ============================================================
STATIC PROCEDURE _I09_FirewallCopyOnWrite( hCtx )

   LOCAL lOk

   // Partimos de estado limpio.
   HIX_FirewallClear()

   // 1) Cargar whitelist válida.
   lOk := HIX_FirewallSetup( "203.0.113.0/24", "whitelist" )
   HixTU_Check( hCtx, lOk .AND. HIX_FirewallIsActiveForTest(), ;
      "I09: setup inicial whitelist válida → activa", ".T./.T.", "" )

   // IP fuera del whitelist se deniega (control del estado activo).
   HixTU_Check( hCtx, ! HIX_FirewallCheck( "198.51.100.1" ), ;
      "I09: IP fuera del whitelist denegada (control)", ".F.", "" )

   HixTU_Check( hCtx, HIX_FirewallCheck( "203.0.113.5" ), ;
      "I09: IP dentro del whitelist aceptada (control)", ".T.", "" )

   // 2) Intento de reload con filter basura → .F. + política anterior intacta.
   lOk := HIX_FirewallSetup( "garbage!/zz/??", "whitelist" )
   HixTU_Check( hCtx, ! lOk, ;
      "I09: reload con filter inválido → .F.", ".F.", iif( lOk, ".T.", ".F." ) )

   HixTU_Check( hCtx, HIX_FirewallIsActiveForTest(), ;
      "I09: filter inválido NO desactiva el firewall", ".T.", ;
      iif( HIX_FirewallIsActiveForTest(), ".T.", ".F." ) )

   // La política anterior (whitelist 203.0.113.0/24) sigue vigente.
   HixTU_Check( hCtx, HIX_FirewallCheck( "203.0.113.5" ) .AND. ;
      ! HIX_FirewallCheck( "198.51.100.1" ), ;
      "I09: política anterior sigue activa tras reload rechazado", ".T./.F.", "" )

   HixTU_Check( hCtx, HIX_FirewallLastError() == "invalid filter 'garbage!/zz/??'", ;
      "I09: scLastErr refleja el motivo del rechazo", ;
      "invalid filter 'garbage!/zz/??'", HIX_FirewallLastError() )

   // 3) Mode inválido → también preserva política.
   lOk := HIX_FirewallSetup( "198.51.100.0/24", "greylist" )
   HixTU_Check( hCtx, ! lOk .AND. HIX_FirewallIsActiveForTest() .AND. ;
      HIX_FirewallCheck( "203.0.113.5" ), ;
      "I09: mode inválido → .F. + política anterior preservada", ".F./.T./.T.", "" )

   // 4) Reload con filter válido → sustituye política.
   lOk := HIX_FirewallSetup( "198.51.100.0/24", "whitelist" )
   HixTU_Check( hCtx, lOk .AND. HIX_FirewallCheck( "198.51.100.1" ) .AND. ;
      ! HIX_FirewallCheck( "203.0.113.5" ), ;
      "I09: reload válido sustituye política anterior", ".T./.T./.F.", "" )

   // 5) Filter vacío = desactivación explícita → sí toca estado.
   lOk := HIX_FirewallSetup( "", "whitelist" )
   HixTU_Check( hCtx, lOk .AND. ! HIX_FirewallIsActiveForTest() .AND. ;
      HIX_FirewallCheck( "any.ip.here" ), ;
      "I09: filter vacío desactiva el firewall explícitamente", ".T./.F./.T.", "" )

   HIX_FirewallClear()

RETURN


STATIC PROCEDURE _I06_KeysWriteSecure( hCtx )

   LOCAL cTmp := hb_DirTemp() + "instinct_i06_" + hb_NToS( hb_threadSelf() ) + ".tmp"
   LOCAL lRc, nMode

   lRc := HIX_KeysWriteSecure( cTmp, "{}" )

#if defined( __PLATFORM__WINDOWS )

   HixTU_Check( hCtx, lRc == .F., ;
      "I06: HIX_KeysWriteSecure en Windows devuelve .F. (fallback)", ".F.", ;
      iif( lRc, ".T.", ".F." ) )

#else

   HixTU_Check( hCtx, lRc == .T., ;
      "I06: HIX_KeysWriteSecure en POSIX devuelve .T.", ".T.", ;
      iif( lRc, ".T.", ".F." ) )

   IF lRc
      nMode := HIX_KeysPosixMode( cTmp )
      HixTU_Check( hCtx, nMode == 0x180, ;
         "I06: fichero tras HIX_KeysWriteSecure a 0o600", "384 (0o600)", hb_NToS( nMode ) )
      FErase( cTmp )
   ENDIF

#endif

RETURN
