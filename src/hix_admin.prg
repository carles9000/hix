/*-----------------------------------------------------------
  File ......: hix_admin.prg
  Author.....: Carles Aubia Floresvi (Charly 9000)
  Created....: 2026-05-11
  Description: Admin endpoint protection with signed cookie session.
  License....: This Source Code Form is subject to the terms of the
               Mozilla Public License, v. 2.0. (https://mozilla.org/MPL/2.0/).
               Copyright (c) 2026 Carles Aubia Floresví - HIX Server Project
 -----------------------------------------------------------*/
#DEFINE HIX_LOG_MODULE HIX_MOD_CONFIG

#INCLUDE "hix_logger.ch"
#INCLUDE "hix_const.ch"

// [A5] Lista de revocación del token admin. Clave = jti, valor = epoch
// de expiración (para poder purgar entradas vencidas). Mutex protege
// accesos concurrentes desde workers.
STATIC s_hAdminRevoked := NIL
STATIC s_mtxAdminRev   := NIL
// [A6] Mutex para serializar el setup inicial del admin. Sin él, dos
// peticiones concurrentes POST /hix-setup podían superar el check
// "_HixAdminHasCredentials" y pisarse las credenciales entre sí.
STATIC s_mtxAdminSetup := NIL
// [A8] Rate limit del login admin. Clave = Lower(ip) + "|" + Lower(user),
// valor = hash { count, locked_until, first }. Sin ningún freno antes,
// una IP podía hacer fuerza bruta sin pausa contra el único user admin.
STATIC s_hAdminLoginAttempts := NIL
STATIC s_mtxAdminLogin        := NIL
// [A8] Parámetros por defecto del freno. Pueden sobrescribirse en
// hix.json > admin.login_{max_attempts,window_s,lockout_s}.
STATIC s_nAdminLoginMax     := 5
STATIC s_nAdminLoginWindow  := 300    // 5 min sin fallos → contador se resetea
STATIC s_nAdminLoginLockout := 900    // 15 min de bloqueo tras exceder max

INIT PROCEDURE _HixAdminGlobalInit()
   s_hAdminRevoked      := { => }
   s_mtxAdminRev        := hb_mutexCreate()
   s_mtxAdminSetup      := hb_mutexCreate()
   s_hAdminLoginAttempts := { => }
   s_mtxAdminLogin       := hb_mutexCreate()
RETURN

// ============================================================
// HIX_AdminCheck — punto de entrada para todos los endpoints admin.
// Retorna .T. si autorizado, .F. si redirigió.
// ============================================================
FUNCTION HIX_AdminCheck( oReq )

   IF ! _HixAdminHasCredentials()

      oReq:Redirect( HIX_PATH_SETUP )
      RETURN .F.

   ENDIF

   IF ! _HixAdminVerify( oReq:Cookie( "hix_admin", "" ), ;
         UConfig( "admin", "secret", "" ), ;
         UConfig( "session", "lifetime", 60 ) )

      oReq:Redirect( HIX_PATH_LOGIN + "?next=" + oReq:cPath )
      RETURN .F.

   ENDIF

RETURN .T.

// ============================================================
// HIX_AdminOriginOk — E1 same-origin guard (pure function).
//
// Las acciones admin mutantes (stop, bench, cache-clear, logout,
// routes.reload) estaban expuestas por GET sin verificar Origin.
// Un <img src="/hix-stop"> en una pagina atacante bastaba para
// pararte el servidor si tenias sesion admin activa (CSRF clasico).
//
// Decision: mismo-origen obligatorio en mutantes. Origin preferido,
// Referer como fallback (algunos navegadores envian Referer en
// navegaciones top-level pero no Origin). Si ambos faltan:
// se rechaza salvo opt-in explicito (admin.allow_no_origin=true
// para scripts sin browser).
// ============================================================
FUNCTION HIX_AdminOriginOk( cOrigin, cReferer, cHost, cScheme )

   LOCAL cExpected

   hb_default( @cOrigin,  "" )
   hb_default( @cReferer, "" )
   hb_default( @cHost,    "" )
   hb_default( @cScheme,  "http" )

   cOrigin  := AllTrim( cOrigin )
   cReferer := AllTrim( cReferer )
   cHost    := AllTrim( cHost )
   cScheme  := Lower( AllTrim( cScheme ) )

   // "null" Origin (sandbox iframe, data:, file:) nunca se acepta.
   IF ! Empty( cOrigin ) .AND. Lower( cOrigin ) == "null"
      RETURN .F.
   ENDIF

   // Sin Host no hay base para comparar — delega al opt-in. HTTP/1.1
   // garantiza Host en requests reales; mocks y herramientas sin
   // Host caen aqui.
   IF Empty( cHost )
      RETURN HIX_AdminAllowNoOrigin()
   ENDIF

   cExpected := cScheme + "://" + Lower( cHost )

   IF ! Empty( cOrigin )
      RETURN Lower( cOrigin ) == cExpected
   ENDIF

   IF ! Empty( cReferer )
      cReferer := Lower( cReferer )
      RETURN cReferer == cExpected .OR. ;
             Left( cReferer, Len( cExpected ) + 1 ) == cExpected + "/"
   ENDIF

   // Ni Origin ni Referer — opt-in por config.
   RETURN HIX_AdminAllowNoOrigin()

// ============================================================
// HIX_AdminAllowNoOrigin — flag de config para herramientas sin
// browser (curl, scripts). Default .F. — mas seguro.
// ============================================================
FUNCTION HIX_AdminAllowNoOrigin()
RETURN UConfig( "admin", "allow_no_origin", .F. )

