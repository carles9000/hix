/*-----------------------------------------------------------
  File ......: hix_router.prg
  Author.....: Carles Aubia Floresvi (Charly 9000)
  Created....: 2026-04-24
  Description: Dynamic HIX router — thread-safe, named routes, :param
               capture, middleware chaining.
  License....: This Source Code Form is subject to the terms of the
               Mozilla Public License, v. 2.0. (https://mozilla.org/MPL/2.0/).
               Copyright (c) 2026 Carles Aubia Floresví - HIX Server Project
 -----------------------------------------------------------*/
#DEFINE HIX_LOG_MODULE HIX_MOD_ROUTER

#INCLUDE "hix_const.ch"
#INCLUDE "hix_logger.ch"

STATIC s_hRoutes     := NIL   // hash de rutas (preserva orden de inserción)
STATIC s_aRouteOrder := NIL   // nombres de ruta ordenados por especificidad desc
STATIC s_mtxRoutes   := NIL   // mutex solo para escrituras
STATIC s_hHandlers   := NIL   // handlers de error: { '404'=>b, '405'=>b }
STATIC s_oRouteDisp  := NIL   // dispatcher lazy para acciones tipo fichero
STATIC s_mtxRouteDisp := NIL  // audit A2.06 — protege lazy init de s_oRouteDisp
STATIC s_cRouteSource := ""   // origen actual (para bootlog): fichero JSON, "system", ""

// A1.01 — Whitelist de acciones string invocables por nombre.
// Sustituye el macro-eval `&()` previo (RCE si el nombre venía de JSON).
// Toda función referenciada por nombre desde una ruta (`HIX_RouteAdd(..., "MyFn", ...)`
// o `"action":"MyFn"` en www/routes/*.json) debe registrarse antes con
// HIX_RouteRegisterAction( "MyFn", @MyFn() ). Sin registro → rechazo con 500.
STATIC s_hActionRegistry := NIL
STATIC s_mtxActions      := NIL

// [C8] middleware global — corre ANTES del MW de ruta y tambien en
// las ramas 404/405 del dispatcher. Cada entrada: { "func" => xMw,
// "name" => cName } donde xMw puede ser string (nombre de funcion)
// o codeblock. Registro con HIX_RouteUseGlobal / oSrv:Use().
STATIC s_aGlobalMw   := NIL
STATIC s_mtxGlobalMw := NIL

// [E6] route group buffer — captura rutas añadidas dentro de HIX_RouteGroup
// para aplicar prefijo/mw/scope y hacer merge atomico en s_hRoutes.
// THREAD STATIC: grupos concurrentes de hilos distintos no colisionan.
THREAD STATIC t_lInGroup   := .F.
THREAD STATIC t_aGroupBuf  := NIL

// [E20] CORS origin para /hix-ping. Antes: hardcoded "*" permitia a
// cualquier origen hacer preflight+GET y aprender la version/hora del
// server. Default "" = sin headers CORS (same-origin only). Admin puede
// opt-in via HIX_PingAllowOriginSet con origen concreto o "*" si lo necesita.
STATIC s_cPingOrigin := ""

// Audit A2.06 — mutex eager al arranque del proceso via INIT PROCEDURE.
// Sin esto, la creacion lazy de s_oRouteDisp en 2 call sites tiene race:
// dos threads podian construir dos THixDispatcher divergentes (2 caches
// de views) y el perdedor pisar al ganador via asignacion no-atomica.
// STATICs deben declararse antes de cualquier FUNCTION/PROCEDURE, por eso
// esta INIT va DESPUES de s_hActionRegistry/s_mtxActions.
INIT PROCEDURE _HixRouterMutexInit()

   s_mtxRouteDisp := hb_mutexCreate()

RETURN

// ============================================================
// _HixRouteSetSource — marca el "origen" que se registrara en el
// bootlog para las proximas llamadas a HIX_RouteAdd. Uso interno.
// ============================================================
FUNCTION _HixRouteSetSource( cSource )

   s_cRouteSource := iif( ValType( cSource ) == "C", cSource, "" )

RETURN NIL

// ============================================================
// HIX_RoutesLoad — inicializa el router y registra rutas del sistema.
// Llamar ANTES de THixServer:Start().
// ============================================================
FUNCTION HIX_RoutesLoad()

   IF s_hRoutes != NIL

      RETURN NIL  // Already initialized — idempotent to allow calling before Start()

   ENDIF

   s_hRoutes    := { => }
   s_aRouteOrder := {}
   s_mtxRoutes  := hb_mutexCreate()
   s_hHandlers  := { => }

   IF s_hActionRegistry == NIL
      s_hActionRegistry := { => }
      hb_HCaseMatch( s_hActionRegistry, .F. )   // lookup case-insensitive por robustez
      s_mtxActions      := hb_mutexCreate()
   ENDIF

   // [C8] globales — array vacio y mutex. HIX_RouteGlobalMwReset no los
   // destruye, solo vacia; por eso aqui solo creamos si estan a NIL.
   IF s_aGlobalMw == NIL
      s_aGlobalMw   := {}
      s_mtxGlobalMw := hb_mutexCreate()
   ENDIF

   // ping: público (health checks de balanceadores + herramientas de carga
   // cross-origin). Manda CORS wildcard y responde a OPTIONS/preflight.
   HIX_RouteAdd( "hix.ping",        HIX_PATH_PING,     {| oReq | _HixRoutePing( oReq ) }, "GET,OPTIONS" )
   // panel admin: solo si esta habilitado en config (admin.enabled=true)

   IF UConfig( "admin", "enabled", .T. )

      // endpoints admin: protegidos en prod por HIX_AdminCheck()
      HIX_RouteAdd( "hix.status",      HIX_PATH_STATUS,      {| oReq | iif( HIX_AdminCheck( oReq ), oReq:Respond( HIX_MetricsJson(), 200, "json" ), NIL ) },               "GET" )
      HIX_RouteAdd( "hix.info",        HIX_PATH_INFO,        {| oReq | iif( HIX_AdminCheck( oReq ), oReq:Respond( HIX_InfoHash(), 200, "json" ), NIL ) },                  "GET" )
      // [E1] endpoints mutantes requieren same-origin (Origin/Referer == Host).
      // Un <img src="/hix-stop"> cross-origin ahora recibe 403, no para el server.
      HIX_RouteAdd( "hix.bench_start", HIX_PATH_BENCH_START, {| oReq | iif( HIX_AdminMutateCheck( oReq ), _HixSysBenchStart( oReq ), NIL ) },                                  "GET,POST" )
      HIX_RouteAdd( "hix.bench_stop",  HIX_PATH_BENCH_STOP,  {| oReq | iif( HIX_AdminMutateCheck( oReq ), oReq:Respond( '{"bench":"stop","metrics":' + HIX_MetricsJson() + '}', "json" ), NIL ) }, "GET,POST" )
      HIX_RouteAdd( "hix.stop",        HIX_PATH_STOP,        {| oReq | iif( HIX_AdminMutateCheck( oReq ), _HixSysStop( oReq ), NIL ) },                                        "GET,POST" )
      // [E17] mutaciones de trace (query `mod=X&on=0/1`) requieren same-origin
      HIX_RouteAdd( "hix.trace",       HIX_PATH_TRACE,       {| oReq | iif( HIX_AdminMutateCheck( oReq ), _HixSysTrace( oReq ), NIL ) },                              "GET,POST" )
      HIX_RouteAdd( "hix.cache_clear", HIX_PATH_CACHE_CLEAR, {| oReq | iif( HIX_AdminMutateCheck( oReq ), _HixSysCacheClear( oReq ), NIL ) },                                  "GET,POST" )
      HIX_RouteAdd( "hix.monitor",     HIX_PATH_MONITOR,     {| oReq | iif( HIX_AdminCheck( oReq ), _HixSysServeFile( oReq, "html\monitor.html", "html" ), NIL ) },      "GET" )
      HIX_RouteAdd( "hix.index",          HIX_PATH_INDEX,          {| oReq | iif( HIX_AdminCheck( oReq ), _HixSysIndex( oReq ), NIL ) }, "GET" )
      // auth admin: públicas
      HIX_RouteAdd( "hix.login",          HIX_PATH_LOGIN,          {| oReq | _HixRouteLogin( oReq ) },  "GET,POST" )
      HIX_RouteAdd( "hix.logout",         HIX_PATH_LOGOUT,         {| oReq | iif( HIX_AdminOriginOk( oReq:Header( "origin","" ), oReq:Header( "referer","" ), oReq:Header( "host","" ), oReq:Scheme() ), HIX_AdminLogout( oReq ), oReq:Respond( '{"error":"cross-origin admin request rejected"}', 403, "json" ) ) }, "GET,POST" )
      HIX_RouteAdd( "hix.setup",          HIX_PATH_SETUP,          {| oReq | _HixRouteSetup( oReq ) },  "GET,POST" )
      HIX_RouteAdd( "hix.setup.api",      HIX_PATH_SETUP_API,      {| oReq | HIX_AdminSetupApi( oReq ) }, "POST" )
      // route management API
      // [E18] routes API: same-origin obligatorio + action path validado
      HIX_RouteAdd( "hix.routes.add",     HIX_PATH_ROUTES_ADD,     {| oReq | iif( HIX_AdminMutateCheck( oReq ), _HixSysRouteAdd( oReq ),       NIL ) }, "POST" )
      HIX_RouteAdd( "hix.routes.delete",  HIX_PATH_ROUTES_DELETE,  {| oReq | iif( HIX_AdminMutateCheck( oReq ), _HixSysRouteDelete( oReq ),    NIL ) }, "POST" )
      HIX_RouteAdd( "hix.routes.reload",  HIX_PATH_ROUTES_RELOAD,  {| oReq | iif( HIX_AdminMutateCheck( oReq ), _HixSysRouteReload( oReq ),    NIL ) }, "GET,POST"  )
      HIX_RouteAdd( "hix.routes.list",    HIX_PATH_ROUTES_LIST,    {| oReq | iif( HIX_AdminCheck( oReq ), _HixSysRouteList( oReq, .F. ), NIL ) }, "GET" )
      HIX_RouteAdd( "hix.routes.listall", HIX_PATH_ROUTES_LISTALL, {| oReq | iif( HIX_AdminCheck( oReq ), _HixSysRouteList( oReq, .T. ), NIL ) }, "GET" )

   ENDIF

   l( "Router: " + hb_NToS( Len( s_hRoutes ) ) + " rutas sistema registradas" )

RETURN NIL

// HIX_RoutesIsInit — .T. si el router ya está inicializado.
// Usado por THixServer para decidir si encola o despacha directamente.
FUNCTION HIX_RoutesIsInit()
RETURN s_hRoutes != NIL

