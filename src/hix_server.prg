/*-----------------------------------------------------------
  File ......: hix_server.prg
  Author.....: Carles Aubia Floresvi (Charly 9000)
  Created....: 2026-04-21
  Description: THixServer - Harbour Web Server
  License....: This Source Code Form is subject to the terms of the
               Mozilla Public License, v. 2.0. (https://mozilla.org/MPL/2.0/).
               Copyright (c) 2026 Carles Aubia Floresví - HIX Server Project
 -----------------------------------------------------------*/
#DEFINE HIX_VERSION_SERVER                "2.8"
#DEFINE HIX_SUBVERSION_SERVER             ""        // ".07"
#DEFINE HIX_LOG_MODULE HIX_MOD_SERVER
#DEFINE SW_SHOW                              5

#INCLUDE "hix_logger.ch"
#INCLUDE "hix_const.ch"
#INCLUDE "hix_external.ch"

#INCLUDE "hbssl.ch"



STATIC slStopRequested := .F.
STATIC slProxied       := .F.
STATIC snServerCount   := 0   // # instancias New() — la 1a posee globales, el resto no
STATIC sbLifecycle     := NIL // hook global {|cState, cLabel| ...} — nil = deshabilitado
STATIC slDormantHixstyle := .F. // www/config.json existe pero hixstyle.enabled=false

// A2.01 — mutex de proceso que sincroniza el acceso a las 4 STATIC de lifecycle.
// Creado single-threaded en INIT PROCEDURE (antes de main → antes de spawn de workers).
STATIC shServerMutex := NIL

INIT PROCEDURE _HixServerBoot()
   shServerMutex := hb_mutexCreate()
RETURN


CLASS THixServer

   // Estado
   DATA hSocket       INIT NIL
   DATA oSrvSocket    INIT NIL
   DATA lRunning      INIT .F.
   DATA lStarted      INIT .F.
   DATA lOwnsGlobals  INIT .T.
   DATA hThread       INIT NIL
   // Pools
   DATA oPoolHTTP     INIT NIL
   DATA oPoolWS       INIT NIL
   DATA oPoolOtros    INIT NIL
   DATA oPoolHix      INIT NIL
   // Cola de rutas registradas antes de Start()
   DATA aRouteQueue   INIT {}
   // Dispatcher para rutas con accion de fichero (.prg/.hrb/.jpg...)
   // Si es NIL se crea automaticamente apuntando a "public/"
   DATA oDispatcher   INIT NIL
   // Handler de error de aplicacion: {|oErr, oReq| ...}
   DATA bOnError      INIT NIL
   // Callbacks WebSocket: {|oConn| ...} / {|oConn, cMsg, nOpcode| ...}
   DATA bOnWsConnect  INIT NIL
   DATA bOnWsMessage  INIT NIL
   DATA bOnWsClose    INIT NIL

   DATA bInit          INIT {| oSrv | ShowInit( oSrv ) }
   DATA bPreEnd        INIT {| oSrv | ShowPreEnd( oSrv ) }
   DATA bPostEnd       INIT {| oSrv | ShowPostEnd( oSrv ) }

   DATA lShowInfo       INIT .T.

   METHOD New( hOverrides )
   METHOD Start()
   METHOD Stop()
   METHOD SetFirewall( cFilter, cMode )

   // ---- API de rutas ----
   METHOD AddRoute( cName, cPattern, bAction, cMethod, cMw, cScope, uCargo, lStream )
   METHOD AddRouteGet(    cName, cPattern, bAction, cMw, cScope, uCargo, lStream )
   METHOD AddRoutePost(   cName, cPattern, bAction, cMw, cScope, uCargo, lStream )
   METHOD AddRoutePut(    cName, cPattern, bAction, cMw, cScope, uCargo, lStream )
   METHOD AddRouteDelete( cName, cPattern, bAction, cMw, cScope, uCargo, lStream )
   METHOD DeleteRoute( cName )
   METHOD AddRouteGroup( cPrefix, cMw, cScope, bBlock )
   METHOD Use( xMw, cName )
   METHOD SetRouteHandler( cEvent, bAction )
   METHOD RouteList()
   METHOD DenyDir(  cDir )
   METHOD AllowDir( cDir, lAllowExec )
   METHOD RoutePermissions()
   METHOD ShowRoutePermissions()

   HIDDEN:
   METHOD _Init()
   METHOD _InitPools()
   METHOD _BindListen()
   METHOD _AcceptLoop()
   METHOD _DestroyPools()
   METHOD _FlushRouteQueue()
   METHOD _GetDispatcher()

ENDCLASS

// New — hOverrides opcional. La configuracion vive en el hash global cargado por HIX_LoadConfig().
// La primera instancia del proceso es la duena de los globales (logger, metrics, access log).
// Las siguientes (sub-servers en tests, etc.) ponen lOwnsGlobals=.F. para no machacarlos.
// hOverrides: hash { cSection => { cKey => xVal, ... }, ... } — merge sobre la config global.
// Sub-servers ignoran hOverrides para no contaminar al server dueno.
METHOD New( hOverrides ) CLASS THixServer

   snServerCount++

   IF snServerCount > 1

      ::lOwnsGlobals := .F.

   ENDIF

   IF HB_ISHASH( hOverrides ) .AND. Len( hOverrides ) > 0 .AND. ::lOwnsGlobals

      HIX_LoadConfig()
      HIX_ConfigMerge( hOverrides )

   ENDIF

RETURN Self

// HIX_ConfigMerge — merge dos niveles sobre el hash global de config.
// Solo mutan las claves presentes en hOverrides; el resto queda intacto.
// Se usa desde THixServer:New(hOverrides) y es testeable directamente.
FUNCTION HIX_ConfigMerge( hOverrides )

   LOCAL hCfg, cSection, hSection, cKey

   IF ! HB_ISHASH( hOverrides ) .OR. Len( hOverrides ) == 0

      RETURN NIL

   ENDIF

   hCfg := HIX_GetConfig()

   IF ! HB_ISHASH( hCfg )

      hCfg := { => }

   ENDIF

   FOR EACH hSection IN hOverrides

      cSection := hSection:__enumKey()

      IF ! HB_ISHASH( hSection )

         LOOP

      ENDIF

      IF ! hb_HHasKey( hCfg, cSection )

         hCfg[ cSection ] := { => }

      ENDIF

      FOR EACH cKey IN hb_HKeys( hSection )

         hCfg[ cSection ][ cKey ] := hSection[ cKey ]

      NEXT

   NEXT

   HIX_SetConfig( hCfg )

RETURN NIL