// ============================================================
// HIX_AdminMutateCheck — E1 wrapper para endpoints mutantes.
// Combina HIX_AdminCheck + HIX_AdminOriginOk y responde 403 si
// la ruta se invoca cross-origin.
// ============================================================
FUNCTION HIX_AdminMutateCheck( oReq )

   IF ! HIX_AdminCheck( oReq )
      RETURN .F.
   ENDIF

   IF ! HIX_AdminOriginOk( oReq:Header( "origin",  "" ), ;
                           oReq:Header( "referer", "" ), ;
                           oReq:Header( "host",    "" ), ;
                           oReq:Scheme() )

      oReq:Respond( '{"error":"cross-origin admin request rejected"}', 403, "json" )
      RETURN .F.

   ENDIF

RETURN .T.

// ============================================================
// [E15] HIX_AdminNextSafe — sanea el parametro `next` del login.
// Devuelve el path relativo si es seguro, o HIX_PATH_STATUS si no.
//
// Un `next=https://evil.com/fake` o `next=//evil.com/x` redirigia
// al attacker tras un login legitimo (open redirect classico).
// Permitido: path relativo que empieza por '/' y no por '//' ni
// '/\'. Esto cubre /hix-status, /hix-trace?x=1, /foo/bar. Rechaza
// esquemas absolutos (http:, javascript:), protocol-relative y
// control chars.
// ============================================================
FUNCTION HIX_AdminNextSafe( cNext )

   LOCAL cFallback := HIX_PATH_STATUS

   IF ValType( cNext ) != "C" .OR. Empty( cNext )
      RETURN cFallback
   ENDIF
   IF Len( cNext ) > 256
      RETURN cFallback
   ENDIF
   IF Chr( 0 ) $ cNext
      RETURN cFallback
   ENDIF
   IF hb_regexHas( "[" + Chr( 1 ) + "-" + Chr( 31 ) + "]", cNext )
      RETURN cFallback
   ENDIF
   IF Left( cNext, 1 ) != "/"
      RETURN cFallback
   ENDIF
   // Protocol-relative URL: //evil/x => el browser lo trata como
   // https://evil/x. Tambien rechazar `/\evil/x` (algunos navegadores
   // normalizan \ -> /).
   IF Left( cNext, 2 ) == "//" .OR. Left( cNext, 2 ) == "/\"
      RETURN cFallback
   ENDIF
   // Esquemas inyectados en path? javascript:... (no empieza por /),
   // pero por paranoia rechazar presencia de ':' antes de '/' en path.
   // En rutas HIX normales el primer caracter es '/' y no hay ':'.

RETURN cNext

// ============================================================
// HIX_AdminLoginGet — GET /hix-login
// ============================================================
FUNCTION HIX_AdminLoginGet( oReq )

   // [E15] `next` llega del attacker (puede inyectar `https://evil/`).
   // Sanitizar antes de propagarlo al form hidden del login.
   LOCAL cNext  := HIX_AdminNextSafe( oReq:QueryParam( "next", HIX_PATH_STATUS ) )
   LOCAL cCsrf  := _HixAdminLoginCsrfIssue( oReq )

   oReq:Respond( _HixAdminLoginPage( "", cNext, cCsrf ), 200, "html" )

RETURN NIL

// ============================================================
// HIX_AdminLoginPost — POST /hix-login
// ============================================================
FUNCTION HIX_AdminLoginPost( oReq )

   LOCAL hForm := oReq:FormBody()
   LOCAL cUser := AllTrim( hb_HGetDef( hForm, "user",     "" ) )
   LOCAL cPass := hb_HGetDef( hForm, "password", "" )
   // [E15] cNext puede ser inyectado por el formulario; sanear a path relativo.
   LOCAL cNext := HIX_AdminNextSafe( hb_HGetDef( hForm, "next",     HIX_PATH_STATUS ) )
   LOCAL cCsrfPost := hb_HGetDef( hForm, "_csrf", "" )
   LOCAL cAdminUser, cAdminSecret, nMinutes
   LOCAL nTs, cSign, cCookieVal
   LOCAL cIp, cKey

   IF ! _HixAdminHasCredentials()

      oReq:Redirect( HIX_PATH_SETUP )
      RETURN NIL

   ENDIF

   _HixAdminLoadLoginLimits()

   cIp  := oReq:RealIP()
   cKey := Lower( cIp ) + "|" + Lower( cUser )

   // [A8] Freno por IP+usuario. Un atacante con una lista de
   // passwords podía probarlas sin pausa y sin dejar huella en los
   // logs (solo un lw por intento). Con el lock, pasa a bloqueo
   // temporal tras s_nAdminLoginMax fallos consecutivos.
   IF _HixAdminLoginIsLocked( cKey )
      lw( _( "ADMIN_LOGIN_FAILED", cUser + " [LOCKED " + cIp + "]" ) )
      oReq:Respond( _HixAdminLoginPage( _( 'ADMIN_ERR_LOCKED' ), cNext, ;
         _HixAdminLoginCsrfIssue( oReq ) ), 429, "html" )
      RETURN NIL
   ENDIF

   // [A8] CSRF del propio form de login. Sin esto, un atacante podía
   // montar un POST cross-site con credenciales válidas obtenidas por
   // otra vía (p.ej. phishing) y heredar la cookie hix_admin del
   // usuario víctima en su propio navegador.
   IF ! _HixAdminLoginCsrfCheck( oReq, cCsrfPost )
      lw( _( "ADMIN_LOGIN_FAILED", cUser + " [CSRF]" ) )
      oReq:Respond( _HixAdminLoginPage( _( 'ADMIN_ERR_CSRF' ), cNext, ;
         _HixAdminLoginCsrfIssue( oReq ) ), 403, "html" )
      RETURN NIL
   ENDIF

   cAdminUser   := UConfig( "admin", "user",       "" )
   cAdminSecret := UConfig( "admin", "secret",     "" )
   nMinutes     := UConfig( "session", "lifetime", 60 )

   IF Lower( cUser ) == Lower( cAdminUser ) .AND. ;
         _HixAdminVerifyPassword( cPass )

      _HixAdminLoginReset( cKey )

      // Rehash transparente si el registro quedó obsoleto (coste bajo o legacy).
      _HixAdminMaybeRehash( cPass )

      // Re-leer secret por si el upgrade legacy lo rotó.
      cAdminSecret := UConfig( "admin", "secret", "" )

      nTs        := _HixNowSecs()
      // [A5] JTI aleatorio + firma sobre ts:jti. Formato: nTs:cJti:cSign.
      // El servidor mantiene lista de revocación en memoria (purgado en
      // logout). Sin JTI, dos nTs iguales (misma seg) producían tokens
      // indistinguibles y logout no podía revocar solo uno.
      cCookieVal := _HixAdminNewJti()
      // [A-09] JTI vacío = CSPRNG no disponible en prod → rechazamos
      // emitir el cookie admin en vez de firmar un identificador predecible.
      IF Empty( cCookieVal )
         le( "admin_login_abort: CSPRNG no disponible (A-09 fail-closed)" )
         oReq:Respond( _HixAdminLoginPage( _( 'ADMIN_ERR_CREDENTIALS' ), cNext, ;
            _HixAdminLoginCsrfIssue( oReq ) ), 503, "html" )
         RETURN NIL
      ENDIF
      cSign      := _HixAdminSign( cAdminSecret, nTs, cCookieVal )
      cCookieVal := hb_NToS( nTs ) + ":" + cCookieVal + ":" + cSign
      HIX_SetCookie( oReq, "hix_admin", cCookieVal, nMinutes * 60, "Strict" )
      oReq:Redirect( iif( Empty( cNext ), HIX_PATH_STATUS, cNext ) )

   ELSE

      _HixAdminLoginRecordFail( cKey )
      lw( _( "ADMIN_LOGIN_FAILED", cUser ) )
      oReq:Respond( _HixAdminLoginPage( _( 'ADMIN_ERR_CREDENTIALS' ), cNext, ;
         _HixAdminLoginCsrfIssue( oReq ) ), 401, "html" )

   ENDIF