// ============================================================
// [C8] HIX_RouteUseGlobal — registra un middleware global que
// corre antes del MW de ruta y tambien en las ramas 404/405.
// xMw: string (nombre de funcion) o codeblock {|oCtx| .T./.F.}.
// cName: etiqueta para logs (opcional).
// Idempotente por (ValType+ToString): no registra el mismo string dos veces.
// ============================================================
FUNCTION HIX_RouteUseGlobal( xMw, cName )

   LOCAL hEntry, hExisting, lDup

   hb_default( @cName, "" )

   IF ValType( xMw ) != "C" .AND. ValType( xMw ) != "B"
      lw( "HIX_RouteUseGlobal: xMw debe ser string o codeblock" )
      RETURN .F.
   ENDIF

   IF ValType( xMw ) == "C" .AND. Empty( xMw )
      RETURN .F.
   ENDIF

   IF s_aGlobalMw == NIL
      s_aGlobalMw   := {}
      s_mtxGlobalMw := hb_mutexCreate()
   ENDIF

   hEntry := { "func" => xMw, ;
               "name" => iif( Empty( cName ) .AND. ValType( xMw ) == "C", xMw, cName ) }

   hb_mutexLock( s_mtxGlobalMw )

   lDup := .F.
   IF ValType( xMw ) == "C"
      FOR EACH hExisting IN s_aGlobalMw
         IF ValType( hExisting[ "func" ] ) == "C" .AND. Upper( hExisting[ "func" ] ) == Upper( xMw )
            lDup := .T.
            EXIT
         ENDIF
      NEXT
   ENDIF

   IF ! lDup
      AAdd( s_aGlobalMw, hEntry )
   ENDIF

   hb_mutexUnlock( s_mtxGlobalMw )

RETURN ! lDup

// Snapshot/reset — para tests y para que HIX_RoutesSnapshot pueda
// incluir los globales en la fotografia.
FUNCTION HIX_RouteGlobalMwList()

   LOCAL aCopy

   IF s_aGlobalMw == NIL
      RETURN {}
   ENDIF

   hb_mutexLock( s_mtxGlobalMw )
   aCopy := AClone( s_aGlobalMw )
   hb_mutexUnlock( s_mtxGlobalMw )

RETURN aCopy

FUNCTION HIX_RouteGlobalMwReset()

   IF s_mtxGlobalMw == NIL
      RETURN NIL
   ENDIF

   hb_mutexLock( s_mtxGlobalMw )
   s_aGlobalMw := {}
   hb_mutexUnlock( s_mtxGlobalMw )

RETURN NIL

// ============================================================
// HIX_LoadRoutes — carga/recarga rutas desde <root>/routes/*.json
// Cada JSON es un array de objetos { name, pattern, action,
// method, middleware, scope }. Rutas duplicadas se sobreescriben
// y se listan al final como advertencias.
// Retorna número de rutas cargadas correctamente.
// ============================================================
FUNCTION HIX_LoadRoutes()

   LOCAL oCfg, cRoot, cRoutesDir, aFiles, aFile, cFile, cJson, xData
   LOCAL hRoute, cName, cPattern, cAction, cMethod, cMw, cScope, lStream
   LOCAL aErrors, nLoaded, nTotal, lDup, cErr

   aErrors := {}
   nLoaded := 0
   nTotal  := 0

   IF ! HIX_RoutesIsInit()

      HIX_RoutesLoad()

   ENDIF

   cRoot      := UConfig( "paths", "root", "www" )
   cRoutesDir := cRoot + hb_ps() + "routes"

   IF ! hb_vfDirExists( cRoutesDir )

      l( "HIX_LoadRoutes: directorio '" + cRoutesDir + "' no existe — sin rutas JSON" )
      RETURN 0

   ENDIF

   aFiles := hb_vfDirectory( cRoutesDir + hb_ps() + "*.json" )
   l( "HIX_LoadRoutes: " + hb_NToS( Len( aFiles ) ) + " fichero(s) en " + cRoutesDir )

   FOR EACH aFile IN aFiles

      cFile := cRoutesDir + hb_ps() + aFile[ 1 ]
      cJson := hb_MemoRead( cFile )

      IF Empty( cJson )

         lw( "HIX_LoadRoutes: fichero vacio: " + aFile[ 1 ] )
         LOOP

      ENDIF

      xData := NIL
      hb_jsonDecode( cJson, @xData )

      IF ValType( xData ) != "A"

         lw( "HIX_LoadRoutes: JSON invalido en " + aFile[ 1 ] + " (se espera array)" )
         LOOP

      ENDIF

      l( "HIX_LoadRoutes: [FILE] " + aFile[ 1 ] + " (" + hb_NToS( Len( xData ) ) + " rutas)" )
      _HixRouteSetSource( aFile[ 1 ] )

      FOR EACH hRoute IN xData

         IF ValType( hRoute ) != "H"

            lw( "HIX_LoadRoutes: [SKIP] entrada no es hash en " + aFile[ 1 ] )
            LOOP

         ENDIF

         // [A4.03] HB_HCaseMatch -> lookups O(1) en lugar de linear scan
         HB_HCaseMatch( hRoute, .F. )

         cName    := hb_HGetDef( hRoute, "name",       "" )
         cPattern := hb_HGetDef( hRoute, "url",        "" )

         IF Empty( cPattern )

            cPattern := hb_HGetDef( hRoute, "pattern", "" )

         ENDIF

         cAction  := hb_HGetDef( hRoute, "action",     "" )
         cMethod  := hb_HGetDef( hRoute, "method",     "*" )
         cMw      := hb_HGetDef( hRoute, "middleware", "" )
         cScope   := hb_HGetDef( hRoute, "scope",      "" )
         lStream  := hb_HGetDef( hRoute, "stream",     .F. )

         nTotal++

         // Reservado: nombres hix.* son exclusivos del sistema

         IF Left( Lower( cName ), 4 ) == "hix."

            lw( "HIX_LoadRoutes: nombre reservado '" + cName + "' en " + aFile[ 1 ] + " — ignorado" )
            LOOP

         ENDIF

         // Detectar duplicado antes de registrar
         hb_mutexLock( s_mtxRoutes )
         lDup := hb_HHasKey( s_hRoutes, cName )
         hb_mutexUnlock( s_mtxRoutes )

         IF lDup

            AAdd( aErrors, "'" + cName + "' (" + cPattern + ") en " + aFile[ 1 ] )

         ENDIF

         l( "HIX_LoadRoutes: [ROUTE] " + PadR( cName, 32 ) + PadR( cMethod, 20 ) + cPattern + ;
            iif( Empty( cAction ), "", " -> " + cAction ) )

         IF HIX_RouteAdd( cName, cPattern, cAction, cMethod, cMw, cScope, NIL, .T., lStream )

            nLoaded++

         ENDIF

      NEXT

   NEXT

   _HixRouteSetSource( "" )

   // Resumen de duplicados al final

   IF ! Empty( aErrors )

      lw( "HIX_LoadRoutes: Rutas duplicadas redefinidas (" + hb_NToS( Len( aErrors ) ) + "):" )

      FOR EACH cErr IN aErrors

         lw( "  DUPLICADO: " + cErr )

      NEXT

   ENDIF

   l( "HIX_LoadRoutes: " + hb_NToS( nLoaded ) + "/" + hb_NToS( nTotal ) + " rutas cargadas" )

RETURN nLoaded

// ============================================================
// HIX_RouteRegisterAction — whitelist para acciones string.
// [A1.01] El router rechaza acciones-por-nombre no registradas.
// Ejemplo:  HIX_RouteRegisterAction( "MyHandler", {|oReq| MyHandler(oReq) } )
// bBlock puede ser un codeblock o un puntero a función (@Fn()).
// Devuelve .T. si registrada, .F. si args inválidos.
// ============================================================
FUNCTION HIX_RouteRegisterAction( cName, bBlock )

   IF ValType( cName ) != "C" .OR. Empty( cName )
      le( "HIX_RouteRegisterAction: cName inválido" )
      RETURN .F.
   ENDIF

   IF ValType( bBlock ) != "B"
      le( "HIX_RouteRegisterAction: bBlock debe ser codeblock (@Fn() o {|o|Fn(o)})" )
      RETURN .F.
   ENDIF

   IF s_hActionRegistry == NIL
      // Boot temprano — inicializa mínimamente sin depender de HIX_RoutesLoad
      s_hActionRegistry := { => }
      hb_HCaseMatch( s_hActionRegistry, .F. )
      s_mtxActions      := hb_mutexCreate()
   ENDIF

   hb_mutexLock( s_mtxActions )
   s_hActionRegistry[ cName ] := bBlock
   hb_mutexUnlock( s_mtxActions )

RETURN .T.

// ============================================================
// HIX_RouteHasAction — .T. si cName está registrado.
// ============================================================
FUNCTION HIX_RouteHasAction( cName )

   LOCAL lHas := .F.

   IF s_hActionRegistry == NIL .OR. ValType( cName ) != "C"
      RETURN .F.
   ENDIF

   hb_mutexLock( s_mtxActions )
   lHas := hb_HHasKey( s_hActionRegistry, cName )
   hb_mutexUnlock( s_mtxActions )

RETURN lHas

// ============================================================
// HIX_RouteGetAction — devuelve el codeblock registrado o NIL.
// ============================================================
FUNCTION HIX_RouteGetAction( cName )

   LOCAL bBlock := NIL

   IF s_hActionRegistry == NIL .OR. ValType( cName ) != "C"
      RETURN NIL
   ENDIF

   hb_mutexLock( s_mtxActions )
   IF hb_HHasKey( s_hActionRegistry, cName )
      bBlock := s_hActionRegistry[ cName ]
   ENDIF
   hb_mutexUnlock( s_mtxActions )

RETURN bBlock