// Start — no bloqueante. Lanza el accept loop en hilo propio.
METHOD Start( lModal ) CLASS THixServer

   LOCAL cDomain, cBanner, cAppCfg, cHost
   LOCAL nPort

   hb_default( @lModal, .t. )

   // [D20] guard contra doble arranque. Un segundo Start() sin Stop()
   // previo abandonaria el accept loop y los pools del primero
   // (::hThread y ::oPool* se reasignan, los handles quedan huerfanos).
   IF ::lRunning
      lw( "Server:Start() ignored - already running" )
      RETURN Self
   ENDIF

   _HixServerSetStopRequested( .F. )

   _LC( "start", "Init server..." )

   IF ! ::_Init()

      _LC( "off", "Init failed" )
      RETURN Self

   ENDIF

   // Aplicar sets Harbour + config.json ANTES de spawn de pools.
   // Los workers heredan el estado via hb_setClone (vm/thread.c:1109).

   IF UConfig( "hixstyle", "enabled", .F. )

      cAppCfg := UConfig( "paths", "root", "www" ) + "/config.json"

      IF ! File( cAppCfg )

         HIX_ConfigAppReset( HIX_ConfigAppDefaults() )

         IF HIX_ConfigAppSave( cAppCfg )

            HIX_BootLogAdd( "config", "file", .T., cAppCfg + " (auto-created)" )
         ELSE
            HIX_BootLogAdd( "config", "file", .F., "cannot create " + cAppCfg )

         ENDIF

      ELSE

         HIX_ConfigAppLoad( cAppCfg )

         // Backfill new default keys introduced in later versions
         // (non-destructive: never overwrites user values).

         IF HIX_ConfigAppMerge( HIX_ConfigAppDefaults() ) > 0

            HIX_ConfigAppSave( cAppCfg )
            HIX_BootLogAdd( "config", "file", .T., cAppCfg + " (merged defaults)" )
         ELSE
            HIX_BootLogAdd( "config", "file", .T., cAppCfg )

         ENDIF

      ENDIF

      HIX_HarbourConfigApply()

      HIX_KeysLoadFromAppConfig()

      HIX_LoadMiddleware()

      //  Auto-init WDO connection pools declared under "databases" in
      //  config.json. Aborts startup if any declared pool fails to open.
      HIX_InitPoolsFromConfig()

   ENDIF

   // [Instinct I-04] Validar app.env contra whitelist antes de los gates
   // fail-closed. Un typo ("prd", "production", "PROD-stage") no matchea
   // "prod" en Lower/AllTrim → todos los gates posteriores se saltan en
   // silencio. Abortamos aquí con mensaje explícito.
   IF ! _HixServerAppEnvValid()

      _HixRefuseBind( "app.env invalid", ;
         "app.env='" + UConfig( "app", "env", "" ) + ;
         "' not in {dev, prod, staging, test} — fix www/config.json [Instinct I-04]" )
      RETURN Self

   ENDIF

   // [Instinct #3] Verify that every middleware wired up by the operator
   // has a usable key. Runs in both hixstyle and programmatic modes; by
   // then, every *Setup — declarative or Harbour-side — has fired.
   IF ! HIX_ServerCheckRequiredKeys()

      _HixRefuseBind( "Missing required keys", ;
         "required middleware key (jwt/csrf/session) absent, empty, or <32 chars in prod" )
      RETURN Self

   ENDIF

   // [Instinct 2.6.4 #3] Fail-closed: TLS requested but context init
   // failed (missing/invalid cert or key). Without this the bind went
   // through on the plain socket and the server looked "HTTPS ready"
   // from config but was unreachable from any https client — silent.
   IF UConfig( "server", "ssl", .F. ) .AND. ;
      ::oSrvSocket != NIL .AND. ! ::oSrvSocket:lReady

      _HixRefuseBind( "TLS init failed", ;
         "ssl=T but SSL context init FAILED — missing/invalid cert or private key" )
      RETURN Self

   ENDIF

   // [A-05 segunda pasada] Config corrupta: si el hix.json existía
   // pero no parseaba, HIX_LoadConfig levantó s_lCorrupt y cargó defaults
   // en memoria. En prod eso significa arrancar con claves/puertos/firewall
   // de fábrica — pérdida silenciosa de postura de seguridad. Rechazamos el
   // bind y dejamos al operador reparar el JSON (el original está preservado
   // como <file>.corrupt-<ts>). En dev lo permitimos para no bloquear a quien
   // esté editando la config.
   IF Lower( AllTrim( UConfig( "app", "env", "prod" ) ) ) == "prod" .AND. ;
      HIX_ConfigLoadedCorrupt()

      _HixRefuseBind( "Config corrupt", ;
         "hix.json corrupt and env=prod — fix the JSON (or restore from <file>.corrupt-<ts>) [A-05]" )
      RETURN Self

   ENDIF

   // [A-02 segunda pasada] Si HIX_KeysLoadFromAppConfig generó
   // claves pero no pudo persistirlas (path bajo www, fichero no
   // escribible, disco lleno), el store queda sólo en memoria: los
   // tokens firmados morirán al reiniciar y las sesiones se invalidarán
   // en caliente. En prod no es aceptable arrancar en ese estado — el
   // operador debe arreglar HIX_KEYS_FILE antes de volver a atender
   // tráfico. En dev el flag no bloquea para permitir ensayos locales.
   IF Lower( AllTrim( UConfig( "app", "env", "prod" ) ) ) == "prod" .AND. ;
      ! HIX_KeysPersistOk()

      _HixRefuseBind( "Keys not persisted", ;
         "keys generated but not persisted — fix HIX_KEYS_FILE path/permissions and restart [A-02]" )
      RETURN Self

   ENDIF

   // [A-09] Fail-closed: en prod sin OS CSPRNG no arrancamos. Sin
   // RAND_bytes, SID/CSRF/JTI caerían al fallback hb_RandomInt y toda
   // la cadena de identificadores sería predecible. Preferimos no bind
   // a exponer sesiones adivinables.
   IF Lower( AllTrim( UConfig( "app", "env", "prod" ) ) ) == "prod" .AND. ;
      ! HIX_RandAvailable()

      _HixRefuseBind( "CSPRNG unavailable", ;
         "env=prod and OS CSPRNG unavailable — install libcrypto or set env=dev [A-09]" )
      RETURN Self

   ENDIF

   // [C-01 segunda pasada] Admin medio configurado: existe user o
   // secret pero faltan passhash y password. HIX_AdminCheck redirigiría
   // a /hix-setup y el primer visitante se instalaría como admin sin
   // autenticación previa — takeover trivial del panel. Abortamos antes
   // del bind: el operador debe completar las credenciales o limpiar la
   // sección admin a mano. Solo aplica en env=prod — en dev permitimos
   // arrancar para que el flujo /hix-setup funcione durante desarrollo
   // (consistente con A-09 fail-closed arriba).
   IF Lower( AllTrim( UConfig( "app", "env", "prod" ) ) ) == "prod" .AND. ;
      HIX_AdminConfigIsHalfBaked()

      _HixRefuseBind( "Admin half-configured", ;
         "admin section half-configured (user/secret without passhash/password) — complete credentials or remove user/secret [C-01]" )
      RETURN Self

   ENDIF

   _LC( "start", "Init pools..." )

   IF ! ::_InitPools()

      le( _( "SRV_ERR_POOLS_INIT" ) )
      _LC( "off", "Pools failed" )
      RETURN Self

   ENDIF

   nPort := UConfig( "server", "port", 80 )

   _LC( "start", "Bind & listen :" + hb_ntos( nPort ) )

   IF ! ::_BindListen()

      OutStd( _( "SRV_ERR_BIND_PORT", hb_ntos( nPort ) ) + hb_eol() )
      le( _( "SRV_LOG_BIND_PORT", hb_ntos( nPort ) ) )
      ::_DestroyPools()
      _LC( "off", "Bind failed" )
      RETURN Self

   ENDIF

   ::lStarted := .T.

   HIX_ZombieInit()

   ::lRunning := .T.

   _HixCheckDormantHixstyle()

   HIX_Loaders()

   IF ::lShowInfo .AND. ValType( ::bInit ) == "B"

      Eval( ::bInit, SELF )

   ENDIF

   // Independientemente de bInit y ShowInfo, ejecutamos si es necesario HIX_UserInit()
   HIX_UserInit()

   cHost   := UConfig( "server", "host", "localhost" )
   cDomain := iif( cHost == "0.0.0.0", "localhost", cHost )
   cBanner := " => " + cDomain

   IF nPort != 80

      cBanner += " : " + hb_ntos( nPort )

   ENDIF

   l( _( "SRV_LISTENING" ) + cBanner )

   ::hThread := hb_threadStart( {|| ::_AcceptLoop() } )

   IF ::lOwnsGlobals .AND. UConfig( "server", "autostart", .T. )

      HIX_Navigator()

   ENDIF

   HIX_MonitorStart( Self )

   _LC( "on", "Server On :" + hb_ntos( nPort ) )

   IF lModal
   
      // Espera ESC o parada interna (ej. /hix-stop)
      DO WHILE ::lRunning
         IF inkey( 0.5 ) == 27
            EXIT
         ENDIF
      ENDDO   
      
      ::Stop()  

   endif 

RETURN Self

// Stop — cierre ordenado completo. Espera que el accept loop termine.
METHOD Stop() CLASS THixServer

   LOCAL nT0
   LOCAL nAcceptGraceSec := UConfig( "server", "stop_accept_grace_sec", 10 )

   IF ! ::lStarted

      IF ::lOwnsGlobals

         WDO_MetricsClose()
         HIX_MetricsClose()
         HIX_AccessLogClose()
         HIX_ErrorLogClose()
         HIX_LoggerClose()

      ENDIF

      RETURN NIL

   ENDIF

   // [D20] idempotente a nivel de accept loop. Si Stop() ya hizo el
   // join del thread y volvemos a entrar (test, dispatcher /hix-stop
   // disparado en paralelo con shutdown manual), saltar el flujo de
   // join/pools/close para no doble-cerrar.
   IF ! ::lRunning .AND. ::hThread == NIL
      RETURN NIL
   ENDIF

   // Antes de cerrar conexiones...

   HIX_UserExit()

   IF ::lShowInfo .AND. ValType( ::bPreEnd ) == 'B'

      Eval( ::bPreEnd, SELF )

   ENDIF

   _LC( "stop", "Server stopping..." )
   l( _( "SRV_STOPPING" ) )

   ::lRunning := .F.

   IF ::lOwnsGlobals

      _HixServerSetStopRequested( .T. )

   ENDIF

   _LC( "wait", "Joining accept loop..." )

   IF ::hThread != NIL

      nT0 := hb_MilliSeconds()
      // [D20] plazo al join del accept loop. Con el patron antiguo
      // (hb_threadJoin sin timeout), un accept loop colgado dentro del
      // handler de accept bloqueaba el Stop() indefinido. Con
      // hb_threadWait el shutdown garantiza progreso en <=grace segs.
      IF hb_threadWait( ::hThread, nAcceptGraceSec ) == 0
         lw( "Accept loop did not exit in " + hb_NToS( nAcceptGraceSec ) + ;
             "s - forcing quit" )
         hb_threadQuitRequest( ::hThread )
         hb_threadDetach( ::hThread )
      ELSE
         hb_threadJoin( ::hThread )
      ENDIF
      _LC( "wait", "Accept loop joined (" + _FmtElapsed( nT0 ) + ")" )
      ::hThread := NIL

   ENDIF

   _LC( "wait", "Stopping monitor..." )
   nT0 := hb_MilliSeconds()
   HIX_MonitorStop()
   _LC( "wait", "Monitor stopped (" + _FmtElapsed( nT0 ) + ")" )

   _LC( "stop", "Stopping pools..." )
   nT0 := hb_MilliSeconds()
   HIX_EndPoolsFromConfig()
   ::_DestroyPools()
   _LC( "stop", "Pools stopped (" + _FmtElapsed( nT0 ) + ")" )

   IF ::lOwnsGlobals

      WDO_MetricsClose()
      HIX_MetricsClose()
      HIX_AccessLogClose()
      HIX_ErrorLogClose()
      HIX_LoggerClose()

   ENDIF

   _LC( "off", "Server Off" )

   IF ::lShowInfo .AND. ValType( ::bPostEnd ) == 'B'

      Eval( ::bPostEnd, SELF )

   ENDIF