RETURN NIL

// ============================================================
// HIX_AdminLogout — GET /hix-logout
// ============================================================
FUNCTION HIX_AdminLogout( oReq )

   LOCAL cCookie := oReq:Cookie( "hix_admin", "" )
   LOCAL aParts

   // [A5] Revocar el JTI en el servidor antes de borrar la cookie. Sin
   // esto, alguien con copia del cookie seguía autenticándose porque
   // "logout" solo tocaba el navegador.
   IF ! Empty( cCookie )
      aParts := hb_ATokens( cCookie, ":" )
      IF Len( aParts ) >= 3
         _HixAdminRevokeJti( aParts[ 2 ], Val( aParts[ 1 ] ) )
      ENDIF
   ENDIF

   HIX_SetCookie( oReq, "hix_admin", "", - 1 )
   oReq:Redirect( HIX_PATH_LOGIN )

RETURN NIL

// ============================================================
// HIX_AdminSetupGet — GET /hix-setup
// ============================================================
FUNCTION HIX_AdminSetupGet( oReq )

   IF _HixAdminHasCredentials()

      oReq:Redirect( HIX_PATH_LOGIN )
      RETURN NIL

   ENDIF

   oReq:Respond( _HixAdminSetupPage( "" ), 200, "html" )

RETURN NIL

// ============================================================
// HIX_AdminSetupPost — POST /hix-setup
// ============================================================
FUNCTION HIX_AdminSetupPost( oReq )

   LOCAL hForm  := oReq:FormBody()
   LOCAL cUser  := AllTrim( hb_HGetDef( hForm, "user",      "" ) )
   LOCAL cPass  := hb_HGetDef( hForm, "password",  "" )
   LOCAL cPass2 := hb_HGetDef( hForm, "password2", "" )
   LOCAL cErr   := ""

   IF _HixAdminHasCredentials()

      oReq:Respond( _HixAdminSetupPage( _( 'ADMIN_ERR_ALREADY_CONFIGURED' ) ), 409, "html" )
      RETURN NIL

   ENDIF

   IF cPass != cPass2
      oReq:Respond( _HixAdminSetupPage( _( 'ADMIN_ERR_PASSWORD_MISMATCH' ) ), 422, "html" )
      RETURN NIL
   ENDIF

   IF ! _HixAdminSetupApply( cUser, cPass, @cErr )

      DO CASE
         CASE cErr == "user_empty"      ; cErr := _( 'ADMIN_ERR_USER_EMPTY' )
         CASE cErr == "password_short"  ; cErr := _( 'ADMIN_ERR_PASSWORD_SHORT' )
         OTHERWISE                      ; cErr := _( 'ADMIN_ERR_ALREADY_CONFIGURED' )
      ENDCASE
      oReq:Respond( _HixAdminSetupPage( cErr ), 422, "html" )
      RETURN NIL

   ENDIF

   oReq:Redirect( HIX_PATH_LOGIN )

RETURN NIL