// ============================================================
// HIX_RouteAdd — registra una ruta.
// cName    : identificador lógico único ("user.detail")
// cPattern : URL con :vars o regex directa ("/users/:id")
// bAction  : codeblock {|oReq|} o nombre de función (string).
//            [A1.01] Las acciones-por-nombre requieren registro previo
//            con HIX_RouteRegisterAction(). Sin registro → 500 en runtime.
// cMethod  : "GET" | "GET,POST" | "*" (default: "*")
// cMw      : nombre de función middleware — un solo nombre (opcional)
// cScope   : string libre pasado al contexto (opcional)
// uCargo   : dato libre pasado junto con hParams (opcional)
// lReplace : .T. sobreescribe si ya existe (default: .F. → retorna .F.)
// lStream  : .T. si la ruta es de streaming (SSE, long chunked, long-poll).
//            El dispatcher usa server.stream_exec_timeout_ms (default 0)
//            en vez del exec_timeout_ms global para no matar la conexión.
// ============================================================
FUNCTION HIX_RouteAdd( cName, cPattern, bAction, cMethod, cMw, cScope, uCargo, lReplace, lStream )

   LOCAL cRegexp, aVarNames := {}, pCompiled, nScore, cBootCargo

   hb_default( @cMethod,  "*"  )
   hb_default( @cMw,      ""   )
   hb_default( @cScope,   ""   )
   hb_default( @uCargo,   NIL  )
   hb_default( @lReplace, .F.  )
   hb_default( @lStream,  .F.  )

   IF Empty( cName )

      le( "HIX_RouteAdd: route name is NIL or empty — ignored" )
      RETURN .F.

   ENDIF

   IF Empty( cPattern )

      le( "HIX_RouteAdd: pattern is NIL or empty for route '" + cName + "' — ignored" )
      RETURN .F.

   ENDIF

   // [E6] Si estamos dentro de HIX_RouteGroup, bufferear la ruta en vez de
   // publicarla en s_hRoutes. El grupo aplicara prefijo/scope/mw y hara
   // merge atomico al salir — sin ventana de "ruta visible sin prefijo".
   IF t_lInGroup

      AAdd( t_aGroupBuf, { ;
         "name"     => cName,    ;
         "pattern"  => cPattern, ;
         "action"   => bAction,  ;
         "method"   => cMethod,  ;
         "mw"       => cMw,      ;
         "scope"    => cScope,   ;
         "cargo"    => uCargo,   ;
         "replace"  => lReplace, ;
         "stream"   => lStream   ;
      } )
      RETURN .T.

   ENDIF

   cMethod := Upper( cMethod )

   // Normalizar método y añadir OPTIONS para CORS preflight

   IF cMethod == "*"

      cMethod := "GET,POST,PUT,DELETE,OPTIONS"
   ELSEIF ! "OPTIONS" $ cMethod
      cMethod += ",OPTIONS"

   ENDIF

   // Asegurar que el patrón empiece por /

   IF Left( cPattern, 1 ) != "/"

      cPattern := "/" + cPattern

   ENDIF

   // Convertir :vars a grupos regex y recoger nombres
   cRegexp := _HixPatternToRegexp( cPattern, @aVarNames )

   // Compilar regexp
   pCompiled := hb_regexComp( "^" + cRegexp + "$" )

   IF pCompiled == NIL

      lw( "HIX_RouteAdd: regexp inválida para '" + cName + "': " + cPattern )
      RETURN .F.

   ENDIF

   nScore := _HixRouteScore( cPattern )

   hb_mutexLock( s_mtxRoutes )

   IF hb_HHasKey( s_hRoutes, cName )

      IF ! lReplace

         hb_mutexUnlock( s_mtxRoutes )
         le( "Duplicate route name '" + cName + "' — ignored" )
         RETURN .F.

      ENDIF

      // [A3.1.4] reemplazar una ruta existente durante la carga es sospechoso
      // → warning para que sea visible sin DEBUG habilitado.
      lw( "Ruta reemplazada: " + cName )
      _HixOrderRemove( cName )

   ENDIF

   s_hRoutes[ cName ] := { ;
      "pattern"    => cPattern,  ;
      "regexp"     => pCompiled, ;
      "action"     => bAction,   ;
      "method"     => cMethod,   ;
      "middleware" => cMw,       ;
      "scope"      => cScope,    ;
      "cargo"      => uCargo,    ;
      "stream"     => lStream,   ;
      "varnames"   => aVarNames, ;
      "score"      => nScore     ;
      }
   _HixOrderInsert( cName, nScore )
   hb_mutexUnlock( s_mtxRoutes )

   // Skip rutas de sistema (hix.*) en el bootlog

   IF Left( Lower( cName ), 4 ) != "hix."

      cBootCargo := "type:" + ;
         iif( Empty( s_cRouteSource ), ;
         "compiled", ;
         "file[" + s_cRouteSource + "]" ) + ;
         ", route=[" + cPattern + "]" + ;
         ", method[" + cMethod + "]" + ;
         ", context:[" + cScope + "]"
      HIX_BootLogAdd( "routes", "init", .T., cName, cBootCargo )

   ENDIF

   l( "Ruta registrada: [" + cMethod + "] " + cPattern + " → " + cName )

RETURN .T.

// Shortcuts eliminados — usar oServer:AddRouteGet/Post/Put/Delete()

// ============================================================
// HIX_RoutesSnapshot / HIX_RoutesRestore — for in-process test isolation.
// Snapshot clones the live route hash; restore replaces it.
// Both are mutex-protected.
// ============================================================
FUNCTION HIX_RoutesSnapshot()

   LOCAL hSnap, aGlobals

   hb_mutexLock( s_mtxRoutes )
   hSnap := { "routes" => hb_HClone( s_hRoutes ), "order" => AClone( s_aRouteOrder ) }
   hb_mutexUnlock( s_mtxRoutes )

   // [C8] incluir globales para idempotencia del test
   aGlobals := {}
   IF s_mtxGlobalMw != NIL
      hb_mutexLock( s_mtxGlobalMw )
      IF s_aGlobalMw != NIL
         aGlobals := AClone( s_aGlobalMw )
      ENDIF
      hb_mutexUnlock( s_mtxGlobalMw )
   ENDIF
   hSnap[ "globals" ] := aGlobals

RETURN hSnap

FUNCTION HIX_RoutesRestore( hSnap )

   hb_mutexLock( s_mtxRoutes )
   s_hRoutes    := hSnap[ "routes" ]
   s_aRouteOrder := hSnap[ "order" ]
   hb_mutexUnlock( s_mtxRoutes )

   // [C8] restaurar globales si venian en el snapshot
   IF hb_HHasKey( hSnap, "globals" ) .AND. s_mtxGlobalMw != NIL
      hb_mutexLock( s_mtxGlobalMw )
      s_aGlobalMw := AClone( hSnap[ "globals" ] )
      hb_mutexUnlock( s_mtxGlobalMw )
   ENDIF

RETURN NIL

// HIX_RouteDelete — elimina una ruta en caliente.
// ============================================================
FUNCTION HIX_RouteDelete( cName )

   hb_mutexLock( s_mtxRoutes )

   IF hb_HHasKey( s_hRoutes, cName )

      hb_HDel( s_hRoutes, cName )
      _HixOrderRemove( cName )
      ld( "Ruta eliminada: " + cName )

   ENDIF

   hb_mutexUnlock( s_mtxRoutes )

RETURN NIL

// ============================================================
// HIX_RouteList — devuelve array de hashes para debug/monitor.
// ============================================================
FUNCTION HIX_RouteList()

   LOCAL aResult := {}, cName, hRoute, hItem
   LOCAL hRoutes

   // Router no inicializado (sin HIX_RoutesLoad() ni THixServer:Start()):
   // s_hRoutes y s_mtxRoutes siguen a NIL y hb_mutexLock()/hb_HKeys()
   // abortarian con "Argument error". Coherente con el resto de la API
   // publica del router, que ya comprueba HIX_RoutesIsInit().
   IF s_hRoutes == NIL

      RETURN aResult

   ENDIF

   hb_mutexLock( s_mtxRoutes )
   hRoutes := hb_HClone( s_hRoutes )
   hb_mutexUnlock( s_mtxRoutes )

   FOR EACH cName IN hb_HKeys( hRoutes )

      hRoute := hRoutes[ cName ]
      hItem  := { ;
         "name"    => cName,                              ;
         "pattern" => hRoute[ "pattern" ],                  ;
         "method"  => hRoute[ "method" ],                   ;
         "scope"   => hRoute[ "scope" ],                    ;
         "stream"  => hb_HGetDef( hRoute, "stream", .F. ), ;
         "cargo"   => hb_HGetDef( hRoute, "cargo", NIL ) ;
         }
      AAdd( aResult, hItem )

   NEXT

RETURN aResult

// ============================================================
// HIX_RouteGroup — helper de agrupación sin magia.
// cPrefix     : prefijo de URL para todas las rutas del grupo
// cScope      : scope común (se aplica si la ruta no define uno)
// cMiddleware : middleware común (se prepende al de la ruta)
// bBlock      : codeblock {|oServer|} — recibe el objeto servidor
// oServer     : instancia THixServer pasada al bloque (puede ser NIL)
//
// Dentro de bBlock usar oServer:AddRoute*(). El grupo aplica
// prefijo + defaults a todas las rutas registradas dentro.
// ============================================================
FUNCTION HIX_RouteGroup( cPrefix, cMw, cScope, bBlock, oServer )

   LOCAL aBuf, hEntry, i, cPattern, cEffectiveMw, cEffectiveScope
   LOCAL lWasInGroup := t_lInGroup
   LOCAL aOldBuf     := t_aGroupBuf

   hb_default( @cPrefix, "" )
   hb_default( @cMw,     "" )
   hb_default( @cScope,  "" )

   // [E6] Activar buffer thread-local. Soporta grupos anidados: al salir
   // restauramos el buffer anterior (si lo habia).
   t_lInGroup  := .T.
   t_aGroupBuf := {}

   TRY
      Eval( bBlock, oServer )
   FINALLY
      aBuf        := t_aGroupBuf
      t_lInGroup  := lWasInGroup
      t_aGroupBuf := aOldBuf
   END

   // Si estamos dentro de otro grupo (anidado), empujar las rutas al
   // buffer del grupo exterior aplicando SOLO nuestros propios defaults.
   // El grupo exterior aplicara su prefijo/mw cuando el stack termine.
   IF lWasInGroup

      FOR i := 1 TO Len( aBuf )

         hEntry := aBuf[ i ]
         IF ! Empty( cPrefix )
            hEntry[ "pattern" ] := cPrefix + hEntry[ "pattern" ]
         ENDIF
         IF Empty( hEntry[ "scope" ] ) .AND. ! Empty( cScope )
            hEntry[ "scope" ] := cScope
         ENDIF
         IF Empty( hEntry[ "mw" ] ) .AND. ! Empty( cMw )
            hEntry[ "mw" ] := cMw
         ENDIF
         AAdd( t_aGroupBuf, hEntry )

      NEXT
      RETURN NIL

   ENDIF

   // [E6] Grupo raiz: aplicar defaults + delegar a HIX_RouteAdd ya con la
   // ruta definitiva. HIX_RouteAdd ve t_lInGroup = .F. y hace el camino
   // normal (compila regex, lock, store, log, bootlog).
   FOR i := 1 TO Len( aBuf )

      hEntry := aBuf[ i ]

      cPattern := iif( Empty( cPrefix ), hEntry[ "pattern" ], cPrefix + hEntry[ "pattern" ] )

      cEffectiveScope := iif( Empty( hEntry[ "scope" ] ), cScope, hEntry[ "scope" ] )
      cEffectiveMw    := iif( Empty( hEntry[ "mw" ] ),    cMw,    hEntry[ "mw" ] )

      HIX_RouteAdd( hEntry[ "name" ], cPattern, hEntry[ "action" ], ;
         hEntry[ "method" ], cEffectiveMw, cEffectiveScope, ;
         hEntry[ "cargo" ], hEntry[ "replace" ], hEntry[ "stream" ] )

   NEXT

RETURN NIL

// ============================================================
// HIX_RouteSetHandler — registra handler de error.
// cEvent : "404" | "405"
// bAction: codeblock {|oReq [, cAllowed]|}
// ============================================================
FUNCTION HIX_RouteSetHandler( cEvent, bAction )

   IF bAction == NIL

      IF hb_HHasKey( s_hHandlers, cEvent )

         hb_HDel( s_hHandlers, cEvent )

      ENDIF

   ELSE
      s_hHandlers[ cEvent ] := bAction
      ld( "Handler registrado: " + cEvent )

   ENDIF

RETURN NIL