RETURN Self

// ============================================================
// _Init — inicializa todos los subsistemas
// ============================================================
METHOD _Init() CLASS THixServer

   LOCAL oDisp
   LOCAL cDispatchMode
   LOCAL cRoot

   IF ::lOwnsGlobals

      HIX_BootLogReset()
      HIX_LoggerInit( "", HIX_LOG_DEBUG, .T. )
      l( _( "SRV_STARTING" ) )

      HIX_LoadConfig()
      HIX_BootLogAdd( "config", "file", .T., "hix.ini" )

      HIX_LoggerInit( _HixLogPath( UConfig( "log", "file", "hix.log" ) ), ;
         HIX_LogLevelFromStr( UConfig( "log", "level", "info" ) ), ;
         UConfig( "log", "console", .T. ), ;
         UConfig( "log", "max_size_mb", 10 ) * 1024 * 1024, ;
         UConfig( "log", "max_files", 0 ) )
      HIX_BootLogAdd( "server", "init", .T., ;
         "logger level=" + UConfig( "log", "level", "info" ) + ;
         " console=" + iif( UConfig( "log", "console", .T. ), "T", "F" ) )
   ELSE
      l( _( "SRV_STARTING_SHARED" ) )

   ENDIF

   _HixServerSetProxied( UConfig( "server", "mode", HIX_MODE_STANDALONE ) == HIX_MODE_PROXIED )

   IF ::lOwnsGlobals

      IF ! HIX_ProxyInit( UConfig( "server", "trusted_proxies", "" ) )

         // [H6] parse fallo — marcar init negativo para que el operador
         // vea la entrada en el boot log y no asuma trusted_proxies cargado.
         HIX_BootLogAdd( "server", "init", .F., ;
            "proxy trusted='" + UConfig( "server", "trusted_proxies", "" ) + ;
            "' PARSE FAILED — no IP is trusted" )

      ELSEIF ! Empty( UConfig( "server", "trusted_proxies", "" ) )

         HIX_BootLogAdd( "server", "init", .T., ;
            "proxy trusted=" + UConfig( "server", "trusted_proxies", "" ) )

      ENDIF

      IF Lower( AllTrim( UConfig( "firewall", "mode", "blacklist" ) ) ) == "disabled"
         HIX_BootLogAdd( "server", "init", .T., "firewall disabled" )

      ELSEIF Empty( UConfig( "firewall", "filter", "" ) )

         // [Instinct I-01] required=true + filter vacío: no se puede
         // cumplir "required" sin filter. Abort antes del bind.
         IF _HixServerFirewallRequired()
            HIX_BootLogAdd( "server", "init", .F., ;
               "firewall required but filter is empty — refusing to bind" )
            le( "firewall required but filter is empty — refusing to bind" )
            _LC( "off", "Firewall required but empty" )
            // [Instinct v2.7.4 encargo] Start() hace `IF ! ::_Init()` — Self
            // (objeto) daría "Argument error conditional". Retornar .F.
            RETURN .F.
         ENDIF

      ELSE

         IF ! HIX_FirewallSetup( UConfig( "firewall", "filter", "" ), ;
               UConfig( "firewall", "mode", "blacklist" ) )

            // [H6] parse fallo — firewall queda inactivo, avisar
            HIX_BootLogAdd( "server", "init", .F., ;
               "firewall mode=" + UConfig( "firewall", "mode", "blacklist" ) + ;
               " filter=" + _FwFilterDisplay( UConfig( "firewall", "filter", "" ) ) + ;
               " PARSE FAILED — firewall NOT active" )

            // [Instinct 2.6.4 #2] Fail-closed opt-in: when the operator
            // sets HIX_FIREWALL_REQUIRED=abort (env) or firewall.required
            // = true in config, a failed setup aborts Start() before bind.
            // Default stays fail-open with WARN (compat 2.6.3).
            IF _HixServerFirewallRequired()
               le( "firewall required but setup failed: " + ;
                   HIX_FirewallLastError() + " — refusing to bind" )
               _LC( "off", "Firewall setup failed" )
               // [Instinct v2.7.4 encargo] ver nota más arriba — _Init()
               // debe retornar .F. para que `IF ! ::_Init()` funcione.
               RETURN .F.
            ENDIF

         ELSE
            HIX_BootLogAdd( "server", "init", .T., ;
               "firewall mode=" + UConfig( "firewall", "mode", "blacklist" ) + ;
               " filter=" + _FwFilterDisplay( UConfig( "firewall", "filter", "" ) ) )

         ENDIF

      ENDIF

      HIX_AccessLogInit( _HixLogPath( UConfig( "access_log", "file", "access.log" ) ), ;
         UConfig( "access_log", "enabled", .T. ) )
      HIX_BootLogAdd( "server", "init", .T., ;
         "access_log enabled=" + ;
         iif( UConfig( "access_log", "enabled", .T. ), "T", "F" ) + ;
         " file=" + UConfig( "access_log", "file", "access.log" ) )
      HIX_MetricsInit()
      HIX_BootLogAdd( "server", "init", .T., "metrics" )

      _HixStartWdoMetrics()

   ENDIF

   IF UConfig( "hixstyle", "cache_ram", .F. )

      HIX_ViewCacheInit()
      HIX_BootLogAdd( "server", "init", .T., "view_cache_ram" )

   ENDIF

   HIX_SocketInit()
   HIX_BootLogAdd( "server", "init", .T., ;
      "socket ssl=" + iif( UConfig( "server", "ssl", .F. ), "T", "F" ) )
   HIX_RoutesLoad()
   ::_FlushRouteQueue()
   HIX_LoadRoutes()

   // Verify root directory exists — create it if missing
   cRoot := UConfig( "paths", "root", "www" )
   IF ! hb_DirExists( cRoot )
      hb_DirCreate( cRoot )
      HIX_BootLogAdd( "server", "init", .T., "root dir created: " + cRoot )
   ENDIF

   // Dispatcher como fallback segun dispatch_mode (routes = sin dispatcher)
   cDispatchMode := UConfig( "app", "dispatch_mode", "full" )

   IF cDispatchMode != "routes"

      oDisp := THixDispatcher():New( UConfig( "paths", "root", "www" ) )
      oDisp:nExecTimeout := UConfig( "server", "exec_timeout_ms", 30000 )
      oDisp:cDefaultPage := UConfig( "app", "default_page", "index.html" )
      oDisp:lExecPrg     := ( cDispatchMode != "static" )

      // hixstyle: whitelist estricta con "public" auto-permitida (zero-trust)

      IF UConfig( "hixstyle", "enabled", .F. )

         oDisp:AllowDir( "public", .F. )
         HIX_BootLogAdd( "server", "init", .T., ;
            "hixstyle acl whitelist=public (+usuario)" )

      ENDIF

      // Heredar ACL configurada antes de Start() via DenyDir/AllowDir
      // Acumulativo para no pisar el auto-allow de hixstyle.

      IF ::oDispatcher != NIL

         AEval( ::oDispatcher:aDenyDirs, {| c | oDisp:DenyDir( c ) } )

         IF ::oDispatcher:aAllowDirs != NIL

            AEval( ::oDispatcher:aAllowDirs, {| h | oDisp:AllowDir( h[ "dir" ], h[ "exec" ] ) } )

         ENDIF

      ENDIF

      ::oDispatcher := oDisp
      HIX_RouteSetHandler( "404", {| oReq | oDisp:Dispatch( oReq ) } )

   ENDIF

   IF ::lOwnsGlobals

      HIX_ErrorLogInit( UConfig( "paths", "errors", ".logs" ) )
      HIX_ErrorSysInit( UConfig( "app", "errorsys", "" ) )

   ENDIF

   // Error handler: bOnError personalizado, o HIX_ShowError por defecto

   IF ::bOnError != NIL

      HIX_SetErrorHandler( ::bOnError )
   ELSE
      HIX_SetErrorHandler( {| oErr, oReq | HIX_ShowError( oErr, oReq ) } )

   ENDIF

   // Registrar callbacks WebSocket si se han definido

   IF HB_ISBLOCK( ::bOnWsConnect )  .OR. HB_ISBLOCK( ::bOnWsMessage ) .OR. HB_ISBLOCK( ::bOnWsClose )

      HIX_WsSetCallbacks( ::bOnWsConnect, ::bOnWsMessage, ::bOnWsClose )

   ENDIF

   // Contexto SSL servidor
   ::oSrvSocket := THixSocket():New()