// ============================================================
// HIX_AdminSetupApi — POST /hix-setup-api
// Variante JSON de /hix-setup. Solo responde si no hay credenciales.
// Body: JSON { user, password }  o form-urlencoded user=...&password=...
// ============================================================
FUNCTION HIX_AdminSetupApi( oReq )

   LOCAL hBody := NIL
   LOCAL cUser := ""
   LOCAL cPass := ""
   LOCAL cErr  := ""

   IF _HixAdminHasCredentials()
      oReq:Respond( { "ok" => .F., "error" => "already_configured" }, 409, "json" )
      RETURN NIL
   ENDIF

   IF oReq:IsJson()
      hBody := oReq:JsonBody()
   ENDIF
   IF ! HB_ISHASH( hBody )
      hBody := oReq:FormBody()
   ENDIF
   IF ! HB_ISHASH( hBody )
      hBody := { => }
   ENDIF

   cUser := AllTrim( hb_HGetDef( hBody, "user",     "" ) )
   cPass := hb_HGetDef( hBody, "password", "" )

   IF ! _HixAdminSetupApply( cUser, cPass, @cErr )
      oReq:Respond( { "ok" => .F., "error" => cErr }, ;
                    iif( cErr == "already_configured", 409, 422 ), "json" )
      RETURN NIL
   ENDIF

   oReq:Respond( { "ok" => .T., "user" => cUser }, 201, "json" )

RETURN NIL

// ============================================================
// Internos
// ============================================================

STATIC FUNCTION _HixAdminHasCredentials()

   LOCAL cUser := UConfig( "admin", "user", "" )

   IF Empty( cUser )
      RETURN .F.
   ENDIF

   // Nuevo formato (v2.5.1+): passhash. Legacy (v2.5.0): password.
RETURN ! Empty( UConfig( "admin", "passhash", "" ) ) .OR. ;
       ! Empty( UConfig( "admin", "password", "" ) )

// ============================================================
// [C-01 segunda pasada] HIX_AdminConfigIsHalfBaked —
// .T. si admin está en un estado peligroso: existen user o secret
// pero faltan tanto passhash (PBKDF2) como password (legacy). Un
// admin así hace que HIX_AdminCheck redirija a /hix-setup y el
// primero en golpearlo se instale como admin sin autenticación.
// Público para que Start() lo use como gate y el test lo verifique
// sin arrancar el servidor.
// ============================================================
FUNCTION HIX_AdminConfigIsHalfBaked()

   LOCAL lEnabled := UConfig( "admin", "enabled", .F. )
   LOCAL cUser    := AllTrim( UConfig( "admin", "user",     "" ) )
   LOCAL cSecret  := AllTrim( UConfig( "admin", "secret",   "" ) )
   LOCAL cHash    := AllTrim( UConfig( "admin", "passhash", "" ) )
   LOCAL cLegacy  := AllTrim( UConfig( "admin", "password", "" ) )

   IF ! lEnabled
      RETURN .F.
   ENDIF

   IF Empty( cUser ) .AND. Empty( cSecret )
      RETURN .F.
   ENDIF

RETURN Empty( cHash ) .AND. Empty( cLegacy )

// Aplica user/password en hix.json. Devuelve .T. si OK; si falla rellena cErr
// con un código estable: "already_configured" | "user_empty" | "password_short" |
// "hash_failure".
STATIC FUNCTION _HixAdminSetupApply( cUser, cPass, cErr )

   LOCAL hCfg, hRec
   LOCAL lOk := .F.

   cErr := ""

   // [H7] mínimo configurable via admin.password_min_length (default 12).
   DO CASE
      CASE Empty( cUser )                              ; cErr := "user_empty"     ; RETURN .F.
      CASE Len( cPass ) < _HixAdminPasswordMin()       ; cErr := "password_short" ; RETURN .F.
   ENDCASE

   hRec := HIX_PasswordHash( cPass )
   IF hRec == NIL
      cErr := "hash_failure"
      RETURN .F.
   ENDIF

   // [A6] Check-and-set bajo mutex: elimina la race entre dos POST
   // /hix-setup concurrentes que superen el check sin lock y acaben
   // ambos escribiendo credenciales distintas.
   hb_mutexLock( s_mtxAdminSetup )

   IF _HixAdminHasCredentials()
      cErr := "already_configured"
      hb_mutexUnlock( s_mtxAdminSetup )
      RETURN .F.
   ENDIF

   hCfg := HIX_GetConfig()
   hCfg[ "admin" ][ "user" ]   := cUser
   hCfg[ "admin" ][ "secret" ] := _HixAdminNewSecret()
   IF Empty( hCfg[ "admin" ][ "secret" ] )
      hCfg[ "admin" ][ "user" ] := ""
      cErr := "hash_failure"
      hb_mutexUnlock( s_mtxAdminSetup )
      RETURN .F.
   ENDIF
   hCfg[ "admin" ][ "passalg" ]  := hRec[ "PASSALG" ]
   hCfg[ "admin" ][ "passiter" ] := hRec[ "PASSITER" ]
   hCfg[ "admin" ][ "salt" ]     := hRec[ "SALT" ]
   hCfg[ "admin" ][ "passhash" ] := hRec[ "PASSHASH" ]

   IF hb_HHasKey( hCfg[ "admin" ], "password" )
      hb_HDel( hCfg[ "admin" ], "password" )
   ENDIF

   HIX_SaveConfig()

   l( "Admin configurado para usuario: " + cUser )
   lOk := .T.

   hb_mutexUnlock( s_mtxAdminSetup )

RETURN lOk

// Genera un secret fresco (32 chars hex, 16 bytes de entropía).
// Usa OpenSSL RAND_bytes vía _HIX_PASSWORDSALT. Si libcrypto no está
// disponible devuelve "" y _HixAdminSetupApply reporta hash_failure.
STATIC FUNCTION _HixAdminNewSecret()

   LOCAL cSalt := _HIX_PASSWORDSALT()

   IF HB_ISSTRING( cSalt ) .AND. Len( cSalt ) == 16
      RETURN Lower( hb_StrToHex( cSalt ) )
   ENDIF

RETURN ""