// ============================================================
// HIX_RouteDispatch — punto de entrada principal desde el worker.
// Busca la ruta, ejecuta middleware y action.
// Gestiona 404/405 automáticamente.
// ============================================================
FUNCTION HIX_RouteDispatch( oReq )

   LOCAL hRoutes, aOrder, cName, hRoute, aMatches, hParams, oCtx
   LOCAL lPathFound := .F., cAllowedMethods := ""
   LOCAL cMatchPath

   // [C9] limpiar usuario autenticado del THREAD STATIC antes de procesar.
   // Sin esto el worker reciclado arrastraria el user de la peticion previa
   // y UCurrentUser() devolveria ese user en una peticion anonima posterior.
   HIX_MwAuthResetThread()

   // [A3.1.7] normalizar path antes del match — elimina divergencia con dispatcher
   oReq:cPath := HIX_PathNormalize( oReq:cPath )

   // [A4.12] /users/ y /users son equivalentes para rutas API.
   // Strip trailing slash solo para el match; oReq:cPath se preserva para que
   // el dispatcher 404-fallback vea la barra y _HixResolveIndex pueda redirigir
   // solicitudes de directorio correctamente (sin crear un redirect infinito).
   cMatchPath := oReq:cPath
   IF Len( cMatchPath ) > 1 .AND. Right( cMatchPath, 1 ) == "/"
      cMatchPath := Left( cMatchPath, Len( cMatchPath ) - 1 )
   ENDIF

   hb_mutexLock( s_mtxRoutes )
   hRoutes := hb_HClone( s_hRoutes )
   aOrder  := AClone( s_aRouteOrder )
   hb_mutexUnlock( s_mtxRoutes )

   FOR EACH cName IN aOrder

      hRoute   := hRoutes[ cName ]
      aMatches := hb_regex( hRoute[ "regexp" ], cMatchPath )

      IF ! Empty( aMatches )

         lPathFound := .T.

         IF _HixMethodAllowed( hRoute[ "method" ], oReq:cMethod )

            hParams := _HixBuildParams( hRoute[ "varnames" ], aMatches )

            IF ! _HixRunMiddleware( hRoute[ "middleware" ], hRoute[ "scope" ], oReq )

               RETURN .T.  // middleware cortó la cadena

            ENDIF

            _HixEvalAction( hRoute[ "action" ], oReq, hParams, cName, ;
               iif( hb_HGetDef( hRoute, "stream", .F. ), ;
                  UConfig( "server", "stream_exec_timeout_ms", 0 ), ;
                  NIL ) )
            RETURN .T.
         ELSE
            // Acumular métodos permitidos para 405
            cAllowedMethods += iif( Empty( cAllowedMethods ), "", "," ) + hRoute[ "method" ]

         ENDIF

      ENDIF

   NEXT

   // 404 o 405

   // [C8] 404/405 tambien deben pasar por los middlewares globales. Si uno
   // corta la cadena (rate-limit, sec-headers, maintenance...), devolvemos
   // directamente sin invocar el handler de error.
   HIX_SetRequest( oReq )
   oCtx := THixContext():New( oReq, "", "" )
   HIX_SetContext( oCtx )
   oReq:hData[ "_ctx" ] := oCtx

   IF ! _HixRunGlobals( oCtx )
      IF ! oCtx:lHandled
         HIX_HttpError( oReq, 403 )
      ELSEIF ! oReq:lResponded .AND. ! Empty( oReq:cEchoBuffer )
         oReq:Respond( oReq:cEchoBuffer, oReq:nResponseStatus, oReq:cResponseMime )
         HIX_EchoClear()
      ENDIF
      RETURN .T.
   ENDIF

   IF lPathFound

      IF hb_HHasKey( s_hHandlers, "405" )

         Eval( s_hHandlers[ "405" ], oReq, cAllowedMethods )
         IF ! oReq:lResponded .AND. ! Empty( oReq:cEchoBuffer )
            oReq:Respond( oReq:cEchoBuffer, oReq:nResponseStatus, oReq:cResponseMime )
            HIX_EchoClear()
         ENDIF
      ELSE
         oReq:lKeepAlive := .F.
         HIX_HttpError( oReq, 405, cAllowedMethods )

      ENDIF

   ELSE

      // [A3.1.3] hello-page para "/" cuando no hay handler 404 o cuando el
      // default_page no existe. Si existe www/<default_page>, cae al handler
      // 404 (dispatcher) que lo sirve directamente.
      IF oReq:cPath == "/" .AND. ( ! hb_HHasKey( s_hHandlers, "404" ) .OR. ;
            ! hb_FileExists( UConfig( "paths", "root", "www" ) + hb_ps() + ;
                             UConfig( "app", "default_page", "index.html" ) ) )

         oReq:Respond( HIX_HelloPage(), 200, "html" )

      ELSEIF hb_HHasKey( s_hHandlers, "404" )

         Eval( s_hHandlers[ "404" ], oReq )
         IF ! oReq:lResponded .AND. ! Empty( oReq:cEchoBuffer )
            oReq:Respond( oReq:cEchoBuffer, oReq:nResponseStatus, oReq:cResponseMime )
            HIX_EchoClear()
         ENDIF

      ELSE
         oReq:lKeepAlive := .F.
         HIX_HttpError( oReq, 404 )

      ENDIF

   ENDIF

RETURN .T.

// ============================================================
// Helpers privados
// ============================================================

// Case-insensitive hash lookup — hb_jsonDecode may uppercase keys
// URoute( cName, param1, param2, ... ) — genera URL a partir del nombre de ruta
// Reemplaza los placeholders :param en orden con los argumentos recibidos.
// Valores no-string se convierten con UStr().
FUNCTION URoute( cName, ... )

   LOCAL hRoute, cUrl, i, nPos, nEnd
   LOCAL aAll  := hb_AParams()
   LOCAL aArgs := {}
   LOCAL j

   FOR j := 2 TO Len( aAll )

      AAdd( aArgs, aAll[ j ] )

   NEXT

   hb_mutexLock( s_mtxRoutes )
   IF s_hRoutes == NIL .OR. ! hb_HHasKey( s_hRoutes, cName )
      hb_mutexUnlock( s_mtxRoutes )
      lw( "URoute: ruta '" + cName + "' no encontrada" )
      RETURN ""
   ENDIF
   hRoute := hb_HClone( s_hRoutes[ cName ] )
   hb_mutexUnlock( s_mtxRoutes )

   cUrl := hRoute[ "pattern" ]

   IF Len( aArgs ) < Len( hRoute[ "varnames" ] )

      lw( "URoute: ruta '" + cName + "' requiere " + ;
         hb_NToS( Len( hRoute[ "varnames" ] ) ) + " parámetro(s)" )
      RETURN ""

   ENDIF

   FOR i := 1 TO Len( aArgs )

      nPos := At( ":", cUrl )

      IF nPos == 0

         EXIT

      ENDIF

      nEnd := nPos

      DO WHILE nEnd < Len( cUrl ) .AND. SubStr( cUrl, nEnd + 1, 1 ) != "/"

         nEnd++

      ENDDO

      cUrl := Left( cUrl, nPos - 1 ) + HIX_UrlEncode( UStr( aArgs[ i ] ) ) + SubStr( cUrl, nEnd + 1 )

   NEXT

RETURN cUrl

STATIC FUNCTION _HGet( h, cKey, xDef )

   LOCAL cK

   cKey := Lower( cKey )

   FOR EACH cK IN hb_HKeys( h )

      IF Lower( cK ) == cKey

         RETURN h[ cK ]

      ENDIF

   NEXT

RETURN xDef

// Convierte patrón con :vars a regexp y extrae nombres de variables
STATIC FUNCTION _HixPatternToRegexp( cPattern, aVarNames )

   LOCAL cResult := "", nPos := 1, nEnd, nClose, c, cVarName, lOptional, cConstraint
   LOCAL nParenDepth := 0    // A1.25 — no escapar contenido dentro de () (regex grupo)

   aVarNames := {}

   DO WHILE nPos <= Len( cPattern )

      c := SubStr( cPattern, nPos, 1 )

      IF c == ":"

         nEnd := nPos + 1

         DO WHILE nEnd <= Len( cPattern )

            c := SubStr( cPattern, nEnd, 1 )

            IF ( c >= "a" .AND. c <= "z" ) .OR. ( c >= "A" .AND. c <= "Z" ) .OR. ;
                  ( c >= "0" .AND. c <= "9" ) .OR. c == "_"

               nEnd++
            ELSE
               EXIT

            ENDIF

         ENDDO

         cVarName    := SubStr( cPattern, nPos + 1, nEnd - nPos - 1 )
         cConstraint := "[^/]+"

         IF SubStr( cPattern, nEnd, 1 ) == "("

            nClose := hb_At( ")", cPattern, nEnd + 1 )

            IF nClose > nEnd

               cConstraint := SubStr( cPattern, nEnd + 1, nClose - nEnd - 1 )
               nEnd := nClose + 1

            ENDIF

         ENDIF

         lOptional := ( SubStr( cPattern, nEnd, 1 ) == "!" )

         IF lOptional

            IF Right( cResult, 1 ) == "/"

               cResult := Left( cResult, Len( cResult ) - 1 )

            ENDIF

            cResult += "(?:/(" + cConstraint + "))?/?"
            nEnd++
         ELSE
            cResult += "(" + cConstraint + ")"

         ENDIF

         AAdd( aVarNames, cVarName )
         nPos := nEnd
      ELSE
         // A1.25 — escapar `.` literal en segmentos fuera de grupos ().
         // Antes: "/v1.0/data" -> "^/v1.0/data$" hacía que `.` matchease
         // cualquier char, permitiendo /v1X0/data. Ahora `.` va literal.
         // Dentro de () respetamos el regex del usuario (feature existente:
         // `/items/([0-9]+)` como grupo regex directo con captura _N).
         // `*` fuera de () sigue siendo wildcard tipo path (`/api/*`).
         DO CASE
         CASE c == "("
            nParenDepth++
            cResult += c
         CASE c == ")"
            IF nParenDepth > 0 ; nParenDepth-- ; ENDIF
            cResult += c
         CASE nParenDepth > 0
            cResult += c
         CASE c == "*"
            cResult += ".*"
         // [E9] escapar TODOS los metacaracteres regex fuera de grupos.
         // Antes solo `.` iba escapado — un patron "/items+" dejaba `+`
         // como quantifier del regex engine ("una o mas 's'"), lo que
         // permitia a un atacante forzar matches ambiguos o hacer DoS
         // con backtracking catastrofico via `?`, `|`, `{,}`.
         // Dentro de () seguimos respetando el regex del usuario.
         CASE c == "." .OR. c == "+" .OR. c == "?" .OR. c == "{" .OR. ;
              c == "}" .OR. c == "[" .OR. c == "]" .OR. c == "|" .OR. ;
              c == "^" .OR. c == "$" .OR. c == Chr( 92 )
            cResult += Chr( 92 ) + c
         OTHERWISE
            cResult += c
         ENDCASE
         nPos++

      ENDIF

   ENDDO

RETURN cResult

// Test hook público — expone _HixPatternToRegexp para audit tests.
FUNCTION HIX_PatternToRegexpForTest( cPattern )
   LOCAL aVars := {}
RETURN _HixPatternToRegexp( cPattern, @aVars )

// Comprueba si cMethod está permitido en cAllowed (comma-separated)
STATIC FUNCTION _HixMethodAllowed( cAllowed, cMethod )

   LOCAL aMethods := hb_ATokens( cAllowed, "," ), cM

   FOR EACH cM IN aMethods

      IF Upper( AllTrim( cM ) ) == Upper( AllTrim( cMethod ) )

         RETURN .T.

      ENDIF

   NEXT