RETURN .T.

// ============================================================
METHOD _InitPools() CLASS THixServer

   ::oPoolHTTP  := THixPool():New( HIX_POOL_HTTP,  {| j | HIX_WorkerHTTP( j ) } )
   ::oPoolWS    := THixPool():New( HIX_POOL_WS,    {| j | HIX_WorkerWS( j ) } )
   ::oPoolOtros := THixPool():New( HIX_POOL_REST,  {| j | HIX_WorkerRest( j ) } )
   ::oPoolHix   := THixPool():New( HIX_POOL_HIX,   {| j | HIX_WorkerHTTP( j ) } )
   ::oPoolHTTP:Init()
   ::oPoolWS:Init()
   ::oPoolOtros:Init()
   ::oPoolHix:Init()

RETURN .T.

METHOD _BindListen() CLASS THixServer

   LOCAL hSock
   LOCAL cHost, cResolved, nPort, nMaxConn

   hSock := hb_socketOpen()

   IF hSock == NIL

      le( _( "SRV_ERR_SOCKET" ) )
      RETURN .F.

   ENDIF

   cHost     := UConfig( "server", "host", "localhost" )
   nPort     := UConfig( "server", "port", 80 )
   nMaxConn  := UConfig( "server", "maxconn", 1024 )
   cResolved := hb_socketResolveAddr( cHost, HB_SOCKET_AF_INET )

   IF Empty( cResolved )

      le( _( "SRV_ERR_RESOLVE", cHost ) )
      hb_socketClose( hSock )
      RETURN .F.

   ENDIF

   hb_socketSetReuseAddr( hSock, .T. )

   IF ! hb_socketBind( hSock, { HB_SOCKET_AF_INET, cResolved, nPort } )

      le( _( "SRV_ERR_BIND", hb_socketErrorString() ) )
      hb_socketClose( hSock )
      RETURN .F.

   ENDIF

   IF ! hb_socketListen( hSock, nMaxConn )

      le( _( "SRV_ERR_LISTEN", hb_socketErrorString() ) )
      hb_socketClose( hSock )
      RETURN .F.

   ENDIF

   ::hSocket := hSock

RETURN .T.

METHOD _AcceptLoop() CLASS THixServer

   LOCAL hConn, aAddr, cIP, cPeek, cTipo, oIO, lOk
   LOCAL lSSL       := UConfig( "server", "ssl", .F. )
   LOCAL nPeekBytes := UConfig( "detector", "peek_bytes", 512 )
   LOCAL nPeekMs    := UConfig( "detector", "peek_timeout_ms", 10 )

   DO WHILE ::lRunning

      // A2.01 — accept con timeout corto (100 ms) para que la señal de
      // stop propague en < 200 ms tras HIX_ServerRequestStop().
      hConn := hb_socketAccept( ::hSocket, @aAddr, 100 )

      IF Empty( hConn )

         IF hb_socketGetError() != HB_SOCKET_ERR_TIMEOUT

            lw( "AcceptLoop: accept error " + hb_socketErrorString() )

         ENDIF

         IF _HixServerStopRequested()

            EXIT

         ENDIF

         LOOP

      ENDIF

      cIP   := iif( HB_ISARRAY( aAddr ) .AND. Len( aAddr ) >= 2, hb_CStr( aAddr[ 2 ] ), "0.0.0.0" )

      IF ! HIX_FirewallCheck( cIP )

         lw( _( "SRV_FW_BLOCKED", cIP ) )
         hb_socketClose( hConn )
         LOOP

      ENDIF

      HIX_SocketConfigure( hConn )

      IF lSSL

         // SSL: handshake en el worker para no bloquear el accept loop.
         // [B1.W5] pasamos Self para que el worker HTTP pueda re-despachar
         // a oPoolWS / oPoolOtros tras clasificar el protocolo post-TLS.
         lOk := ::oPoolHTTP:Dispatch( { hConn, cIP, ::oSrvSocket, Self } )

         IF ! lOk

            lw( "AcceptLoop: pool full — dropping SSL connection from " + cIP )
            hb_socketClose( hConn )

         ENDIF

      ELSE
         cPeek := HIX_SocketPeek( hConn, nPeekBytes, nPeekMs )
         oIO   := THixIO():New( hConn )
         cTipo := iif( cPeek != NIL, HIX_DetectProtocol( cPeek ), HIX_CONN_HTTP )
         lOk   := .T.

         DO CASE

            CASE cTipo == HIX_CONN_HTTP

            IF HIX_IsHixPath( cPeek )

               lOk := ::oPoolHix:Dispatch( { oIO, cIP } )
            ELSE
               lOk := ::oPoolHTTP:Dispatch( { oIO, cIP } )

               ENDIF

            CASE cTipo == HIX_CONN_WS
               lOk := ::oPoolWS:Dispatch( { oIO, cIP } )
            CASE cTipo == HIX_CONN_SSE .OR. cTipo == HIX_CONN_LONGPOLL
               lOk := ::oPoolOtros:Dispatch( { oIO, cIP, cTipo } )
            OTHERWISE
               ld( "AcceptLoop: unknown protocol from " + cIP )
               HIX_ResponseRaw( oIO, hb_jsonEncode( { "error" => _( 'ERR_BAD_REQUEST' ) } ), "json", 400, .F. )
               oIO:Close()
               LOOP

         ENDCASE

         IF ! lOk

            lw( _( "SRV_POOL_FULL_503", cIP ) )
            HIX_ResponseRaw( oIO, '{"error":"Service Unavailable"}', "json", 503, .F. )
            oIO:Close()

         ENDIF

      ENDIF

   ENDDO

   ::lRunning := .F.
   l( _( "SRV_ACCEPT_ENDED" ) )

RETURN Self

METHOD _DestroyPools() CLASS THixServer

   l( _( "SRV_POOLS_DESTROY" ) )

   IF ::oPoolHTTP  != NIL ; ::oPoolHTTP:Stop()          ; ::oPoolHTTP  := NIL ; ENDIF
   IF ::oPoolWS    != NIL ; ::oPoolWS:Stop()            ; ::oPoolWS    := NIL ; ENDIF
   IF ::oPoolOtros != NIL ; ::oPoolOtros:Stop()         ; ::oPoolOtros := NIL ; ENDIF
   IF ::oPoolHix   != NIL ; ::oPoolHix:Stop()           ; ::oPoolHix   := NIL ; ENDIF
   IF ::hSocket    != NIL ; hb_socketClose( ::hSocket ) ; ::hSocket    := NIL ; ENDIF

   l( _( "SRV_POOLS_DESTROYED" ) )

RETURN Self

// ============================================================
// _FlushRouteQueue — vuelca las rutas encoladas antes de Start()
// ============================================================
METHOD _FlushRouteQueue() CLASS THixServer

   LOCAL aItem

   FOR EACH aItem IN ::aRouteQueue

      DO CASE

         CASE aItem[ 1 ] == "route"
            HIX_RouteAdd( aItem[ 2 ], aItem[ 3 ], aItem[ 4 ], aItem[ 5 ], aItem[ 6 ], aItem[ 7 ], aItem[ 8 ], .F., ;
               iif( Len( aItem ) >= 9, aItem[ 9 ], .F. ) )
         CASE aItem[ 1 ] == "group"
            HIX_RouteGroup( aItem[ 2 ], aItem[ 3 ], aItem[ 4 ], aItem[ 5 ], Self )
         CASE aItem[ 1 ] == "use"
            HIX_RouteUseGlobal( aItem[ 2 ], aItem[ 3 ] )

      ENDCASE

   NEXT

   ::aRouteQueue := {}

RETURN Self

// ============================================================
// API de rutas — encolan si el router no está listo, o añaden directamente
// ============================================================
METHOD AddRoute( cName, cPattern, bAction, cMethod, cMw, cScope, uCargo, lStream ) CLASS THixServer

   hb_default( @cMethod, "*" )
   hb_default( @cMw,     ""  )
   hb_default( @cScope,  ""  )
   hb_default( @lStream, .F. )

   IF ValType( bAction ) == "C" .AND. HIX_IsFilePath( bAction )

      IF uCargo == NIL ; uCargo := bAction ; ENDIF

      bAction := HIX_FileRoute( ::_GetDispatcher(), bAction )

   ENDIF

   IF HIX_RoutesIsInit()

      HIX_RouteAdd( cName, cPattern, bAction, cMethod, cMw, cScope, uCargo, .F., lStream )
   ELSE
      AAdd( ::aRouteQueue, { "route", cName, cPattern, bAction, cMethod, cMw, cScope, uCargo, lStream } )

   ENDIF