// Verifica password contra formato nuevo (PBKDF2) o legacy (HMAC-SHA256).
// Legacy upgrade se dispara desde HIX_AdminLoginPost via _HixAdminMaybeRehash.
STATIC FUNCTION _HixAdminVerifyPassword( cPass )

   LOCAL hRec, cLegacyPass, cLegacySecret

   // 1) Nuevo formato PBKDF2
   IF ! Empty( UConfig( "admin", "passhash", "" ) )
      hRec := { ;
         "PASSALG"  => UConfig( "admin", "passalg",  "" ), ;
         "PASSITER" => UConfig( "admin", "passiter", 0  ), ;
         "SALT"     => UConfig( "admin", "salt",     "" ), ;
         "PASSHASH" => UConfig( "admin", "passhash", "" )  ;
      }
      RETURN HIX_PasswordVerify( cPass, hRec )
   ENDIF

   // 2) Legacy v2.5.0 — HMAC-SHA256(pass, secret), constant-time compare.
   // [H7] admin.disable_legacy_login = .T. corta este camino: ningún
   // registro legacy puede autenticarse. El operador debe rotar la
   // credencial antes de activar el flag.
   IF _HixAdminLegacyDisabled()
      RETURN .F.
   ENDIF

   cLegacyPass   := UConfig( "admin", "password", "" )
   cLegacySecret := UConfig( "admin", "secret",   "" )

   IF Empty( cLegacyPass ) .OR. Empty( cLegacySecret )
      RETURN .F.
   ENDIF

RETURN HIX_ConstantEq( Lower( hb_HMAC_SHA256( cPass, cLegacySecret ) ), ;
                       Lower( cLegacyPass ) )

// Rehash transparente al login OK:
// - Legacy → PBKDF2 + nuevo secret (invalida cookies previas).
// - PBKDF2 con coste obsoleto → re-deriva con nRounds vigente.
STATIC FUNCTION _HixAdminMaybeRehash( cPass )

   LOCAL hCfg, hRec, hRecNew, lLegacy

   lLegacy := Empty( UConfig( "admin", "passhash", "" ) ) .AND. ;
              ! Empty( UConfig( "admin", "password", "" ) )

   IF ! lLegacy
      hRec := { ;
         "PASSALG"  => UConfig( "admin", "passalg",  "" ), ;
         "PASSITER" => UConfig( "admin", "passiter", 0  ), ;
         "SALT"     => UConfig( "admin", "salt",     "" ), ;
         "PASSHASH" => UConfig( "admin", "passhash", "" )  ;
      }
      IF ! HIX_PasswordNeedsRehash( hRec )
         RETURN NIL
      ENDIF
   ENDIF

   hRecNew := HIX_PasswordHash( cPass )
   IF hRecNew == NIL
      RETURN NIL
   ENDIF

   hCfg := HIX_GetConfig()
   hCfg[ "admin" ][ "passalg" ]  := hRecNew[ "PASSALG" ]
   hCfg[ "admin" ][ "passiter" ] := hRecNew[ "PASSITER" ]
   hCfg[ "admin" ][ "salt" ]     := hRecNew[ "SALT" ]
   hCfg[ "admin" ][ "passhash" ] := hRecNew[ "PASSHASH" ]

   IF lLegacy
      // Rotar secret: invalida cookies emitidas con el secret viejo.
      hCfg[ "admin" ][ "secret" ] := _HixAdminNewSecret()
      IF hb_HHasKey( hCfg[ "admin" ], "password" )
         hb_HDel( hCfg[ "admin" ], "password" )
      ENDIF
      lw( "Admin password upgraded from legacy HMAC to PBKDF2" )
   ELSE
      l( "Admin password record upgraded" )
   ENDIF

   HIX_SaveConfig()

RETURN NIL

STATIC FUNCTION _HixNowSecs()
RETURN ( Date() - hb_SToD( "19700101" ) ) * 86400 + Int( Seconds() )

STATIC FUNCTION _HixAdminSign( cSecret, nTs, cJti )
   // [A5] Firma HMAC sobre nTs:cJti. cJti es opcional para que llamadas
   // antiguas sigan compilando; si falta, firma vacía (nunca debería
   // pasar tras A5, pero mantiene el símbolo estable).
   hb_default( @cJti, "" )
RETURN Lower( hb_HMAC_SHA256( hb_NToS( nTs ) + ":" + cJti, cSecret ) )

// [A5] JTI aleatorio: 32 hex (128 bits) a partir de reloj + millis + random.
// [H13] Random proviene de HIX_EntropyChunk (OS CSPRNG → RAND_bytes).
// [A-09] Sin CSPRNG en prod: NIL propaga como "" para que el emisor
// del token admin rechace emitirlo.
STATIC FUNCTION _HixAdminNewJti()
   LOCAL cEntropy, cMsg
   cEntropy := HIX_EntropyChunk()
   IF cEntropy == NIL
      RETURN ""
   ENDIF
   cMsg := hb_NToS( _HixNowSecs()     ) + ":" + ;
           hb_NToS( hb_MilliSeconds() ) + ":" + ;
           cEntropy
RETURN Left( Lower( hb_HMAC_SHA256( cMsg, "hix-admin-jti" ) ), 32 )

// [A5] Marca el JTI como revocado, con epoch de expiración para poder
// purgarlo más tarde. Si nTs==0 asume ahora.
STATIC PROCEDURE _HixAdminRevokeJti( cJti, nTs )
   LOCAL nExp
   IF Empty( cJti ) .OR. s_hAdminRevoked == NIL ; RETURN ; ENDIF
   nExp := iif( nTs > 0, nTs + 86400, _HixNowSecs() + 86400 )
   hb_mutexLock( s_mtxAdminRev )
   s_hAdminRevoked[ cJti ] := nExp
   hb_mutexUnlock( s_mtxAdminRev )