RETURN .F.

// Construye hash de parámetros desde grupos regex.
// _N solo para grupos sin nombre (regex pura); :var siempre por nombre.
STATIC FUNCTION _HixBuildParams( aVarNames, aMatches )

   LOCAL hParams := { => }, i

   FOR i := 2 TO Len( aMatches )

      IF ( i - 1 ) > Len( aVarNames ) .OR. Empty( aVarNames[ i - 1 ] )

         hParams[ "_" + hb_NToS( i - 1 ) ] := iif( aMatches[ i ] == NIL, "", aMatches[ i ] )

      ENDIF

   NEXT

   FOR i := 1 TO Len( aVarNames )

      IF i + 1 <= Len( aMatches )

         hParams[ aVarNames[ i ] ] := iif( aMatches[ i + 1 ] == NIL, "", aMatches[ i + 1 ] )
      ELSE
         hParams[ aVarNames[ i ] ] := ""

      ENDIF

   NEXT

RETURN hParams

// [C8] Ejecuta los middlewares globales registrados via HIX_RouteUseGlobal.
// Devuelve .F. si alguno corta la cadena. El flush/response lo hace el caller.
STATIC FUNCTION _HixRunGlobals( oCtx )

   LOCAL aSnap, hEntry, oMw

   IF s_aGlobalMw == NIL .OR. Len( s_aGlobalMw ) == 0
      RETURN .T.
   ENDIF

   hb_mutexLock( s_mtxGlobalMw )
   aSnap := AClone( s_aGlobalMw )
   hb_mutexUnlock( s_mtxGlobalMw )

   FOR EACH hEntry IN aSnap

      oMw := UMiddleware():New( hEntry[ "func" ], hEntry[ "name" ] )

      IF ! oMw:Run( oCtx )
         RETURN .F.
      ENDIF

   NEXT

RETURN .T.

// Calls the middleware function for the route. Returns .F. if it cuts the chain.
// If MW returned .F. and did not respond: dispatch cOnFail route or send 403.
STATIC FUNCTION _HixRunMiddleware( cMw, cScope, oReq )

   LOCAL oCtx, oMw, lOk
   LOCAL aMwList, cOneMw, oBase

   oCtx := THixContext():New( oReq, cMw, cScope )
   HIX_SetContext( oCtx )
   HIX_SetRequest( oReq )
   oReq:hData[ "_ctx" ] := oCtx

   // [C8] globales siempre primero — aunque la ruta no declare MW propio.
   IF ! _HixRunGlobals( oCtx )
      lOk := .F.
      IF ! oCtx:lHandled
         IF ! Empty( oCtx:cOnFail )
            _HixDispatchOnFail( oReq, oCtx:cOnFail )
         ELSE
            HIX_HttpError( oReq, 403 )
         ENDIF
      ELSEIF ! oReq:lResponded .AND. ! Empty( oReq:cEchoBuffer )
         oReq:Respond( oReq:cEchoBuffer, oReq:nResponseStatus, oReq:cResponseMime )
         HIX_EchoClear()
      ENDIF
      RETURN lOk
   ENDIF

   IF Empty( cMw )

      RETURN .T.

   ENDIF

   // Comma-separated names ("Mw1,Mw2") — run as a sequential pipeline.
   // A single macro "{|oCtx|Mw1,Mw2(oCtx)}" treats Mw1 as a variable
   // (no parens), causing "Variable does not exist" at runtime.
   IF At( ",", cMw ) > 0

      aMwList := hb_ATokens( cMw, "," )
      oBase   := UBaseMiddleware():New( oCtx )
      FOR EACH cOneMw IN aMwList
         oBase:Add( UMiddleware():New( AllTrim( cOneMw ), AllTrim( cOneMw ) ) )
      NEXT
      lOk := oBase:Run()

   ELSE

      oMw := UMiddleware():New( cMw, cMw )
      lOk := oMw:Run( oCtx )

   ENDIF

   IF ! lOk .AND. ! oCtx:lHandled

      IF ! Empty( oCtx:cOnFail )

         _HixDispatchOnFail( oReq, oCtx:cOnFail )
      ELSE
         HIX_HttpError( oReq, 403 )

      ENDIF

   ELSEIF ! lOk .AND. oCtx:lHandled

      // Short-circuit flush: middleware wrote to the echo buffer via
      // USend*/HIX_Echo and cut the chain (RETURN .F.). _HixEvalAction
      // never runs, so mirror its final flush here to guarantee the
      // client receives the response.
      IF ! oReq:lResponded .AND. ! Empty( oReq:cEchoBuffer )

         oReq:Respond( oReq:cEchoBuffer, oReq:nResponseStatus, oReq:cResponseMime )
         HIX_EchoClear()

      ENDIF

   ENDIF

RETURN lOk

// Audit A2.06 — helper interno con lock siempre-tomado. Reemplaza las
// 2 secuencias `IF s_oRouteDisp == NIL ... ENDIF` inline que no tenian
// sincronizacion. cRoot se lee de config solo en la primera creacion
// (comportamiento identico al pre-fix).
STATIC FUNCTION _HixEnsureRouteDisp()

   LOCAL cRoot

   hb_mutexLock( s_mtxRouteDisp )

   IF s_oRouteDisp == NIL

      cRoot := UConfig( "paths", "root", "www" )
      s_oRouteDisp := THixDispatcher():New( cRoot )

   ENDIF

   hb_mutexUnlock( s_mtxRouteDisp )

RETURN s_oRouteDisp

// Public wrappers para tests A2.06 — el ref permite verificar
// singleton, el reset permite empezar desde estado NIL sin depender
// de tests previos.
FUNCTION HIX_RouteDispRef()
RETURN _HixEnsureRouteDisp()

FUNCTION HIX_RouteDispReset()

   hb_mutexLock( s_mtxRouteDisp )
   s_oRouteDisp := NIL
   hb_mutexUnlock( s_mtxRouteDisp )

RETURN NIL

// Dispatches the cOnFail route using the same request object.
// The original headers, query params, and body remain accessible to the handler.
STATIC FUNCTION _HixDispatchOnFail( oReq, cOnFail )

   _HixEnsureRouteDisp()

   oReq:cPath := cOnFail
   s_oRouteDisp:Dispatch( oReq )

RETURN NIL

// Evalúa la action: codeblock, nombre de función (string) o ruta de fichero.
// nTimeoutMs (opcional) sobrescribe el timeout del dispatcher para esta
// invocación. NIL = usar el default global (::nExecTimeout). Se propaga
// desde el router solo para rutas marcadas "stream": true.
STATIC FUNCTION _HixEvalAction( bAction, oReq, hParams, cRouteName, nTimeoutMs )

   LOCAL bFunc, cExt, cPhysical, xResult, cPath
   LOCAL hClass, cFileName, nAt, cDir, cFileSpec

   hb_default( @cRouteName, "" )
   oReq:hParam          := hParams
   oReq:hData[ "_ctx" ] := HIX_GetContext()
   HIX_SetRequest( oReq )

   TRY

      IF ValType( bAction ) == "B"

         xResult := Eval( bAction, oReq )

         IF ! oReq:lResponded .AND. Empty( oReq:cEchoBuffer ) .AND. xResult != NIL

            // HIX_EchoAdd( hb_CStr( xResult ) )
            HIX_Echo( UStr( xResult ) )

         ENDIF

      ELSEIF ValType( bAction ) == "C" .AND. ! Empty( bAction )
         cExt := Lower( hb_FNameExt( bAction ) )

         IF ! Empty( cExt )

            // Audit A2.06 — dispatcher creado thread-safe via helper.
            _HixEnsureRouteDisp()

            // Parse method@class.prg notation (e.g. "controllers/index@customer.prg")
            cFileName := hb_FNameNameExt( bAction )
            nAt       := At( "@", cFileName )
            hClass    := NIL
            cFileSpec := bAction

            IF nAt > 0

               cDir             := hb_FNameDir( bAction )
               hClass           := { => }
               hClass[ "method" ] := Lower( Left( cFileName, nAt - 1 ) )
               hClass[ "class" ]  := hb_FNameName( SubStr( cFileName, nAt + 1 ) )
               cFileSpec        := cDir + SubStr( cFileName, nAt + 1 )
               cExt             := Lower( hb_FNameExt( cFileSpec ) )

            ENDIF

            cPhysical := s_oRouteDisp:cRoot + hb_ps() + hb_DirSepToOS( cFileSpec )

            IF ! hb_FileExists( cPhysical )

               lw( "Route action file not found: '" + cPhysical + "' in route '" + cRouteName + "'" )
               HIX_Throw( HIX_NewError( ;
                  "File not found in route '" + cRouteName + "'", ;
                  "Router", 500, "EvalAction" ) )

            ENDIF

            DO CASE

               CASE cExt == ".view"

                  cPath := hb_DirSepToOS( bAction )

               IF Left( cPath, 1 ) != '/' .AND. Left( cPath, 1 ) != '\'

                  cPath := hb_ps() + cPath

                  ENDIF

                  USendHtml( s_oRouteDisp:ExecuteView( cPath ) )     // Cura !!! cPath !

               CASE cExt == ".html" .OR. cExt == ".htm"
                  USendHtml( s_oRouteDisp:ExecuteHtml( cPhysical ) )
               CASE cExt == ".prg"
                  xResult := s_oRouteDisp:ExecutePrg( cPhysical, oReq, hClass, nTimeoutMs )

               IF ! oReq:lResponded .AND. ! Empty( xResult )

                  USendHtml( xResult )

                  ENDIF

               CASE cExt == ".hrb"
                  xResult := s_oRouteDisp:ExecuteHrb( cPhysical, nTimeoutMs, oReq )

               IF ! oReq:lResponded .AND. ! Empty( xResult )

                  USendHtml( xResult )

                  ENDIF

               OTHERWISE
                  s_oRouteDisp:ExecuteFile( cPhysical )

            ENDCASE

         ELSE
            // Sin extensión: si contiene separador de path es una ruta inválida

            IF "/" $ bAction .OR. "\" $ bAction

               lw( "Invalid route action (missing extension): '" + bAction + "' in route '" + cRouteName + "'" )
               HIX_Throw( HIX_NewError( ;
                  "Invalid route action '" + bAction + "' (missing extension) in route '" + cRouteName + "'", ;
                  "Router", 500, "EvalAction" ) )
            ELSE
               // [A1.01] Whitelist estricta — sin macro-eval. La acción debe
               // haberse registrado con HIX_RouteRegisterAction() antes.
               bFunc := HIX_RouteGetAction( bAction )
               IF bFunc == NIL
                  lw( "Router: unregistered action '" + bAction + "' in route '" + cRouteName + ;
                      "' — rechazado (llama a HIX_RouteRegisterAction() primero)" )
                  HIX_Throw( HIX_NewError( ;
                     "Unregistered action '" + bAction + "' in route '" + cRouteName + "'", ;
                     "Router", 500, "EvalAction" ) )
               ENDIF
               Eval( bFunc, oReq )

            ENDIF

         ENDIF

      ENDIF

      FINALLY
      // Cierra areas DBF incluso si la ejecucion aborto por excepcion.
      HIX_CloseDbfAreas()
      // Devuelve al pool cualquier conexion WDO_Get() que el handler
      // olvido cerrar (o perdio por excepcion). Fast-path ~1ns cuando
      // no hay pools registrados.
      WDO_ReleaseAllThread()

   END

   IF oReq:lStreaming

      IF ! Empty( oReq:cEchoBuffer )

         oReq:RespondChunk( oReq:cEchoBuffer )

      ENDIF

      oReq:RespondEnd()
      HIX_EchoClear()
   ELSEIF ! oReq:lResponded .AND. ! Empty( oReq:cEchoBuffer )
      oReq:Respond( oReq:cEchoBuffer, oReq:nResponseStatus, oReq:cResponseMime )
      HIX_EchoClear()

   ENDIF