RETURN Self

METHOD _GetDispatcher() CLASS THixServer

   IF ::oDispatcher == NIL

      ::oDispatcher := THixDispatcher():New( UConfig( "paths", "root", "www" ) )

   ENDIF

RETURN ::oDispatcher

METHOD DenyDir( cDir ) CLASS THixServer
RETURN ::_GetDispatcher():DenyDir( cDir )

METHOD AllowDir( cDir, lAllowExec ) CLASS THixServer
RETURN ::_GetDispatcher():AllowDir( cDir, lAllowExec )

// Retorna array de hashes para cada ruta de fichero con su estado de acceso.
// Cada item: { name, pattern, method, file, allowed, path }
METHOD RoutePermissions() CLASS THixServer

   LOCAL aList, hRoute, aResult, cFile, cPath, oDisp

   aList   := HIX_RouteList()
   aResult := {}
   oDisp   := ::_GetDispatcher()

   FOR EACH hRoute IN aList

      cFile := hb_HGetDef( hRoute, "cargo", NIL )

      IF ValType( cFile ) != "C"

         LOOP

      ENDIF

      cPath := oDisp:CheckPath( cFile )
      AAdd( aResult, { ;
         "name"    => hRoute[ "name" ],       ;
         "pattern" => hRoute[ "pattern" ],    ;
         "method"  => hRoute[ "method" ],     ;
         "file"    => cFile,                ;
         "allowed" => ( cPath != NIL ),     ;
         "path"    => hb_defaultValue( cPath, "" ) ;
         } )

   NEXT

RETURN aResult

// Muestra por consola la configuracion del dispatcher y los permisos de rutas.
METHOD ShowRoutePermissions() CLASS THixServer

   LOCAL aPerms, hP, oDisp, cLine, cAccess, nI, cDirs
   LOCAL cFmt := "%-22s %-28s %-14s %-30s %s"

   oDisp  := ::_GetDispatcher()
   aPerms := ::RoutePermissions()

   QQOut( HIX_CRLF )
   QQOut( _( "SRV_ACL_TITLE" ) + HIX_CRLF )
   QQOut( "  Root      : " + oDisp:cRoot + HIX_CRLF )
   QQOut( "  Exec PRG  : " + iif( oDisp:lExecPrg, _( "SRV_ACL_YES" ), _( "SRV_ACL_NO_BLOCKED" ) ) + HIX_CRLF )

   IF Empty( oDisp:aDenyDirs )

      QQOut( _( "SRV_ACL_DENY_NONE" ) + HIX_CRLF )
   ELSE
      cDirs := "" ; FOR nI := 1 TO Len( oDisp:aDenyDirs ) ; cDirs += iif( nI > 1, ", ", "" ) + oDisp:aDenyDirs[ nI ] ; NEXT
      QQOut( "  Deny dirs : " + cDirs + HIX_CRLF )

   ENDIF

   IF oDisp:aAllowDirs == NIL

      QQOut( _( "SRV_ACL_ALLOW_ALL" ) + HIX_CRLF )
   ELSE
      cDirs := ""

      FOR nI := 1 TO Len( oDisp:aAllowDirs )

         cDirs += iif( nI > 1, ", ", "" ) + oDisp:aAllowDirs[ nI ][ "dir" ] + ;
            iif( oDisp:aAllowDirs[ nI ][ "exec" ], "(exec)", "" )

      NEXT

      QQOut( "  Allow dirs: " + cDirs + HIX_CRLF )

   ENDIF

   QQOut( HIX_CRLF )

   IF Empty( aPerms )

      QQOut( _( "SRV_ACL_NO_FILE_ROUTES" ) + HIX_CRLF )
      RETURN Self

   ENDIF

   cLine := Replicate( "-", 110 ) + HIX_CRLF
   QQOut( _( "SRV_ACL_FILE_ROUTES" ) + HIX_CRLF )
   QQOut( cLine )
   QQOut( hb_StrFormat( cFmt, "Name", "Pattern", "Methods", "File", "Access" ) + HIX_CRLF )
   QQOut( cLine )

   FOR EACH hP IN aPerms

      cAccess := iif( hP[ "allowed" ], "OK", "DENIED" )
      QQOut( hb_StrFormat( cFmt, hP[ "name" ], hP[ "pattern" ], hP[ "method" ], hP[ "file" ], cAccess ) + HIX_CRLF )

   NEXT

   QQOut( cLine )

RETURN Self

METHOD AddRouteGet( cName, cPattern, bAction, cMw, cScope, uCargo, lStream ) CLASS THixServer
RETURN ::AddRoute( cName, cPattern, bAction, "GET",    cMw, cScope, uCargo, lStream )

METHOD AddRoutePost( cName, cPattern, bAction, cMw, cScope, uCargo, lStream ) CLASS THixServer
RETURN ::AddRoute( cName, cPattern, bAction, "POST",   cMw, cScope, uCargo, lStream )

METHOD AddRoutePut( cName, cPattern, bAction, cMw, cScope, uCargo, lStream ) CLASS THixServer
RETURN ::AddRoute( cName, cPattern, bAction, "PUT",    cMw, cScope, uCargo, lStream )

METHOD AddRouteDelete( cName, cPattern, bAction, cMw, cScope, uCargo, lStream ) CLASS THixServer
RETURN ::AddRoute( cName, cPattern, bAction, "DELETE", cMw, cScope, uCargo, lStream )

METHOD DeleteRoute( cName ) CLASS THixServer

   IF HIX_RoutesIsInit()

      HIX_RouteDelete( cName )

   ENDIF

RETURN Self

METHOD AddRouteGroup( cPrefix, cMw, cScope, bBlock ) CLASS THixServer

   IF HIX_RoutesIsInit()

      HIX_RouteGroup( cPrefix, cMw, cScope, bBlock, Self )
   ELSE
      AAdd( ::aRouteQueue, { "group", cPrefix, cMw, cScope, bBlock } )

   ENDIF

RETURN Self

METHOD SetRouteHandler( cEvent, bAction ) CLASS THixServer

   IF HIX_RoutesIsInit()

      HIX_RouteSetHandler( cEvent, bAction )
   ELSE
      lw( "SetRouteHandler ignorado: router no inicializado" )

   ENDIF

RETURN Self

// [C8] Registra un middleware global que corre antes del MW de ruta y
// tambien en las ramas 404/405. Si el router aun no esta inicializado,
// se encola y se aplica tras _Init() via _FlushRouteQueue.
METHOD Use( xMw, cName ) CLASS THixServer

   IF HIX_RoutesIsInit()

      HIX_RouteUseGlobal( xMw, cName )
   ELSE
      AAdd( ::aRouteQueue, { "use", xMw, cName } )

   ENDIF

RETURN Self

// [Instinct v2.7.5 encargo #3] Antes devolvía Self silenciando el
// resultado — un script de hot-reload no sabía si la nueva política
// se aplicó o el server se quedó con la anterior. Ahora propagamos
// el bool de HIX_FirewallSetup; una regla rechazada deja la política
// anterior activa (copy-on-write en HIX_FirewallSetup).
METHOD SetFirewall( cFilter, cMode ) CLASS THixServer

   hb_default( @cMode, "blacklist" )

RETURN HIX_FirewallSetup( cFilter, cMode )

METHOD RouteList() CLASS THixServer
RETURN HIX_RouteList()