RETURN

// [A5] .T. si el JTI está revocado. Purga entradas vencidas de paso
// (barato: solo cuando ya se tiene el candado).
STATIC FUNCTION _HixAdminJtiRevoked( cJti )
   LOCAL lRev := .F.
   LOCAL nNow := _HixNowSecs()
   LOCAL aKeys, cKey, i
   IF Empty( cJti ) .OR. s_hAdminRevoked == NIL ; RETURN .F. ; ENDIF
   hb_mutexLock( s_mtxAdminRev )
   aKeys := hb_HKeys( s_hAdminRevoked )
   FOR i := 1 TO Len( aKeys )
      cKey := aKeys[ i ]
      IF s_hAdminRevoked[ cKey ] < nNow
         hb_HDel( s_hAdminRevoked, cKey )
      ENDIF
   NEXT
   lRev := hb_HHasKey( s_hAdminRevoked, cJti )
   hb_mutexUnlock( s_mtxAdminRev )
RETURN lRev

STATIC FUNCTION _HixAdminVerify( cCookie, cSecret, nMinutes )

   LOCAL aParts, nTs, nNow, cJti, cExpected

   IF Empty( cCookie ) .OR. Empty( cSecret )

      RETURN .F.

   ENDIF

   aParts := hb_ATokens( cCookie, ":" )

   // [A5] Formato legacy "nTs:sign" (2 partes) rechazado — forzamos
   // re-login con cookies sin JTI, para que nadie pueda reutilizar
   // cookies emitidas antes del fix sin pasar por revocación.
   IF Len( aParts ) < 3

      RETURN .F.

   ENDIF

   nTs       := Val( aParts[ 1 ] )
   cJti      := aParts[ 2 ]
   cExpected := _HixAdminSign( cSecret, nTs, cJti )

   IF ! HIX_ConstantEq( cExpected, aParts[ 3 ] )

      RETURN .F.

   ENDIF

   nNow := _HixNowSecs()

   // [A5] Rechazar timestamps en el futuro (reloj adelantado del cliente
   // o manipulación). Permitimos 5 minutos de skew.
   IF nTs > nNow + 300

      RETURN .F.

   ENDIF

   // [A5] Revocación servidor (logout).
   IF _HixAdminJtiRevoked( cJti )

      RETURN .F.

   ENDIF

   // [A7] Vida máxima absoluta. nMinutes==0 solía desactivar la caducidad:
   // un token robado vivía para siempre. Ahora 0 significa "usar default"
   // (24h), no "sin caducidad".
   IF nMinutes <= 0
      nMinutes := 1440   // 24 horas
   ENDIF

   IF nNow - nTs > nMinutes * 60

      RETURN .F.

   ENDIF

RETURN .T.

// [A5] Test hook — expone el estado de la lista de revocación.
FUNCTION HIX_AdminRevokedCountForTest()
   LOCAL n := 0
   IF s_hAdminRevoked == NIL ; RETURN 0 ; ENDIF
   hb_mutexLock( s_mtxAdminRev )
   n := Len( s_hAdminRevoked )
   hb_mutexUnlock( s_mtxAdminRev )
RETURN n

FUNCTION HIX_AdminRevokedResetForTest()
   IF s_hAdminRevoked == NIL ; RETURN NIL ; ENDIF
   hb_mutexLock( s_mtxAdminRev )
   s_hAdminRevoked := { => }
   hb_mutexUnlock( s_mtxAdminRev )
RETURN NIL

// ============================================================
// [A8] Rate limit del login admin
// ============================================================

// Carga los parámetros desde hix.json (opt-in). Llamada barata: solo
// leer tres claves y sobrescribir cuando llegan > 0.
STATIC PROCEDURE _HixAdminLoadLoginLimits()
   LOCAL nMax, nWin, nLock
   nMax  := UConfig( "admin", "login_max_attempts", 0 )
   nWin  := UConfig( "admin", "login_window_s",     0 )
   nLock := UConfig( "admin", "login_lockout_s",    0 )
   IF ValType( nMax  ) == "N" .AND. nMax  > 0 ; s_nAdminLoginMax     := nMax  ; ENDIF
   IF ValType( nWin  ) == "N" .AND. nWin  > 0 ; s_nAdminLoginWindow  := nWin  ; ENDIF
   IF ValType( nLock ) == "N" .AND. nLock > 0 ; s_nAdminLoginLockout := nLock ; ENDIF
RETURN

// .T. si la combinación IP+user está bloqueada ahora.
STATIC FUNCTION _HixAdminLoginIsLocked( cKey )
   LOCAL hEntry, nNow := _HixNowSecs()
   LOCAL lLocked := .F.
   IF s_hAdminLoginAttempts == NIL ; RETURN .F. ; ENDIF
   hb_mutexLock( s_mtxAdminLogin )
   IF hb_HHasKey( s_hAdminLoginAttempts, cKey )
      hEntry := s_hAdminLoginAttempts[ cKey ]
      IF hb_HGetDef( hEntry, "locked_until", 0 ) > nNow
         lLocked := .T.
      ENDIF
   ENDIF
   hb_mutexUnlock( s_mtxAdminLogin )
RETURN lLocked