RETURN NIL

// ============================================================
// Handlers internos de rutas del sistema
// ============================================================

STATIC FUNCTION _HixSysBenchStart( oReq )

   l( "=== BENCH START ===" )
   HIX_MetricsReset()
   oReq:Respond( { "bench" => "start" } )

RETURN NIL

STATIC FUNCTION _HixSysStop( oReq )

   oReq:lKeepAlive := .F.
   oReq:Respond( { "status" => "stopping" } )
   HIX_ServerRequestStop()

RETURN NIL

STATIC FUNCTION _HixSysTrace( oReq )

   LOCAL cMod, lOn, hState

   cMod := oReq:QueryParam( "mod" )

   IF ! Empty( cMod )

      // [E17] cMod llega del query string; limitar longitud + rechazar
      // null/control chars evita log-forging y claves raras en el hash.
      IF ! HIX_TraceModuleSafe( cMod )
         oReq:Respond( { "ok" => .F., "error" => "invalid module name" }, 400 )
         RETURN NIL
      ENDIF

      lOn := oReq:QueryParam( "on", "1" ) == "1"

      IF cMod == "all"

         HIX_TraceAll( lOn )
      ELSE
         HIX_TraceSet( cMod, lOn )

      ENDIF

   ENDIF

   hState := HIX_TraceGetAll()

   // [E17] antes el JSON se construia a mano concatenando — un modulo con
   // '"' o '\' en el nombre rompia el JSON. hb_jsonEncode escapa bien.
   oReq:Respond( hb_jsonEncode( hState ), 200, "json" )

RETURN NIL

// [E17] HIX_TraceModuleSafe — valida el query param `mod` del endpoint
// /hix-trace. Admite identificadores razonables; rechaza null bytes,
// control chars y strings > 64 bytes. Permite cualquier UTF-8 "printable"
// para no romper el caso de uso de modulos de usuario documentado.
FUNCTION HIX_TraceModuleSafe( cModule )

   IF ValType( cModule ) != "C"
      RETURN .F.
   ENDIF
   IF Empty( cModule ) .OR. Len( cModule ) > 64
      RETURN .F.
   ENDIF
   IF Chr( 0 ) $ cModule
      RETURN .F.
   ENDIF
   IF hb_regexHas( "[" + Chr( 1 ) + "-" + Chr( 31 ) + "]", cModule )
      RETURN .F.
   ENDIF

RETURN .T.

STATIC FUNCTION _HixSysServeFile( oReq, cRelPath, cMime )

   LOCAL cBody := hb_MemoRead( hb_DirBase() + cRelPath )

   IF Empty( cBody )

      oReq:Respond( { "error" => _( 'ERR_FILE_NOT_FOUND' ) }, 404 )
   ELSE
      oReq:Respond( cBody, cMime )

   ENDIF

RETURN NIL

STATIC FUNCTION _HixSysCacheClear( oReq )

   LOCAL cRoot, nDeleted

   cRoot    := hb_DirBase() + ".cached" + hb_ps() + "views"
   nDeleted := _HixCacheDeleteDir( cRoot )
   l( "Cache clear: " + hb_NToS( nDeleted ) + " ficheros eliminados" )
   oReq:Respond( { "status" => "ok", "deleted" => nDeleted, "path" => cRoot } )

RETURN NIL

STATIC FUNCTION _HixCacheDeleteDir( cDir )

   LOCAL aItems, aItem, nCount := 0, cFull, cExt, cName

   aItems := hb_vfDirectory( cDir + hb_ps() + "*", "D" )

   FOR EACH aItem IN aItems

      cName := aItem[ 1 ]   // F_NAME
      cFull := cDir + hb_ps() + cName

      IF "D" $ aItem[ 5 ]   // F_ATTR

         IF cName != "." .AND. cName != ".."

            nCount += _HixCacheDeleteDir( cFull )

         ENDIF

      ELSE
         cExt := Lower( hb_FNameExt( cName ) )

         IF cExt == ".hrb" .OR. ( cExt == ".prg" .AND. Left( cName, 2 ) == "__" )

            HIX_SafeErase( cFull )
            nCount++

         ENDIF

      ENDIF

   NEXT

RETURN nCount

// ============================================================
// /hix-ping — health endpoint with baked-in CORS wildcard so
// browser tools (load testers, dashboards) hosted on any origin
// can reach it without extra middleware config. Also answers the
// OPTIONS preflight so custom-header requests work.
// ============================================================

STATIC FUNCTION _HixRoutePing( oReq )

   // [E20] CORS opt-in. Si el admin NO declara origen (default ""),
   // no emitimos headers CORS — same-origin only. Antes era "*" hardcoded,
   // un wildcard que daba a cualquier origen acceso al endpoint.
   LOCAL hHeaders := { => }

   IF ! Empty( s_cPingOrigin )
      hHeaders[ "Access-Control-Allow-Origin"  ] := s_cPingOrigin
      hHeaders[ "Access-Control-Allow-Methods" ] := "GET,OPTIONS"
      hHeaders[ "Access-Control-Allow-Headers" ] := "Content-Type,Accept,Authorization"
   ENDIF

   IF oReq:cMethod == "OPTIONS"
      oReq:Respond( "", 204, NIL, hHeaders )
   ELSE
      oReq:Respond( ;
         { "status" => "ok", "server" => "HIX/" + HIX_Version(), "now" => hb_TToS( hb_DateTime() ) }, ;
         200, NIL, hHeaders )
   ENDIF

RETURN NIL

// ============================================================
// [E20] HIX_PingAllowOriginSet / Get — configura el CORS Origin
// del endpoint /hix-ping. Default "" = sin CORS (same-origin only).
// Setear a un origen concreto ("https://ops.example.com") o a "*"
// (opt-in explicito) para habilitar acceso cross-origin.
// ============================================================
FUNCTION HIX_PingAllowOriginSet( cOrigin )

   IF cOrigin == NIL ; cOrigin := "" ; ENDIF
   IF ValType( cOrigin ) != "C" ; RETURN .F. ; ENDIF

   s_cPingOrigin := cOrigin

RETURN .T.

FUNCTION HIX_PingAllowOriginGet()
RETURN s_cPingOrigin

// ============================================================
// Dispatchers GET/POST para rutas de auth admin
// ============================================================

STATIC FUNCTION _HixRouteLogin( oReq )

   IF oReq:cMethod == "POST"

      HIX_AdminLoginPost( oReq )
   ELSE
      HIX_AdminLoginGet( oReq )

   ENDIF

RETURN NIL

STATIC FUNCTION _HixRouteSetup( oReq )

   IF oReq:cMethod == "POST"

      HIX_AdminSetupPost( oReq )
   ELSE
      HIX_AdminSetupGet( oReq )

   ENDIF

RETURN NIL

// ============================================================
// _HixSysIndex — GET /hix-index
// Página admin con listado de todas las rutas registradas.
// ============================================================
STATIC FUNCTION _HixSysIndex( oReq )

   LOCAL aRoutes := HIX_RouteList()
   LOCAL hRoute, cRows := "", cMethods, cPattern, cName, lHasGet, cBadge, cAction
   LOCAL cEol := Chr( 10 )

   FOR EACH hRoute IN aRoutes

      cName    := hRoute[ "name" ]
      cPattern := hRoute[ "pattern" ]
      cMethods := hRoute[ "method" ]
      // Quitar OPTIONS (siempre auto-añadido, no interesa mostrarlo)
      cMethods := StrTran( cMethods, ",OPTIONS", "" )
      cMethods := StrTran( cMethods, "OPTIONS,", "" )
      cMethods := StrTran( cMethods, "OPTIONS",  "" )

      lHasGet  := "GET" $ Upper( cMethods )
      cBadge   := _HixMethodBadges( cMethods )
      cAction  := iif( lHasGet, "<a href='" + UHtmlEncode( cPattern ) + "' target='_blank' class='btn'>Open</a>", "<span class='na'>—</span>" )

      cRows += "<tr>" + ;
         "<td class='name'>" + UHtmlEncode( cName ) + "</td>" + ;
         "<td>" + cBadge + "</td>" + ;
         "<td class='pat'>" + UHtmlEncode( cPattern ) + "</td>" + ;
         "<td>" + cAction + "</td>" + ;
         "</tr>" + cEol

   NEXT

   oReq:Respond( _HixIndexPage( cRows, Len( aRoutes ) ), 200, "html" )

RETURN NIL

STATIC FUNCTION _HixMethodBadges( cMethods )

   LOCAL aMethods := hb_ATokens( cMethods, "," ), cM, cOut := ""
   LOCAL hColors := { "GET" => "#38a169", "POST" => "#3182ce", "PUT" => "#d69e2e", ;
      "DELETE" => "#e53e3e", "PATCH" => "#805ad5" }
   LOCAL cColor

   FOR EACH cM IN aMethods

      cM := AllTrim( cM )

      IF Empty( cM ) ; LOOP ; ENDIF

      cColor := iif( hb_HHasKey( hColors, Upper( cM ) ), hColors[ Upper( cM ) ], "#718096" )
      cOut += "<span class='badge' style='background:" + cColor + "'>" + UHtmlEncode( cM ) + "</span>"

   NEXT

RETURN cOut

// ============================================================
// Handlers de la API de gestión de rutas
// ============================================================