STATIC FUNCTION ShowInit( oSrv )

   LOCAL cHost    := UConfig( "server", "host", "localhost" )
   LOCAL nPort    := UConfig( "server", "port", 80 )   
   LOCAL cDomain  := iif( cHost == "0.0.0.0", "localhost", cHost )
   LOCAL cTitle   := "Hix server vrs. " + HIX_VERSION_SERVER + HIX_SUBVERSION_SERVER + " => Running on " + cDomain
   LOCAL cLang    := hb_oemtoansi(hb_langName()) + ', ' + hb_SetCodePage() + '/' + hb_cdpUniID( hb_SetCodePage() )
   LOCAL nRow, cI := ''
   LOCAL hWdoInfo
   
   if nPort <> 80 
      cTitle += ':' + ltrim(str(nPort))
   endif 
   
   AEval( rddList(), {| X | cI += iif( Empty( cI ), '', ', ' ) + X } )
   
	CLS 
	
	Setpos( 0, 0 )
	
	nRow 		:= Row()
	
	/*
		'    __  __        '
		'   / / / / (_)  __'  
		'  / /_/ / / / |/_/'  
		' / __  / / />  <  '  
		'/_/ /_/ /_/_/|_|  '
   */
	
	
	@nRow++, 0 say '    __  __'  COLOR 'B+'		
	@nRow-1,11 say '_'  COLOR 'B+'
	
	@nRow++, 0 say '   / / / /' COLOR 'B+'  		
	@nRow-1,10 say '(_)  __'  COLOR 'B+'
	
	@nRow++, 0 say '  / /_/ /'  COLOR 'B+'		
	@nRow-1, 9 say '/ / |/_/'  COLOR 'B+'
	
	@nRow++, 0 say ' / __  /' COLOR 'B+'		
	@nRow-1, 7 say '// />  <  '  COLOR 'B+'
	
	@nRow++, 0 say '/_/ /_/'  COLOR 'B+'		
	@nRow-1, 6 say '//_/_/|_|  '  COLOR 'B+' 	
	
	
	@nRow++, 0 say ' ' COLOR 'W+'
	@nRow++, 0 say cTitle  COLOR 'W+'        
	//@nRow++, 0 say Replicate( 	hb_UTF8ToStrBox('═'), len(cTitle) ) COLOR 'W+'    
	@nRow++, 0 say Replicate( '=', len(cTitle) ) COLOR 'W+'  
   
	

   HIX_Info( @nRow, 'Version HIX'			, 'HIX ' + HIX_VERSION_SERVER + HIX_SUBVERSION_SERVER + ' ' + HIX_DATECOMPILE() )
	HIX_Info( @nRow, 'Version Harbour'		, VERSION() + ' / ' + HB_BUILDDATE() )
	HIX_Info( @nRow, 'Version OpenSSL' 	, SSLEAY_VERSION( HB_SSLEAY_VERSION ) )
	HIX_Info( @nRow, 'Version Curl'    	, HIX_OptFunc( "CURL_VERSION",      "n/a (hbcurl not linked)" ) )
	HIX_Info( @nRow, 'Version HaruPdf' 	, HIX_OptFunc( "HPDF_VERSION_TEXT", "n/a (hbhpdf not linked)" ) )
	HIX_Info( @nRow, 'Version Compiler'	, HB_COMPILER() )
	HIX_Info( @nRow, 'RDD List' 			   , cI )
	HIX_Info( @nRow, 'RDD Default'        , RddSetDefault() )
	IF ! Empty( WDO_Loaded() )
	   HIX_Info( @nRow, 'WDO Loaded'      , WDO_Loaded() )
	   hWdoInfo := WDO_InfoList()
	   FOR EACH cI IN hb_HKeys( hWdoInfo )
	      HIX_Info( @nRow, cI             , hWdoInfo[ cI ] )
	   NEXT
	ENDIF
	HIX_Info( @nRow, 'Language/Codepage' 	, cLang )
   
	nRow++
   
	HIX_Info( @nRow, 'Server startup at'  , DToC( date() ) + ' ' + time() )
	HIX_Info( @nRow, 'App Path'           , hb_dirbase() ) 
	HIX_Info( @nRow, 'App Name'           , UConfig( "server", "name", "HIX" ) ) 
	HIX_Info( @nRow, 'Root' 	            , UConfig( "paths", "root", "www" ) )
	HIX_Info( @nRow, 'HIX Style Active' 	, If( UConfig( "hixstyle", "enabled", .F. ), 'Yes', 'No' ) )
   
	@nRow++, 0 say '' 

   //QQOut( "Hix server vrs. " + HIX_VERSION_SERVER + " => Running on " + cDomain )
   
RETU NIL

STATIC FUNCTION ShowPreEnd( oSrv )

   QOut( _( "SRV_SHUTDOWN_WAIT" ) )
   
RETU NIL

STATIC FUNCTION ShowPostEnd( oSrv )

   QOut( _( "SRV_SHUTDOWN_OK" ) )
   
RETU NIL
// ============================================================
// HIX_Navigator — opens the default browser at the server URL
// ============================================================

FUNCTION HIX_Navigator()

   LOCAL cHost := UConfig( "server", "host", "localhost" )
   LOCAL nPort := UConfig( "server", "port", 80 )
   LOCAL lSSL  := UConfig( "server", "ssl", .F. )
   LOCAL cUrl

   IF cHost == "0.0.0.0"

      cHost := "localhost"

   ENDIF

   cUrl := iif( lSSL, "https://", "http://" ) + cHost

   IF ( ! lSSL .AND. nPort != 80 ) .OR. ( lSSL .AND. nPort != 443 )

      cUrl += ":" + hb_ntos( nPort )

   ENDIF

   l( "Navigator: opening " + cUrl )
   WAPI_ShellExecute( NIL, "open", cUrl, NIL, NIL, SW_SHOW )

RETURN NIL


// ============================================================
// HIX_OptFunc — call an optional Harbour function by name.
// Returns cFallback if the function is not linked. Used to keep
// the boot banner rendering when optional contribs (hbcurl,
// hbhpdf) are absent.
// ============================================================
FUNCTION HIX_OptFunc( cName, cFallback )

   LOCAL xResult

   BEGIN SEQUENCE WITH {|oErr| Break( oErr ) }
      xResult := Do( cName )
   RECOVER
      xResult := cFallback
   END SEQUENCE

RETURN xResult

FUNCTION HIX_Version() ; RETU HIX_VERSION_SERVER
FUNCTION HIX_SubVersion() ; RETU HIX_SUBVERSION_SERVER

// Normaliza el filtro del firewall para mostrarlo en el bootlog:
// acepta espacios o comas como separadores y devuelve una lista
// canonica separada por ", " (mas legible en el dump).

STATIC FUNCTION _FwFilterDisplay( cFilter )

   LOCAL aTok, cTok, cOut := ""

   IF Empty( cFilter )

      RETURN ""

   ENDIF

   aTok := hb_ATokens( StrTran( cFilter, ",", " " ), " " )

   FOR EACH cTok IN aTok

      IF ! Empty( cTok )

         cOut += iif( Empty( cOut ), "", ", " ) + cTok

      ENDIF

   NEXT

RETURN cOut

// Construye la ruta de un log a partir de paths.log + nombre.
// Si cFile ya contiene separador (path explicito) se devuelve tal cual.
//  Opt-in WDO metrics via www/config.json → sets.wdo_metrics=true.
//  Zero overhead when disabled (WDO_Metric* fast-path bails on soMetrics==NIL).
STATIC FUNCTION _HixStartWdoMetrics()

   LOCAL hSets
   LOCAL lEnabled := .F.
   LOCAL nTopN

   hSets := HIX_ConfigApp( "sets", NIL )

   IF HB_ISHASH( hSets )
      lEnabled := hb_HGetDef( hSets, "wdo_metrics", .F. )
   ENDIF

   IF ! lEnabled
      RETURN NIL
   ENDIF

   nTopN := hb_HGetDef( hSets, "wdo_metrics_top_n", 10 )
   WDO_MetricsSetTopN( nTopN )
   WDO_MetricsInit()
   HIX_BootLogAdd( "server", "init", .T., "wdo_metrics top_n=" + hb_NToS( nTopN ) )

RETURN NIL


STATIC FUNCTION _HixLogPath( cFile )

   LOCAL cDir

   IF Empty( cFile ) .OR. "/" $ cFile .OR. "\" $ cFile

      RETURN cFile

   ENDIF

   cDir := UConfig( "paths", "log", ".logs" )

   IF Empty( cDir )

      RETURN cFile

   ENDIF

   IF Right( cDir, 1 ) != "/" .AND. Right( cDir, 1 ) != "\"

      cDir += hb_ps()

   ENDIF

RETURN cDir + cFile

// Detecta si la request-line del peek pide un path bajo /hix-.
// Se usa desde el accept loop para enrutar al pool_hix.
FUNCTION HIX_IsHixPath( cPeek )

   LOCAL nStart, nEnd, cPath

   IF cPeek == NIL .OR. Len( cPeek ) < 8

      RETURN .F.

   ENDIF

   nStart := At( " ", cPeek )

   IF nStart == 0

      RETURN .F.

   ENDIF

   nEnd := At( " ", SubStr( cPeek, nStart + 1 ) )

   IF nEnd == 0

      RETURN .F.

   ENDIF

   cPath := SubStr( cPeek, nStart + 1, nEnd - 1 )

RETURN hb_LeftEq( cPath, "/hix-" )

// ============================================================
// _HixCheckDormantHixstyle -- flags projects that ship www/config.json
// but have hixstyle.enabled=false. Callers can consult the flag via
// HIX_HixstyleDormant() to add contextual hints (e.g. on 403).
// ============================================================
STATIC FUNCTION _HixCheckDormantHixstyle()

   LOCAL cRoot, cCfg
   LOCAL lDormant := .F.

   _HixServerSetDormantHixstyle( .F. )

   IF UConfig( "hixstyle", "enabled", .F. )

      RETURN .F.

   ENDIF

   cRoot := UConfig( "paths", "root", "www" )
   cCfg  := cRoot + "/config.json"

   IF hb_FileExists( cCfg )

      lDormant := .T.
      _HixServerSetDormantHixstyle( .T. )
      lw( _( "HIXSTYLE_DORMANT_WARN", cCfg ) )
      HIX_BootLogAdd( "server", "hixstyle", .F., "dormant", ;
         _( "HIXSTYLE_DORMANT_LOG" ) )

   ENDIF