// Registra un fallo. Si el contador alcanza s_nAdminLoginMax dentro
// de s_nAdminLoginWindow segundos, activa el bloqueo.
STATIC PROCEDURE _HixAdminLoginRecordFail( cKey )
   LOCAL hEntry, nNow := _HixNowSecs()
   IF s_hAdminLoginAttempts == NIL ; RETURN ; ENDIF
   hb_mutexLock( s_mtxAdminLogin )
   IF ! hb_HHasKey( s_hAdminLoginAttempts, cKey )
      hEntry := { "count" => 0, "first" => nNow, "locked_until" => 0 }
      s_hAdminLoginAttempts[ cKey ] := hEntry
   ELSE
      hEntry := s_hAdminLoginAttempts[ cKey ]
      // Si la ventana expiró, reiniciar contador.
      IF nNow - hb_HGetDef( hEntry, "first", nNow ) > s_nAdminLoginWindow
         hEntry[ "count" ] := 0
         hEntry[ "first" ] := nNow
         hEntry[ "locked_until" ] := 0
      ENDIF
   ENDIF
   hEntry[ "count" ] := hb_HGetDef( hEntry, "count", 0 ) + 1
   IF hEntry[ "count" ] >= s_nAdminLoginMax
      hEntry[ "locked_until" ] := nNow + s_nAdminLoginLockout
   ENDIF
   hb_mutexUnlock( s_mtxAdminLogin )
RETURN

// Resetea el contador tras un login OK o manualmente desde test.
STATIC PROCEDURE _HixAdminLoginReset( cKey )
   IF s_hAdminLoginAttempts == NIL ; RETURN ; ENDIF
   hb_mutexLock( s_mtxAdminLogin )
   IF hb_HHasKey( s_hAdminLoginAttempts, cKey )
      hb_HDel( s_hAdminLoginAttempts, cKey )
   ENDIF
   hb_mutexUnlock( s_mtxAdminLogin )
RETURN

// Emite un token CSRF + cookie "hix_csrf_login" (TTL corto) para el
// formulario de login. No depende de sesión: el binding lo hace la
// propia cookie, que debe coincidir con el value del form.
STATIC FUNCTION _HixAdminLoginCsrfIssue( oReq )
   LOCAL cToken
   cToken := HIX_TokenMake( HIX_TokenGenRandom( 16 ), HIX_KeyGet( "csrf", "" ) )
   IF Empty( cToken ) ; RETURN "" ; ENDIF
   HIX_SetCookie( oReq, "hix_csrf_login", cToken, 600, "Strict" )
RETURN cToken

// Valida que el token del form coincida con la cookie y la firma HMAC
// (TTL 10 min). Rechaza si cualquiera de los dos falla.
STATIC FUNCTION _HixAdminLoginCsrfCheck( oReq, cPost )
   LOCAL cCookie
   IF Empty( cPost ) ; RETURN .F. ; ENDIF
   cCookie := oReq:Cookie( "hix_csrf_login", "" )
   IF Empty( cCookie )            ; RETURN .F. ; ENDIF
   IF ! HIX_ConstantEq( cCookie, cPost ) ; RETURN .F. ; ENDIF
RETURN HIX_TokenValid( cPost, 600, HIX_KeyGet( "csrf", "" ) )

// ------------------------------------------------------------
// Test hooks A8
// ------------------------------------------------------------
FUNCTION HIX_AdminLoginAttemptsResetForTest()
   IF s_hAdminLoginAttempts == NIL ; RETURN NIL ; ENDIF
   hb_mutexLock( s_mtxAdminLogin )
   s_hAdminLoginAttempts := { => }
   hb_mutexUnlock( s_mtxAdminLogin )
RETURN NIL

FUNCTION HIX_AdminLoginGetAttemptsForTest( cKey )
   LOCAL hEntry := NIL
   IF s_hAdminLoginAttempts == NIL ; RETURN NIL ; ENDIF
   hb_mutexLock( s_mtxAdminLogin )
   IF hb_HHasKey( s_hAdminLoginAttempts, cKey )
      hEntry := hb_HClone( s_hAdminLoginAttempts[ cKey ] )
   ENDIF
   hb_mutexUnlock( s_mtxAdminLogin )
RETURN hEntry

FUNCTION HIX_AdminLoginSetLimitsForTest( nMax, nWindow, nLockout )
   IF ValType( nMax     ) == "N" .AND. nMax     > 0 ; s_nAdminLoginMax     := nMax     ; ENDIF
   IF ValType( nWindow  ) == "N" .AND. nWindow  > 0 ; s_nAdminLoginWindow  := nWindow  ; ENDIF
   IF ValType( nLockout ) == "N" .AND. nLockout > 0 ; s_nAdminLoginLockout := nLockout ; ENDIF
RETURN NIL

// ============================================================
// HTML — páginas autocontenidas sin CDN
// ============================================================

STATIC FUNCTION _HixAdminCss()

   LOCAL cHtml := ''