// [E18] HIX_RouteActionSafe — predicate para validar el campo `action`
// recibido por `hix-routes/add`. Función pura (sin oReq ni FS) para poder
// testearla sin mocks. Admite:
//   - string vacío                 (acción asignada en runtime)
//   - identificador sin separadores (registered action, p.ej. "Ping")
//   - path relativo `foo/bar.prg`   dentro del árbol www/
//   - notación `method@class.prg`   (controller con clase)
// Rechaza:
//   - null bytes / control chars
//   - path absoluto (leading `/`, `\`, `X:`)
//   - segmentos `..` (leading, intermedio o trailing)
FUNCTION HIX_RouteActionSafe( cAction )

   LOCAL cNorm

   IF ValType( cAction ) != "C"
      RETURN .T.    // codeblock / NIL se validan en RouteAdd
   ENDIF
   IF Empty( cAction )
      RETURN .T.    // string vacío: no es path
   ENDIF
   IF Chr( 0 ) $ cAction
      RETURN .F.
   ENDIF
   IF hb_regexHas( "[" + Chr( 1 ) + "-" + Chr( 31 ) + "]", cAction )
      RETURN .F.
   ENDIF

   cNorm := StrTran( cAction, "\", "/" )

   IF Left( cNorm, 1 ) == "/"
      RETURN .F.
   ENDIF
   IF Len( cNorm ) >= 2 .AND. SubStr( cNorm, 2, 1 ) == ":"
      RETURN .F.
   ENDIF

   IF cNorm == ".." .OR. Left( cNorm, 3 ) == "../"
      RETURN .F.
   ENDIF
   IF "/../" $ cNorm
      RETURN .F.
   ENDIF
   IF Right( cNorm, 3 ) == "/.."
      RETURN .F.
   ENDIF

RETURN .T.

// POST /hix-routes/add — body JSON con definición de ruta.
// Retorna {"ok":false} si la ruta ya existe (no sobreescribe).
STATIC FUNCTION _HixSysRouteAdd( oReq )

   LOCAL hBody, cName, cPattern, cAction, cMethod, cMw, cScope, lOk

   hBody := oReq:JsonBody()

   IF ValType( hBody ) != "H"

      oReq:Respond( { "ok" => .F., "error" => "invalid JSON body" }, 400 )
      RETURN NIL

   ENDIF

   // [A4.03] HB_HCaseMatch -> lookups O(1)
   HB_HCaseMatch( hBody, .F. )

   cName    := hb_HGetDef( hBody, "name",       "" )
   cPattern := hb_HGetDef( hBody, "url",        "" )

   IF Empty( cPattern )

      cPattern := hb_HGetDef( hBody, "pattern", "" )

   ENDIF

   cAction  := hb_HGetDef( hBody, "action",     "" )
   cMethod  := hb_HGetDef( hBody, "method",     "*" )
   cMw      := hb_HGetDef( hBody, "middleware", "" )
   cScope   := hb_HGetDef( hBody, "scope",      "" )

   // Reservado: nombres hix.* son exclusivos del sistema

   IF Left( Lower( cName ), 4 ) == "hix."

      oReq:Respond( { "ok" => .F., "error" => "reserved name — hix.* is for system routes", "name" => cName }, 400 )
      RETURN NIL

   ENDIF

   // [E18] action path validator — rechaza `..`, absolutes, drive letters,
   // null/control bytes. Un admin autenticado que registre
   // `{"action":"../../etc/passwd.prg"}` conseguía path traversal porque
   // _HixEvalAction solo valida hb_FileExists sobre root + action.
   IF ! HIX_RouteActionSafe( cAction )
      oReq:Respond( { "ok" => .F., "error" => "invalid action path", "action" => cAction }, 400 )
      RETURN NIL
   ENDIF

   // lReplace=.F. (default): retorna .F. si ya existe
   lOk := HIX_RouteAdd( cName, cPattern, cAction, cMethod, cMw, cScope )

   IF lOk

      oReq:Respond( { "ok" => .T., "name" => cName } )
   ELSE
      oReq:Respond( { "ok" => .F., "error" => "duplicate or invalid route", "name" => cName }, 409 )

   ENDIF

RETURN NIL

// POST /hix-routes/delete — body JSON { "name": "route.name" }.
STATIC FUNCTION _HixSysRouteDelete( oReq )

   LOCAL hBody, cName

   hBody := oReq:JsonBody()

   IF ValType( hBody ) != "H"

      oReq:Respond( { "ok" => .F., "error" => "invalid JSON body" }, 400 )
      RETURN NIL

   ENDIF

   HB_HCaseMatch( hBody, .F. )
   cName := hb_HGetDef( hBody, "name", "" )

   IF Empty( cName )

      oReq:Respond( { "ok" => .F., "error" => "name required" }, 400 )
      RETURN NIL

   ENDIF

   HIX_RouteDelete( cName )
   oReq:Respond( { "ok" => .T., "name" => cName } )

RETURN NIL

// GET /hix-routes/reload — recarga routes/*.json sin ventana de 404.
// Patrón atomic-swap: construye el nuevo mapa de rutas fuera del lock
// (I/O + compilación de regexp), luego sustituye s_hRoutes en una sola
// operación atómica bajo lock. Las peticiones concurrentes ven siempre
// un mapa completo — nunca el estado intermedio "sin rutas de app".
// ------------------------------------------------------------
// [E7] HIX_RouteReloadParse( cRoutesDir ) — lee todos los *.json de
// cRoutesDir y devuelve { "routes" => hNew, "errors" => aErr,
// "loaded" => N }. Pura: no muta s_hRoutes. hNew solo contiene las
// rutas de aplicacion (sin "hix." de sistema). Si algun fichero JSON
// es invalido o no es un array, se registra en aErrors y NO se
// incluye su contenido. El caller decide si hace swap.
// Expuesta para test regression.
// ------------------------------------------------------------
FUNCTION HIX_RouteReloadParse( cRoutesDir )

   LOCAL hNewRoutes := { => }
   LOCAL aErrors    := {}
   LOCAL nLoaded    := 0
   LOCAL aFiles, aFile, cFile, cJson, xData, hRoute, aVarNames
   LOCAL cName, cPattern, cMethod, cAction, cMw, cScope, lStream
   LOCAL cRegexp, pCompiled, nScore, nConsumed

   IF ! hb_vfDirExists( cRoutesDir )
      RETURN { "routes" => hNewRoutes, "errors" => aErrors, "loaded" => 0 }
   ENDIF

   aFiles := hb_vfDirectory( cRoutesDir + hb_ps() + "*.json" )

   FOR EACH aFile IN aFiles

      cFile := cRoutesDir + hb_ps() + aFile[ 1 ]
      cJson := hb_MemoRead( cFile )

      IF Empty( cJson ) ; LOOP ; ENDIF

      // [E7] JSON roto -> error explicito, no fallar silencioso.
      xData     := NIL
      nConsumed := hb_jsonDecode( cJson, @xData )
      IF nConsumed == 0
         AAdd( aErrors, { "file" => aFile[ 1 ], "reason" => "invalid JSON" } )
         LOOP
      ENDIF
      IF ValType( xData ) != "A"
         AAdd( aErrors, { "file" => aFile[ 1 ], "reason" => "root is not an array" } )
         LOOP
      ENDIF

      FOR EACH hRoute IN xData

         IF ValType( hRoute ) != "H" ; LOOP ; ENDIF
         HB_HCaseMatch( hRoute, .F. )

         cName    := hb_HGetDef( hRoute, "name",       "" )
         cPattern := hb_HGetDef( hRoute, "url",        "" )
         IF Empty( cPattern )
            cPattern := hb_HGetDef( hRoute, "pattern", "" )
         ENDIF
         cAction  := hb_HGetDef( hRoute, "action",     "" )
         cMethod  := Upper( hb_HGetDef( hRoute, "method",     "*" ) )
         cMw      := hb_HGetDef( hRoute, "middleware", "" )
         cScope   := hb_HGetDef( hRoute, "scope",      "" )
         lStream  := hb_HGetDef( hRoute, "stream",     .F. )

         IF Empty( cName ) .OR. Empty( cPattern ) ; LOOP ; ENDIF
         IF Left( Lower( cName ), 4 ) == "hix."   ; LOOP ; ENDIF

         IF cMethod == "*"
            cMethod := "GET,POST,PUT,DELETE,OPTIONS"
         ELSEIF ! "OPTIONS" $ cMethod
            cMethod += ",OPTIONS"
         ENDIF

         IF Left( cPattern, 1 ) != "/" ; cPattern := "/" + cPattern ; ENDIF

         cRegexp   := _HixPatternToRegexp( cPattern, @aVarNames )
         pCompiled := hb_regexComp( "^" + cRegexp + "$" )
         IF pCompiled == NIL ; LOOP ; ENDIF

         nScore := _HixRouteScore( cPattern )

         hNewRoutes[ cName ] := { ;
            "pattern"    => cPattern,  ;
            "regexp"     => pCompiled, ;
            "action"     => cAction,   ;
            "method"     => cMethod,   ;
            "middleware" => cMw,       ;
            "scope"      => cScope,    ;
            "cargo"      => NIL,       ;
            "stream"     => lStream,   ;
            "varnames"   => aVarNames, ;
            "score"      => nScore     ;
            }

         nLoaded++

      NEXT

   NEXT

RETURN { "routes" => hNewRoutes, "errors" => aErrors, "loaded" => nLoaded }


STATIC FUNCTION _HixSysRouteReload( oReq )

   LOCAL nLoaded := 0, nDeleted := 0
   LOCAL cName, hNewRoutes, hParsed
   LOCAL cRoutesDir
   LOCAL aErrors := {}

   // --- Fase 1: construir nuevo mapa de rutas (sin lock, puede hacer I/O) ---

   // Copiar rutas de sistema (hix.*) bajo lock breve
   hNewRoutes := { => }
   hb_mutexLock( s_mtxRoutes )
   FOR EACH cName IN hb_HKeys( s_hRoutes )
      IF Left( cName, 4 ) == "hix."
         hNewRoutes[ cName ] := s_hRoutes[ cName ]
      ELSE
         nDeleted++
      ENDIF
   NEXT
   hb_mutexUnlock( s_mtxRoutes )

   // Cargar rutas de aplicacion desde JSON (sin lock) via helper puro.
   cRoutesDir := UConfig( "paths", "root", "www" ) + hb_ps() + "routes"
   hParsed    := HIX_RouteReloadParse( cRoutesDir )
   aErrors    := hParsed[ "errors" ]
   nLoaded    := hParsed[ "loaded" ]

   FOR EACH cName IN hb_HKeys( hParsed[ "routes" ] )
      hNewRoutes[ cName ] := hParsed[ "routes" ][ cName ]
   NEXT

   // [E7] si cualquier JSON fallo, abortar SIN swap — el estado previo
   // de las rutas se mantiene intacto. Devolvemos 400 con detalle para
   // que el operador sepa que fichero esta roto.
   IF Len( aErrors ) > 0

      lw( "ROUTES_RELOAD_ABORT: " + hb_NToS( Len( aErrors ) ) + " invalid files" )
      oReq:Respond( { ;
         "ok"     => .F.,           ;
         "error"  => "invalid route files", ;
         "errors" => aErrors        ;
         }, 400 )
      RETURN NIL

   ENDIF

   // --- Fase 2: swap atómico bajo lock (sin I/O, operación rápida) ---
   hb_mutexLock( s_mtxRoutes )
   s_hRoutes     := hNewRoutes
   s_aRouteOrder := {}
   FOR EACH cName IN hb_HKeys( s_hRoutes )
      _HixOrderInsert( cName, s_hRoutes[ cName ][ "score" ] )
   NEXT
   hb_mutexUnlock( s_mtxRoutes )

   oReq:Respond( { ;
      "ok"            => .T.,     ;
      "total_deleted" => nDeleted, ;
      "total_loaded"  => nLoaded   ;
      } )

RETURN NIL

// GET /hix-routes/list    — solo rutas de aplicación (sin prefijo sys.)
// GET /hix-routes/listall — todas las rutas incluidas las de sistema
STATIC FUNCTION _HixSysRouteList( oReq, lAll )

   LOCAL cHtml := '', cLine, aNames, cName, hRoute
   LOCAL cAction, cMethod, cMw, cTitle
   LOCAL cEol := Chr( 10 )
   LOCAL hSnapshot

   hb_default( @lAll, .F. )

   hb_mutexLock( s_mtxRoutes )
   hSnapshot := hb_HClone( s_hRoutes )
   hb_mutexUnlock( s_mtxRoutes )

   aNames := {}

   FOR EACH cName IN hb_HKeys( hSnapshot )

      IF lAll .OR. !( Left( cName, 4 ) == "hix." )

         AAdd( aNames, cName )

      ENDIF

   NEXT

   ASort( aNames )

   cTitle := iif( lAll, "HIX Routes — All", "HIX Routes — Application" )

   cLine := PadR( "NAME", 32 ) + PadR( "METHOD", 12 ) + PadR( "PATTERN", 36 ) + PadR( "MIDDLEWARE", 20 ) + "ACTION" + cEol
   cLine += Replicate( "-", 120 ) + cEol

   FOR EACH cName IN aNames

      hRoute  := hSnapshot[ cName ]
      cMethod := hb_HGetDef( hRoute, "method",     "*"  )
      cAction := hb_HGetDef( hRoute, "action",     ""   )
      cMw     := hb_HGetDef( hRoute, "middleware", ""   )

      IF ValType( cAction ) != "C" ; cAction := "{codeblock}" ; ENDIF

      cLine += PadR( cName,              32 ) + ;
         PadR( cMethod,            12 ) + ;
         PadR( hRoute[ "pattern" ],  36 ) + ;
         PadR( cMw,               20 ) + ;
         cAction + cEol

   NEXT

   BLOCK TO cHtml RAW PARAMS cTitle, cLine, aNames 
<!DOCTYPE html>
<html>
<head>
   <meta charset='utf-8'>
   <title><$ cTitle $></title>
   <style>
      body { 
         font-family:system-ui,sans-serif;
         background:#f0f4f8;
         padding:2rem 
      }
      h1 { 
         font-size:1.3rem;
         color:#2d3748;
         margin-bottom:1rem
      }
      pre {
         background:#fff;
         border-radius:8px;
         padding:1.5rem;
         font-size:.82rem;
         box-shadow:0 2px 12px rgba(0,0,0,.08);
         overflow-x:auto;
         white-space:pre
      }
   </style>
</head>
<body>
   <h1><$ cTitle + " (" + hb_NToS( Len( aNames ) ) + ")"$></h1>
   <pre><$ cLine $></pre>
   </body></html>
   ENDTEXT 
   
/*   
   cHtml := "<!DOCTYPE html><html><head><meta charset='utf-8'>" + cEol + ;
      "<title>" + cTitle + "</title>" + cEol + ;
      "<style>body{font-family:system-ui,sans-serif;background:#f0f4f8;padding:2rem}" + cEol + ;
      "h1{font-size:1.3rem;color:#2d3748;margin-bottom:1rem}" + cEol + ;
      "pre{background:#fff;border-radius:8px;padding:1.5rem;font-size:.82rem;" + cEol + ;
      "box-shadow:0 2px 12px rgba(0,0,0,.08);overflow-x:auto;white-space:pre}</style></head>" + cEol + ;
      "<body><h1>" + cTitle + " (" + hb_NToS( Len( aNames ) ) + ")</h1>" + cEol + ;
      "<pre>" + cLine + "</pre>" + cEol + ;
      "</body></html>"
*/

   oReq:Respond( cHtml, 200, "html" )

RETURN NIL

STATIC FUNCTION _HixIndexPage( cRows, nTotal )

   LOCAL cEol := Chr( 10 )
   LOCAL cHtml := ''
   
   BLOCK TO cHtml RAW PARAMS cRows, nTotal 
<!DOCTYPE html>
<html>
<head>
   <meta charset='utf-8'>
   <title>HIX Routes</title>
   <style>
      * { margin:0;padding:0;box-sizing:border-box}
      body { font-family:system-ui,sans-serif;background:#f0f4f8;padding:2rem}
      h1 { font-size:1.4rem;font-weight:700;color:#2d3748;margin-bottom:.25rem}
      .sub { font-size:.85rem;color:#a0aec0;margin-bottom:1.5rem}
      .logo { font-size:1.6rem;font-weight:700;color:#667eea;margin-bottom:.1rem}
      table { 
         width:100%;border-collapse:collapse;
         background:#fff;
         border-radius:8px;
         box-shadow:0 2px 12px rgba(0,0,0,.08);
         overflow:hidden
      }
      thead { background:#667eea;color:#fff}
      th { 
         padding:.65rem 1rem;
         text-align:left;
         font-size:.8rem;
         font-weight:600;
         letter-spacing:.05em;
         text-transform:uppercase
      }
      td { padding:.6rem 1rem;font-size:.875rem;border-bottom:1px solid #e2e8f0;vertical-align:middle}
      tr:last-child td { border-bottom:none }
      tr:hover td { background:#f7fafc }
      td.name { font-family:monospace;font-size:.8rem;color:#4a5568}
      td.pat { font-family:monospace;font-weight:600;color:#2d3748 }
      .badge { 
         display:inline-block;
         padding:.15rem .45rem;
         border-radius:3px;color:#fff;
         font-size:.7rem;
         font-weight:700;
         margin-right:.2rem
      }
      .btn { 
         display:inline-block;
         padding:.3rem .75rem;
         background:#667eea;
         color:#fff;
         border-radius:4px;
         text-decoration:none;
         font-size:.8rem;
         font-weight:600
      }
      .btn:hover { background:#5a67d8 }
      .na { color:#cbd5e0 }
      .topbar { display:flex;align-items:center;justify-content:space-between;margin-bottom:1.5rem}
      .topbar a { font-size:.85rem;color:#667eea;text-decoration:none}
      .topbar a:hover { text-decoration:underline }
   </style>
   </head>
   <body>
      <div class='topbar'>
         <div>
            <div class='logo'>HIX</div>
            <div class='sub'>Routes Panel — <$ hb_NToS( nTotal ) $>register</div>
         </div>
         <div><a href='/hix-status'>Status</a> &nbsp; <a href='/hix-logout'>Logout</a></div>
      </div>
      <table>
         <thead>
            <tr>
               <th>Name</th><th>Method</th><th>Pattern</th><th>Action</th>
            </tr>
         </thead>
         <tbody>
            <$ cRows $>
         </tbody>
      </table>
   </body>
</html>    
   ENDTEXT 
   
RETURN cHtml 
   
/*
RETURN "<!DOCTYPE html><html><head><meta charset='utf-8'>" + cEol + ;
      "<title>HIX — Rutas</title>" + cEol + ;
      "<style>" + cEol + ;
      "*{margin:0;padding:0;box-sizing:border-box}" + cEol + ;
      "body{font-family:system-ui,sans-serif;background:#f0f4f8;padding:2rem}" + cEol + ;
      "h1{font-size:1.4rem;font-weight:700;color:#2d3748;margin-bottom:.25rem}" + cEol + ;
      ".sub{font-size:.85rem;color:#a0aec0;margin-bottom:1.5rem}" + cEol + ;
      ".logo{font-size:1.6rem;font-weight:700;color:#667eea;margin-bottom:.1rem}" + cEol + ;
      "table{width:100%;border-collapse:collapse;background:#fff;border-radius:8px;" + cEol + ;
      "  box-shadow:0 2px 12px rgba(0,0,0,.08);overflow:hidden}" + cEol + ;
      "thead{background:#667eea;color:#fff}" + cEol + ;
      "th{padding:.65rem 1rem;text-align:left;font-size:.8rem;font-weight:600;letter-spacing:.05em;text-transform:uppercase}" + cEol + ;
      "td{padding:.6rem 1rem;font-size:.875rem;border-bottom:1px solid #e2e8f0;vertical-align:middle}" + cEol + ;
      "tr:last-child td{border-bottom:none}" + cEol + ;
      "tr:hover td{background:#f7fafc}" + cEol + ;
      "td.name{font-family:monospace;font-size:.8rem;color:#4a5568}" + cEol + ;
      "td.pat{font-family:monospace;font-weight:600;color:#2d3748}" + cEol + ;
      ".badge{display:inline-block;padding:.15rem .45rem;border-radius:3px;color:#fff;" + cEol + ;
      "  font-size:.7rem;font-weight:700;margin-right:.2rem}" + cEol + ;
      ".btn{display:inline-block;padding:.3rem .75rem;background:#667eea;color:#fff;" + cEol + ;
      "  border-radius:4px;text-decoration:none;font-size:.8rem;font-weight:600}" + cEol + ;
      ".btn:hover{background:#5a67d8}" + cEol + ;
      ".na{color:#cbd5e0}" + cEol + ;
      ".topbar{display:flex;align-items:center;justify-content:space-between;margin-bottom:1.5rem}" + cEol + ;
      ".topbar a{font-size:.85rem;color:#667eea;text-decoration:none}" + cEol + ;
      ".topbar a:hover{text-decoration:underline}" + cEol + ;
      "</style></head><body>" + cEol + ;
      "<div class='topbar'>" + cEol + ;
      "  <div><div class='logo'>HIX</div><div class='sub'>Panel de rutas — " + hb_NToS( nTotal ) + " rutas registradas</div></div>" + cEol + ;
      "  <div><a href='/hix-status'>Estado</a> &nbsp; <a href='/hix-logout'>Salir</a></div>" + cEol + ;
      "</div>" + cEol + ;
      "<table><thead><tr>" + cEol + ;
      "  <th>Nombre</th><th>Método</th><th>Patrón</th><th>Acción</th>" + cEol + ;
      "</tr></thead><tbody>" + cEol + ;
      cRows + ;
      "</tbody></table></body></html>"
*/
// ============================================================
// Route specificity helpers
// ============================================================

// Score: literal segment = 10, :param segment = 1.
// Higher score = more specific = matched first.
STATIC FUNCTION _HixRouteScore( cPattern )

   LOCAL aSegs, cSeg, nScore := 0

   aSegs := hb_ATokens( cPattern, "/" )

   FOR EACH cSeg IN aSegs

      IF ! Empty( cSeg )

         nScore += iif( Left( cSeg, 1 ) == ":", 1, 10 )

      ENDIF

   NEXT

RETURN nScore

// Insert cName into s_aRouteOrder at the position that keeps scores descending.
// Called inside mutex lock.
STATIC FUNCTION _HixOrderInsert( cName, nScore )

   LOCAL i, hR

   FOR i := 1 TO Len( s_aRouteOrder )

      hR := hb_HGetDef( s_hRoutes, s_aRouteOrder[ i ], NIL )

      IF hR == NIL ; LOOP ; ENDIF

      IF hR[ "score" ] < nScore

         hb_AIns( s_aRouteOrder, i, cName, .T. )
         RETURN NIL

      ENDIF

   NEXT

   AAdd( s_aRouteOrder, cName )

RETURN NIL

// Remove cName from s_aRouteOrder. Called inside mutex lock.
STATIC FUNCTION _HixOrderRemove( cName )

   LOCAL i := AScan( s_aRouteOrder, cName )

   IF i > 0

      hb_ADel( s_aRouteOrder, i )
      ASize( s_aRouteOrder, Len( s_aRouteOrder ) - 1 )

   ENDIF

RETURN NIL