RETURN lDormant

// ============================================================
// HIX_HixstyleDormant -- .T. si el arranque detecto www/config.json
// pero hixstyle.enabled=false. Consultado por HIX_HttpError para
// pintar un hint amistoso en 403 (solo en app.env=dev).
// ============================================================
FUNCTION HIX_HixstyleDormant()
RETURN _HixServerDormantHixstyle()

// ============================================================
// HIX_InfoHash -- devuelve en un hash los mismos pares clave/valor
// que ShowInit() imprime en pantalla al arrancar. Fuente de verdad
// para el endpoint /hix-info y para cualquier consumidor que quiera
// la info de arranque sin re-parsear el banner.
// ============================================================
FUNCTION HIX_InfoHash()

   LOCAL hRet  := { => }
   LOCAL hVer  := { => }
   LOCAL hRdd  := { => }
   LOCAL hLang := { => }
   LOCAL hSrv  := { => }
   LOCAL cRdd  := ""

   AEval( rddList(), {| X | cRdd += iif( Empty( cRdd ), "", "," ) + X } )

   hVer[ "hix" ]      := "HIX " + HIX_VERSION_SERVER + HIX_SUBVERSION_SERVER + " " + HIX_DATECOMPILE()
   hVer[ "harbour" ]  := VERSION() + " / " + HB_BUILDDATE()
   hVer[ "openssl" ]  := SSLEAY_VERSION( HB_SSLEAY_VERSION )
   hVer[ "curl" ]     := HIX_OptFunc( "CURL_VERSION",      "n/a (hbcurl not linked)" )
   hVer[ "harupdf" ]  := HIX_OptFunc( "HPDF_VERSION_TEXT", "n/a (hbhpdf not linked)" )
   hVer[ "compiler" ] := HB_COMPILER()
   hRet[ "versions" ] := hVer

   hRdd[ "list" ]    := cRdd
   hRdd[ "default" ] := RddSetDefault()
   hRet[ "rdd" ]     := hRdd

   IF ! Empty( WDO_Loaded() )
      hRet[ "wdo" ] := { ;
         "loaded" => WDO_Loaded(), ;
         "info"   => WDO_InfoList() }
   ENDIF

   hLang[ "name" ]     := hb_oemtoansi( hb_langName() )
   hLang[ "codepage" ] := hb_SetCodePage()
   hLang[ "cdpuni" ]   := hb_cdpUniID( hb_SetCodePage() )
   hRet[ "language" ]  := hLang

   hSrv[ "startup" ]         := DToC( Date() ) + " " + Time()
   hSrv[ "app_path" ]        := hb_DirBase()
   hSrv[ "app_name" ]        := UConfig( "server", "name", "HIX" )
   hSrv[ "root" ]            := UConfig( "paths", "root", "www" )
   hSrv[ "hixstyle_active" ] := UConfig( "hixstyle", "enabled", .F. )
   hRet[ "server" ]          := hSrv

RETURN hRet

static function HIX_Info( nRow, cCode, cValue, nCol )

   hb_default( @nCol, 27 )

	// 254  ■
	// 251  √
	// 175  »
   
	@nRow++, 1  SAY Chr( 175 ) + ' ' + cCode      COLOR CLR_SAY_GET   // »
	@nRow - 1  , nCol SAY cValue COLOR CLR_SAY_INFO
	
retu nil 

// --------------------------------------------------------- //

FUNCTION HIX_ServerRequestStop()

   _HixServerSetStopRequested( .T. )

RETURN NIL

// Hook global de lifecycle: se invoca en puntos clave de Start()/Stop().
// bBlock recibe (cState, cLabel). cState: "start"|"on"|"stop"|"off"|"wait"|"info".
// Se aplica a todos los servers del proceso (principal + sub-servers).
FUNCTION HIX_SetLifecycleHook( bBlock )

   _HixServerSetLifecycle( bBlock )

RETURN NIL

// ============================================================
// [2a pasada p.8] _HixRefuseBind — razón unificada de rechazo del
// bind. Antes cada gate llamaba a `le()` + `HIX_BootLogAdd` + `_LC` a
// mano, y la razón solo se veía en el log file. Cuando el logger estaba
// en estado "truncado" por un test previo (hix.log vacío), el operador
// veía "Server On?" sin motivo visible. Este helper centraliza:
//   - le()          → log file (como siempre)
//   - BootLogAdd    → introspección runtime (HIX_BootLog())
//   - _LC("off")    → lifecycle hook
//   - OutErr        → siempre visible aunque el logger esté caído
// ============================================================
STATIC PROCEDURE _HixRefuseBind( cLabel, cDetail )

   le( "Server:Start refuse bind — " + cLabel + " — " + cDetail )
   HIX_BootLogAdd( "server", "init", .F., cDetail )
   _LC( "off", cLabel )

   // stderr sobrevive a cualquier estado del logger — el operador
   // siempre tiene al menos una línea que explique por qué no arrancó.
   OutErr( "HIX: refusing to bind — " + cLabel + " (" + cDetail + ")" + hb_eol() )

RETURN

STATIC PROCEDURE _LC( cState, cLabel )

   LOCAL bHook := _HixServerLifecycle()

   // Eval FUERA del lock — evita deadlock si el hook llama a HIX_ServerIsRunning
   // u otro getter que también toma shServerMutex.
   IF bHook != NIL

      TRY

         Eval( bHook, cState, cLabel )
      CATCH

      END

   ENDIF

RETURN

// Formatea ms transcurridos desde nT0 a "0.3s" o "1234ms".
STATIC FUNCTION _FmtElapsed( nT0 )

   LOCAL nMs := hb_MilliSeconds() - nT0

   IF nMs < 1000

      RETURN LTrim( Str( nMs, 0, 0 ) ) + "ms"

   ENDIF

RETURN LTrim( Str( nMs / 1000, 0, 1 ) ) + "s"

FUNCTION HIX_ServerIsRunning()
RETURN ! _HixServerStopRequested()

FUNCTION HIX_IsProxied()
RETURN _HixServerProxied()

// ============================================================
// A2.01 — Getters/setters sincronizados de STATIC lifecycle.
// Todos toman shServerMutex antes de leer/escribir. El getter de
// sbLifecycle devuelve el codeblock (o NIL); el caller evalua fuera
// del lock para evitar deadlock por reentrada.
// ============================================================
STATIC FUNCTION _HixServerStopRequested()
   LOCAL lVal
   hb_mutexLock( shServerMutex )
   lVal := slStopRequested
   hb_mutexUnlock( shServerMutex )
RETURN lVal

STATIC PROCEDURE _HixServerSetStopRequested( lVal )
   hb_mutexLock( shServerMutex )
   slStopRequested := lVal
   hb_mutexUnlock( shServerMutex )
RETURN

STATIC FUNCTION _HixServerProxied()
   LOCAL lVal
   hb_mutexLock( shServerMutex )
   lVal := slProxied
   hb_mutexUnlock( shServerMutex )
RETURN lVal

STATIC PROCEDURE _HixServerSetProxied( lVal )
   hb_mutexLock( shServerMutex )
   slProxied := lVal
   hb_mutexUnlock( shServerMutex )
RETURN

STATIC FUNCTION _HixServerLifecycle()
   LOCAL bHook
   hb_mutexLock( shServerMutex )
   bHook := sbLifecycle
   hb_mutexUnlock( shServerMutex )
RETURN bHook

STATIC PROCEDURE _HixServerSetLifecycle( bHook )
   hb_mutexLock( shServerMutex )
   sbLifecycle := bHook
   hb_mutexUnlock( shServerMutex )
RETURN

STATIC FUNCTION _HixServerDormantHixstyle()
   LOCAL lVal
   hb_mutexLock( shServerMutex )
   lVal := slDormantHixstyle
   hb_mutexUnlock( shServerMutex )
RETURN lVal

STATIC PROCEDURE _HixServerSetDormantHixstyle( lVal )
   hb_mutexLock( shServerMutex )
   slDormantHixstyle := lVal
   hb_mutexUnlock( shServerMutex )
RETURN

// ============================================================
// Test hooks A2.01 — wrappers publicos para invocar los helpers
// STATIC desde tests unitarios (no forman parte del API publico).
// ============================================================
FUNCTION HIX_ServerStopRequestedForTest()
RETURN _HixServerStopRequested()

FUNCTION HIX_ServerProxiedForTest()
RETURN _HixServerProxied()

FUNCTION HIX_ServerDormantHixstyleForTest()
RETURN _HixServerDormantHixstyle()

FUNCTION HIX_ServerSetDormantHixstyleForTest( lVal )
   _HixServerSetDormantHixstyle( lVal )
RETURN NIL

FUNCTION HIX_ServerLifecycleForTest()
RETURN _HixServerLifecycle()

FUNCTION HIX_ServerMutexReadyForTest()
RETURN shServerMutex != NIL

FUNCTION HIX_ServerRequestStopClearForTest()
   _HixServerSetStopRequested( .F. )
RETURN NIL