BLOCK TO cHtml RAW
<style>
   * { margin:0;padding:0;box-sizing:border-box }
  
   body { 
      font-family:system-ui,sans-serif;
      background:#f0f4f8;
      display:flex;
      align-items:center;
      justify-content:center;
      min-height:100vh
   }
   
   .card { 
      background:#fff;
      border-radius:8px;
      box-shadow:0 2px 12px rgba(0,0,0,.1);
      padding:2rem;
      width:100%;
      max-width:380px;
      box-shadow: 5px 5px 5px lightgray;
   }
   
   h1 { 
      font-size:1.4rem;
      font-weight:700;
      color:#2d3748;
      margin-bottom:1.5rem;
      text-align:center;
   }
   
   label { 
      display:block;
      font-size:.85rem;
      color:#4a5568;
      margin-bottom:.25rem;
      margin-top:.75rem;
   }
   
   input { 
      width:100%;
      padding:.55rem .75rem;
      border:1px solid #cbd5e0;
      border-radius:5px;
      font-size:.95rem;
      outline:none;
   }
   
   input:focus { 
      border-color:#667eea;
   }
   
   button { 
      width:100%;
      margin-top:1.25rem;
      padding:.65rem;
      background:#667eea;
      color:#fff;
      border:none;
      border-radius:5px;
      font-size:1rem;
      font-weight:600;
      cursor:pointer 
   }
   
   button:hover { background:#5a67d8 }
   
   .err { 
      background:#fff5f5;
      color:#c53030;
      border:1px solid #fed7d7;
      border-radius:5px;
      padding:.6rem .75rem;
      margin-bottom:.75rem;
      font-size:.875rem
   }
   
   .logo { 
      text-align:center;
      font-size:1.8rem;
      font-weight:700;
      color:#667eea;
      margin-bottom:.25rem
   }
   
   .sub { 
      text-align:center;
      font-size:.8rem;
      color:#a0aec0;
      margin-bottom:1.5rem 
   }
</style>
ENDTEXT 

RETURN cHtml 

STATIC FUNCTION _HixAdminLoginPage( cError, cNext, cCsrf )
   LOCAL cErr  := ""
   LOCAL cHtml := ''
   LOCAL cCss  := _HixAdminCss()

   hb_default( @cNext, HIX_PATH_STATUS )
   hb_default( @cCsrf, "" )

   IF ! Empty( cError )
      cErr := "<div class='err'>" + UHtmlEncode( cError ) + "</div>"
   ENDIF

   BLOCK TO cHtml RAW PARAMS cCss, cErr, cNext, cCsrf
<!DOCTYPE html>
<html>
<head>
   <meta charset='utf-8'>
   <title>HIX Admin</title>
   <$ cCss $>
</head>
<body>
   <div class='card'>
   <div class='logo'>HIX</div>
   <div class='sub'><$ _( 'ADMIN_PANEL_TITLE' ) $></div>
   <$ cErr $>
   <form method='POST' action='/hix-login'>
      <input type='hidden' name='next'  value='<$ UHtmlEncode( cNext ) $>'>
      <input type='hidden' name='_csrf' value='<$ cCsrf $>'>

      <label><$ _( 'ADMIN_LABEL_USER' ) $></label>
      <input type='text' name='user' autocomplete='username' autofocus>

      <label><$ _( 'ADMIN_LABEL_PASSWORD' ) $></label>
      <input type='password' name='password' autocomplete='current-password'>

      <button type='submit'><$ _( 'ADMIN_BTN_LOGIN' ) $></button>
   </form>
   </div>
</body>
</html>
   ENDTEXT

RETURN cHtml
    

STATIC FUNCTION _HixAdminSetupPage( cError )
   LOCAL cErr := ""
   LOCAL cHtml := ''
   LOCAL cCss  := _HixAdminCss()    
   
   IF ! Empty( cError )
      cErr := "<div class='err'>" + UHtmlEncode( cError ) + "</div>"
   ENDIF
   
BLOCK TO cHtml RAW PARAMS cCss, cErr
<!DOCTYPE html>
<html>
<head>   
   <meta charset='utf-8'>
   <title>HIX Admin</title>
   <$ cCss $>
</head>
<body>
<div class='card'>
   <div class='logo'>HIX</div>
   <div class='sub'><$ _( 'ADMIN_SETUP_TITLE' ) $></div>
   <$ cErr $>
   <form method='POST' action='/hix-setup'>
   
      <label><$ _( 'ADMIN_LABEL_USER' ) $></label>
      <input type='text' name='user' autocomplete='username' autofocus>
      
      <label><$ _( 'ADMIN_LABEL_PASSWORD' ) $></label>
      <input type='password' name='password' autocomplete='new-password'>
      
      <label><$ _( 'ADMIN_LABEL_CONFIRM_PASSWORD' ) $></label>
      <input type='password' name='password2' autocomplete='new-password'>
      
      <button type='submit'><$ _( 'ADMIN_BTN_CREATE' ) $></button>
   </form>
</div>
</body>
</html>
ENDTEXT

RETURN cHtml

// ============================================================
// [H7] _HixAdminPasswordMin — mínimo configurable via
// admin.password_min_length. Nunca baja de 8 (hard floor
// aunque el operador configure menos).
// ============================================================
STATIC FUNCTION _HixAdminPasswordMin()
   LOCAL nMin := hb_defaultValue( UConfig( "admin", "password_min_length", 12 ), 12 )
   IF ValType( nMin ) != "N" .OR. nMin < 8
      nMin := 8
   ENDIF
RETURN nMin

// ============================================================
// [H7] _HixAdminLegacyDisabled — .T. si admin.disable_legacy_login
// está activo. Null-safe.
// ============================================================
STATIC FUNCTION _HixAdminLegacyDisabled()
RETURN hb_defaultValue( UConfig( "admin", "disable_legacy_login", .F. ), .F. )

// ============================================================
// [H7] HIX_AdminPasswordMinForTest — expone el mínimo efectivo
// para regresión unitaria.
// ============================================================
FUNCTION HIX_AdminPasswordMinForTest()
RETURN _HixAdminPasswordMin()

// ============================================================
// [H7] HIX_AdminSetupApplyForTest — wrapper público de
// _HixAdminSetupApply. Devuelve el código de error (vacío si
// OK). NO usar en código de aplicación.
// ============================================================
FUNCTION HIX_AdminSetupApplyForTest( cUser, cPass )
   LOCAL cErr := ""
   _HixAdminSetupApply( cUser, cPass, @cErr )
RETURN cErr

// ============================================================
// [H7] HIX_AdminVerifyPasswordForTest — wrapper sobre
// _HixAdminVerifyPassword. Para validar el bloqueo del camino
// legacy al activar admin.disable_legacy_login.
// ============================================================
FUNCTION HIX_AdminVerifyPasswordForTest( cPass )
RETURN _HixAdminVerifyPassword( cPass )