FUNCTION HIX_LifecycleEmitForTest( cState, cLabel )
   _LC( cState, cLabel )
RETURN NIL

// ============================================================
// [Instinct #3] HIX_ServerCheckRequiredKeys — validates every key slot
// required by the middleware the operator has wired up. Returns .T.
// when all required slots are usable (or fail-open), .F. when at least
// one slot is unusable AND fail-closed mode is active.
//
// Fail-open (default): log the issue and continue — dev loops stay
//   friction-free when a key is temporarily absent.
// Fail-closed: set HIX_KEYS_REQUIRED=abort (env) or keys._on_missing
//   = "abort" (config.json) — Start() refuses to bind.
// ============================================================
FUNCTION HIX_ServerCheckRequiredKeys()

   LOCAL aRequired := {}
   LOCAL lAbort    := _HixServerRequiredKeysAbort()
   LOCAL lOk       := .T.
   LOCAL cSlot

   IF HIX_MwJwtConfigured()     ; AAdd( aRequired, "jwt"     ) ; ENDIF
   IF HIX_MwCsrfConfigured()    ; AAdd( aRequired, "csrf"    ) ; ENDIF
   IF HIX_MwSessionConfigured() ; AAdd( aRequired, "session" ) ; ENDIF

   FOR EACH cSlot IN aRequired
      IF ! HIX_KeyUsable( HIX_KeyGet( cSlot, "" ) )
         le( "HIX_ServerCheckRequiredKeys: required key '" + cSlot + ;
             "' absent, empty or invalid" )
         lOk := .F.
      ENDIF
   NEXT

   IF ! lOk .AND. lAbort
      le( "HIX_ServerCheckRequiredKeys: HIX_KEYS_REQUIRED=abort — Start() refused" )
      RETURN .F.
   ENDIF

RETURN .T.

STATIC FUNCTION _HixServerRequiredKeysAbort()

   LOCAL cEnv := hb_GetEnv( "HIX_KEYS_REQUIRED" )
   LOCAL cCfg
   LOCAL hKeys

   IF HB_ISSTRING( cEnv ) .AND. Lower( AllTrim( cEnv ) ) == "abort"
      RETURN .T.
   ENDIF

   // [Instinct I-03] Opt-out explícito: HIX_KEYS_REQUIRED=warn degrada
   // a warn aun en prod (la doc A-06 ya lo promete). Fail-open visible.
   IF HB_ISSTRING( cEnv ) .AND. Lower( AllTrim( cEnv ) ) == "warn"
      RETURN .F.
   ENDIF

   // [Instinct 2.6.4 #4] `keys._on_missing` vive en www/config.json
   // (misma sección que las claves), no en hix.json. La doc de 2.6.3
   // ya lo citaba así; aquí alineamos el código con la doc. Mantenemos
   // lectura de hix.json como fallback para no romper configs antiguas.
   hKeys := HIX_ConfigApp( "keys", NIL )

   IF HB_ISHASH( hKeys ) .AND. hb_HHasKey( hKeys, "_on_missing" )
      cCfg := hKeys[ "_on_missing" ]

      IF HB_ISSTRING( cCfg ) .AND. Lower( AllTrim( cCfg ) ) == "abort"
         RETURN .T.
      ENDIF

      // [Instinct I-03] idem warn en config www
      IF HB_ISSTRING( cCfg ) .AND. Lower( AllTrim( cCfg ) ) == "warn"
         RETURN .F.
      ENDIF

   ENDIF

   cCfg := UConfig( "keys", "_on_missing", "" )

   IF HB_ISSTRING( cCfg ) .AND. Lower( AllTrim( cCfg ) ) == "abort"
      RETURN .T.
   ENDIF

   // [Instinct I-03] idem warn en hix.json
   IF HB_ISSTRING( cCfg ) .AND. Lower( AllTrim( cCfg ) ) == "warn"
      RETURN .F.
   ENDIF

   // [A-06] En prod sin override explícito, fail-closed por defecto.
   // Opt-out: declarar `keys._on_missing = "warn"` en www/config.json
   // o `hix.json`, o `HIX_KEYS_REQUIRED=warn` en el entorno.
   IF Lower( AllTrim( UConfig( "app", "env", "prod" ) ) ) == "prod"
      RETURN .T.
   ENDIF

RETURN .F.

// [Instinct 2.6.4 #2 / A-06 segunda pasada] Firewall fail-closed.
// Checked por Start() cuando HIX_FirewallSetup devolvió .F.
//
// Matriz de decisión (de más fuerte a más débil):
//   1) env HIX_FIREWALL_REQUIRED=abort|warn  → gana absoluto.
//   2) firewall.required en config.json:
//        .T. o "abort" → fail-closed.
//        .F. o "warn"  → fail-open explícito (opt-out visible).
//   3) Sin indicación: default = fail-closed en app.env=prod,
//      fail-open en cualquier otro env (dev loops).
//
// La segunda pasada A-06 invierte el default anterior (siempre fail-open)
// para alinear prod con el resto de boot gates (A-05, A-02, A-09).

// [A-06] Expuesto para tests — mismo predicado que usa Start().
FUNCTION HIX_ServerFirewallRequiredForTest()
RETURN _HixServerFirewallRequired()

// [Instinct I-04] Expuesto para tests — mismo predicado que usa Start().
FUNCTION HIX_ServerAppEnvValidForTest()
RETURN _HixServerAppEnvValid()

// [Instinct I-03] Expuesto para tests — mismo predicado que usa el gate
// de claves requeridas en Start().
FUNCTION HIX_ServerRequiredKeysAbortForTest()
RETURN _HixServerRequiredKeysAbort()

// Whitelist estricta de app.env. Un valor fuera de esta lista hace
// abortar Start() antes del bind. Si un proyecto necesita otro enum
// (ej. "integration"), añádelo aquí explícitamente — la intención es
// forzar revisión consciente.
STATIC FUNCTION _HixServerAppEnvValid()

   LOCAL cEnv   := Lower( AllTrim( UConfig( "app", "env", "prod" ) ) )
   LOCAL aValid := { "dev", "prod", "staging", "test" }
   LOCAL cItem

   // Explicit length+exact comparison para blindar contra matches
   // parciales en AScan sobre SET EXACT ambiguo.
   IF Empty( cEnv )
      RETURN .F.
   ENDIF

   FOR EACH cItem IN aValid
      IF Len( cItem ) == Len( cEnv ) .AND. cItem == cEnv
         RETURN .T.
      ENDIF
   NEXT

RETURN .F.


STATIC FUNCTION _HixServerFirewallRequired()

   LOCAL cEnvVar := hb_GetEnv( "HIX_FIREWALL_REQUIRED" )
   LOCAL cNorm
   LOCAL xCfg

   IF HB_ISSTRING( cEnvVar ) .AND. ! Empty( cEnvVar )
      cNorm := Lower( AllTrim( cEnvVar ) )
      IF cNorm == "abort"
         RETURN .T.
      ENDIF
      IF cNorm == "warn"
         RETURN .F.
      ENDIF
   ENDIF

   xCfg := UConfig( "firewall", "required", NIL )

   IF HB_ISLOGICAL( xCfg )
      RETURN xCfg
   ENDIF

   IF HB_ISSTRING( xCfg )
      cNorm := Lower( AllTrim( xCfg ) )
      IF cNorm == "abort"
         RETURN .T.
      ENDIF
      IF cNorm == "warn"
         RETURN .F.
      ENDIF
   ENDIF

   // Default: fail-closed en prod, fail-open en el resto.
   RETURN Lower( AllTrim( UConfig( "app", "env", "prod" ) ) ) == "prod"

// --------------------------------------------------------- //

#pragma BEGINDUMP

#include <string.h>
#include <stdio.h>
#include <hbapi.h>
#include <hbapiitm.h>

#ifdef _MSC_VER
#pragma warning( disable : 4996 )
#endif

HB_FUNC( HIX_DATECOMPILE )
{
   char * pszVersion = ( char * ) hb_xgrab( 80 );
   char szDate[ 12 ] = { 0 }, szTime[ 9 ] = { 0 };
   int year = 0, month = 0, day = 0, hour = 0, minute = 0;
   const char * months[] = {
      "Jan", "Feb", "Mar", "Apr", "May", "Jun",
      "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"
   };

   memcpy( szDate, __DATE__, sizeof( szDate ) - 1 );
   memcpy( szTime, __TIME__, sizeof( szTime ) - 1 );

   sscanf( szDate + 7, "%d", &year );
   sscanf( szDate + 4, "%d", &day );

   for( month = 0; month < 12; ++month )
   {
      if( strncmp( szDate, months[ month ], 3 ) == 0 )
         break;
   }
   month += 1;

   sscanf( szTime, "%d:%d", &hour, &minute );

   hb_snprintf( pszVersion, 80, "(r%02d%02d%02d%02d%02d)", year % 100, month, day, hour, minute );

   hb_retc_buffer( pszVersion );
}

#pragma ENDDUMP