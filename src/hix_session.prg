/*-----------------------------------------------------------
  File ......: hix_session.prg
  Author.....: Carles Aubia Floresvi (Charly 9000)
  Created....: 2026-04-26
  Description: HTTP session store — memory (volatile) and file (persistent)
               backends.
  License....: This Source Code Form is subject to the terms of the
               Mozilla Public License, v. 2.0. (https://mozilla.org/MPL/2.0/).
               Copyright (c) 2026 Carles Aubia Floresví - HIX Server Project
 -----------------------------------------------------------*/

#DEFINE HIX_LOG_MODULE HIX_MOD_ROUTER
#INCLUDE "hix_logger.ch"
#INCLUDE "hix_const.ch"

STATIC s_hStore    := NIL
STATIC s_mtxStore  := NIL
STATIC s_cName     := "HIXSID"
STATIC s_nTtl      := 3600
// [A7] Vida máxima absoluta. Inactividad renueva s_nTtl, pero una entrada
// nunca puede sobrevivir más allá de s_nMaxLife desde su creación. 86400s
// = 24h, valor sensato por defecto cuando session.max_lifetime no está
// configurado o es 0.
STATIC s_nMaxLife  := 86400
STATIC s_nGcEvery  := 500
STATIC s_nGcCount  := 0
// Modo fichero
STATIC s_nSidCounter := 0
STATIC s_mtxSidCtr   := NIL
STATIC s_cStorage  := "memory"
STATIC s_cRoute    := ""       // Route suffix for Apache LB stickysession (e.g. "i1")
STATIC s_cPath     := "sessions"
STATIC s_cPrefix   := "sess_"
// [A12] Cifrado por defecto ON — ver DEFAULT_SESSION_CRYPT.
STATIC s_lCrypt    := .T.
STATIC s_cSeed     := ""
STATIC s_nGcDays   := 3
STATIC s_lConfigApplied := .F.
// [A12] GC periódico por reloj — independiente de s_nGcEvery. 0 = deshabilitado.
STATIC s_nGcIntervalS := 300
STATIC s_hGcThread    := NIL
STATIC s_lGcStopFlag  := .F.

// [B1.S2] Pool fijo de mutexes para serializar Read/Modify/Write por SID en
// modo fichero. [A13] Tamaño 256 — buckets = SIDs distintos pueden compartir
// bucket, pero la colisión solo serializa (no corrompe). Con 256 vs 64, la
// probabilidad de colisión cae ~4×, coste ~8 KB adicionales en INIT.
#define _HIX_SESSION_MTX_POOL 256
STATIC s_aFileMtx := NIL

// INIT PROCEDURE — inicializa mutexes antes de cualquier worker (B1.S4/S2).
INIT PROCEDURE _HixSessionGlobalInit()
   LOCAL i
   s_mtxStore  := hb_mutexCreate()
   s_mtxSidCtr := hb_mutexCreate()
   s_aFileMtx  := Array( _HIX_SESSION_MTX_POOL )
   FOR i := 1 TO _HIX_SESSION_MTX_POOL
      s_aFileMtx[ i ] := hb_mutexCreate()
   NEXT
RETURN

// [B1.S2] Bucket-mutex por SID — hash simple (multiplicativo) sobre los
// primeros bytes del SID, módulo el tamaño del pool.
STATIC FUNCTION _HixSessionFileBucketMtx( cSid )
   LOCAL nSum := 0
   LOCAL i
   LOCAL nLen := Min( 8, Len( cSid ) )
   FOR i := 1 TO nLen
      nSum := ( nSum * 31 + Asc( SubStr( cSid, i, 1 ) ) ) % 65536
   NEXT
RETURN s_aFileMtx[ ( nSum % _HIX_SESSION_MTX_POOL ) + 1 ]

// ============================================================
// HIX_MwSessionSetup — configura el módulo de sesiones.
// Llamar una sola vez antes de THixServer:Start().
// nTtl en segundos; nTtl=0 admite "sin caducidad" (cookie de sesión).
// ============================================================
FUNCTION HIX_MwSessionSetup( cName, nTtl, nGcEvery, cStorage, cPath, cPrefix, lCrypt, cSeed, nGcDays, nMaxLife, nGcIntervalS )

   IF ValType( cName     ) == "C" .AND. ! Empty( cName     ) ; s_cName     := cName     ; ENDIF

   IF ValType( nTtl      ) == "N" .AND. nTtl     >= 0        ; s_nTtl      := nTtl      ; ENDIF

   // [A7] max_lifetime en segundos. Si se pasa 0 o no se pasa, mantiene
   // el default (24h). Nunca se desactiva — una sesión siempre caduca.
   IF ValType( nMaxLife  ) == "N" .AND. nMaxLife  > 0        ; s_nMaxLife  := nMaxLife  ; ENDIF

   IF ValType( nGcEvery  ) == "N" .AND. nGcEvery  > 0        ; s_nGcEvery  := nGcEvery  ; ENDIF

   IF ValType( cStorage  ) == "C" .AND. ! Empty( cStorage  ) ; s_cStorage  := Lower( cStorage ) ; ENDIF

   IF ValType( cPath     ) == "C" .AND. ! Empty( cPath     )
      s_cPath := cPath
      // Session storage may live outside HIX_AppRoot() (e.g. hb_DirTemp()).
      // Register it so HIX_SafeErase accepts our own session files.
      HIX_SafeRegisterDir( cPath )
   ENDIF

   IF ValType( cPrefix   ) == "C"                            ; s_cPrefix   := cPrefix   ; ENDIF

   IF ValType( lCrypt    ) == "L"                            ; s_lCrypt    := lCrypt    ; ENDIF

   // Precedencia: cSeed pasado por parametro > HIX_Keys("session") > (ninguno).
   IF ValType( cSeed     ) == "C" .AND. ! Empty( cSeed     ) ; s_cSeed := cSeed ; ENDIF

   // [§3 A1.15/16] Sin fallback hardcodeado — clave conocida == clave rota.
   IF Empty( s_cSeed ) ; s_cSeed := HIX_KeyGet( "session", "" ) ; ENDIF

   // [A4] En arranques fuera de hixstyle (apps que llaman Setup directo sin
   // haber poblado HIX_Keys) el módulo arrancaría con clave vacía → SID y
   // firma de fichero firman con "". Generamos una clave fuerte on-the-fly
   // y la publicamos en HIX_Keys para que otros motores que la lean vean la
   // misma. NO persiste al reiniciar: en producción debe venir de
   // HIX_KeySet() o config.json > keys.session.
   IF Empty( s_cSeed )
      s_cSeed := _HixSessionAutoKey()
      HIX_KeySet( "session", s_cSeed )
      lw( "HIX_MwSessionSetup: keys.session vacío — clave de sesión generada " + ;
          "en memoria (no persiste). Configurar keys.session para producción." )
   ENDIF

   IF ValType( nGcDays   ) == "N" .AND. nGcDays   > 0        ; s_nGcDays   := nGcDays   ; ENDIF

   // [A12] Intervalo del GC periódico en segundos. 0 = deshabilitado,
   // la limpieza solo ocurre por contador de guardados (s_nGcEvery).
   IF ValType( nGcIntervalS ) == "N" .AND. nGcIntervalS >= 0 ; s_nGcIntervalS := nGcIntervalS ; ENDIF

   // [A12] Guard-rail: seed vacío con crypt=.T. significaría escribir
   // con llave trivial. Tras A11 esto nunca debería ocurrir, pero una
   // regresión silenciosa sería peor que un log explícito.
   IF s_lCrypt .AND. Empty( s_cSeed )
      lw( "HIX_MwSessionSetup: seed vacío con crypt=.T. — deshabilitando cifrado defensivamente." )
      s_lCrypt := .F.
   ENDIF

   s_lConfigApplied := .T.
   _HixSessionInitStore()

   // [A12] Arranca el hilo GC periódico una sola vez por proceso.
   IF s_cStorage == "file" .AND. s_nGcIntervalS > 0 .AND. s_hGcThread == NIL
      s_lGcStopFlag := .F.
      s_hGcThread   := hb_threadStart( @_HixSessionGcThread() )
   ENDIF

RETURN NIL

// ============================================================
// [A12] _HixSessionGcThread — bucle periódico que invoca
// _HixSessionFileGc cada s_nGcIntervalS segundos. Dormimos en
// tramos de 1s (hb_idleSleep es ininterrumpible; ver memoria
// project_hb_idlesleep_uninterruptible.md) para que la señal
// s_lGcStopFlag pueda abortar en ≤1s.
// ============================================================
STATIC PROCEDURE _HixSessionGcThread()
   LOCAL nNext
   DO WHILE ! s_lGcStopFlag
      nNext := Seconds() + s_nGcIntervalS
      DO WHILE ! s_lGcStopFlag .AND. Seconds() < nNext
         hb_idleSleep( 1 )
      ENDDO
      IF s_lGcStopFlag ; EXIT ; ENDIF
      BEGIN SEQUENCE WITH {| oErr | Break( oErr ) }
         _HixSessionFileGc()
      RECOVER
      END SEQUENCE
   ENDDO
RETURN

// ============================================================
// [A12] HIX_SessionFileGcStop — detiene el hilo GC si está activo.
// Idempotente: segundo Stop es no-op. Usable por tests y shutdown.
// ============================================================
FUNCTION HIX_SessionFileGcStop()
   LOCAL h
   IF s_hGcThread != NIL
      s_lGcStopFlag := .T.
      h := s_hGcThread
      s_hGcThread  := NIL
      hb_threadJoin( h )
      s_lGcStopFlag := .F.
   ENDIF
RETURN NIL

// ============================================================
// _HixSessionAutoKey — clave aleatoria de 64 hex para el caso A4
// (arranque sin keys.session configurada). Mezcla reloj + millis +
// [H13] HIX_EntropyChunk (OS CSPRNG) y pasa por HMAC-SHA256 con
// etiqueta distinta a la de hix_keys.prg para que no colisione con
// otros slots auto-generados.
// ============================================================
STATIC FUNCTION _HixSessionAutoKey()

   LOCAL cEntropy, cMsg

   // [A-09] Sin CSPRNG no derivamos clave: devolvemos "" para que el
   // setup siga el camino del guard de arranque (prod: abortar).
   cEntropy := HIX_EntropyChunk()
   IF cEntropy == NIL
      RETURN ""
   ENDIF

   cMsg := hb_NToS( Int( hb_TToSec( hb_DateTime() ) ) ) + ":" + ;
           hb_NToS( hb_MilliSeconds()                  ) + ":" + ;
           cEntropy

RETURN hb_HMAC_SHA256( cMsg, "hix-session-init" )

// ============================================================
// _HixSessionExp — expiración de una entrada.
// s_nTtl = 0 (indefinido) → devuelve marca lejana (~10 años).
// ============================================================
STATIC FUNCTION _HixSessionExp( nNow )
RETURN iif( s_nTtl > 0, nNow + s_nTtl, nNow + 315360000 )

// ============================================================
// [A7] _HixSessionIsHardExpired — comprueba la vida máxima absoluta.
// Una entrada vive, como mucho, s_nMaxLife segundos desde su creación,
// independientemente de cuántas veces se renueve el idle TTL. Sin esto,
// una sesión robada y "usada" en segundo plano vive para siempre.
// Si hEntry no tiene "created" (sesiones pre-A7), lo inyectamos como
// ahora para evitar expirar en masa en el deploy del fix.
// ============================================================
STATIC FUNCTION _HixSessionIsHardExpired( hEntry, nNow )
   LOCAL nCreated
   IF ! HB_ISHASH( hEntry )
      RETURN .F.
   ENDIF
   IF ! hb_HHasKey( hEntry, "created" )
      hEntry[ "created" ] := nNow
      RETURN .F.
   ENDIF
   nCreated := hEntry[ "created" ]
   IF ValType( nCreated ) != "N" .OR. nCreated <= 0
      hEntry[ "created" ] := nNow
      RETURN .F.
   ENDIF
RETURN ( nNow - nCreated ) > s_nMaxLife

// ============================================================
// HIX_MwSessionSetRoute — optional route suffix for Apache stickysession.
// Call after HIX_MwSessionSetup() with the BalancerMember route value (e.g. "i1").
// When set, HIXSID cookie is emitted as "<sid>.<route>" so Apache can read
// the backend route and enforce stickiness via stickysession=HIXSID.
// ============================================================
FUNCTION HIX_MwSessionSetRoute( cRoute )

   IF ValType( cRoute ) == "C"

      s_cRoute := cRoute

   ENDIF

RETURN NIL

// ============================================================
// HIX_MwSession — middleware de sesiones.
// ============================================================
FUNCTION HIX_MwSession( oCtx )

   LOCAL cSid, hEntry, nNow
   LOCAL lNew := .F.

   // [B1.S4] warning si se usa sin Setup (s_hStore NIL y no fue configurado)
   IF ! s_lConfigApplied
      lw( "HIX_MwSession: llamado sin HIX_MwSessionSetup() — usando defaults" )
   ENDIF

   // La sesión se establece UNA SOLA VEZ por request, tanto si se llega
   // vía middleware registrado en la ruta como vía proxy perezoso
   // (USession()/UFlash() → THixSessionProxy). Re-ejecutar sin cookie
   // válida mintaba un SID nuevo a mitad de request y reiniciaba el
   // estado en memoria: los datos no guardados se perdían y los tokens
   // CSRF quedaban ligados a un SID que el navegador nunca conoció.
   IF hb_HHasKey( oCtx:hData, "_sid" ) .AND. ! Empty( oCtx:hData[ "_sid" ] )

      RETURN .T.

   ENDIF

   _HixSessionInitStore()

   cSid := _HixSidStrip( oCtx:oReq:Cookie( s_cName, "" ) )
   nNow := _HixNow()

   IF s_cStorage == "file"

      IF ! Empty( cSid )

         hEntry := _HixSessionFileLoad( cSid, nNow )

         // [A2] Tombstone encontrada — SID revocado por un logout/rotate
         // previo. Tratar como ausente para mintar un SID fresco; nunca
         // reutilizar un SID revocado aunque el cliente lo siga enviando.
         IF hEntry != NIL .AND. hb_HGetDef( hEntry, "revoked", .F. )
            hEntry := NIL
            cSid   := ""
         ENDIF

         // [A7] Vida máxima absoluta — descartar aunque exp (idle) siga vivo.
         IF hEntry != NIL .AND. _HixSessionIsHardExpired( hEntry, nNow )
            _HixSessionFileTombstone( cSid, nNow )
            hEntry := NIL
            cSid   := ""
         ENDIF

      ENDIF

      IF hEntry == NIL

         cSid   := _HixSessionNewId()
         // [A-09] SID vacío = CSPRNG no disponible en prod. Rechazamos
         // crear la sesión: sin identificador no cifrable el middleware falla
         // cerrado en vez de emitir un SID predecible.
         IF Empty( cSid )
            oCtx:lHandled := .T.
            oCtx:oReq:Respond( { "error" => "no_entropy" }, 503, "json" )
            RETURN .F.
         ENDIF
         hEntry := { "exp" => _HixSessionExp( nNow ), "created" => nNow, "data" => { => } }
         lNew   := .T.

      ENDIF

   ELSE
      hb_mutexLock( s_mtxStore )

      IF ! Empty( cSid ) .AND. hb_HHasKey( s_hStore, cSid )

         hEntry := s_hStore[ cSid ]

         IF hEntry[ "exp" ] < nNow

            hb_HDel( s_hStore, cSid )
            hEntry := NIL

         // [A7] Vida máxima absoluta — fuera aunque exp siga vivo.
         ELSEIF _HixSessionIsHardExpired( hEntry, nNow )

            hb_HDel( s_hStore, cSid )
            hEntry := NIL

         ENDIF

      ELSE
         hEntry := NIL

      ENDIF

      IF hEntry == NIL

         cSid := _HixSessionNewId()
         // [A-09] CSPRNG fail-closed: sin SID no se crea la entrada
         // ni se emite la cookie. Fuera del mutex antes de responder.
         IF Empty( cSid )
            hb_mutexUnlock( s_mtxStore )
            oCtx:lHandled := .T.
            oCtx:oReq:Respond( { "error" => "no_entropy" }, 503, "json" )
            RETURN .F.
         ENDIF
         hEntry := { "exp" => _HixSessionExp( nNow ), "created" => nNow, "data" => { => } }
         s_hStore[ cSid ] := hEntry
         lNew   := .T.

      ENDIF

      hb_mutexUnlock( s_mtxStore )

   ENDIF

   oCtx:hData[ "_sid"    ] := cSid
   // [B1.S1] clonar hash de sesión — evita que dos requests del mismo SID
   // muten el mismo hash compartido (AJAX paralelo, dos pestañas).
   oCtx:hData[ "session" ] := hb_HClone( hEntry[ "data" ] )

   IF lNew

      // Sesión nueva: anunciar la IDENTIDAD al navegador (Set-Cookie) y
      // dejar constancia de la entrada vacía en modo fichero (en memoria
      // ya quedó insertada arriba). Esto es independiente de Save():
      // los datos de la app sólo se persisten con un Save() explícito.
      // Sin este anuncio, la respuesta que entrega un token CSRF sale
      // sin cookie y el primer POST válido es rechazado.
      HIX_SetCookie( oCtx:oReq, s_cName, _HixSidWithRoute( cSid ), s_nTtl, "Strict" )

      IF s_cStorage == "file"

         _HixSessionFileWrite( cSid, hEntry )

      ENDIF

   ENDIF

RETURN .T.

// ============================================================
// HIX_SessionGet
// ============================================================
FUNCTION HIX_SessionGet( oCtx, cKey )

   LOCAL hData

   hb_default( @cKey, "" )

   IF ! hb_HHasKey( oCtx:hData, "session" )

      RETURN ""

   ENDIF

   hData := oCtx:hData[ "session" ]

RETURN hb_HGetDef( hData, cKey, "" )

// ============================================================
// HIX_SessionSet
// ============================================================
FUNCTION HIX_SessionSet( oCtx, cKey, uValue )

   LOCAL hData, hDirty

   IF Empty( cKey ) .OR. ! hb_HHasKey( oCtx:hData, "session" )

      RETURN NIL

   ENDIF

   hData       := oCtx:hData[ "session" ]
   hData[ cKey ] := uValue

   // [A1] Track dirty keys for merge-on-save. Dos requests del mismo SID
   // mutando claves distintas (ej. AJAX paralelo) perdían la escritura del
   // perdedor porque Save reemplazaba el hash entero. Con esto, Save aplica
   // ÚNICAMENTE las claves que este request tocó, preservando las ajenas.
   IF ! hb_HHasKey( oCtx:hData, "_session_dirty" )
      oCtx:hData[ "_session_dirty" ] := { => }
   ENDIF
   hDirty := oCtx:hData[ "_session_dirty" ]
   hDirty[ cKey ] := .T.

RETURN NIL

// ============================================================
// HIX_SessionSave — renueva TTL + emite Set-Cookie.
// ============================================================
FUNCTION HIX_SessionSave( oCtx )

   LOCAL cSid, nNow, lGc, hEntry, hDirty, hLocal, hStoreData, oMtx, xKey
   LOCAL hCurrent, hMerged

   IF ! hb_HHasKey( oCtx:hData, "_sid" )

      RETURN NIL

   ENDIF

   cSid   := oCtx:hData[ "_sid" ]
   nNow   := _HixNow()
   lGc    := .F.
   hLocal := oCtx:hData[ "session" ]
   hDirty := hb_HGetDef( oCtx:hData, "_session_dirty", { => } )

   IF s_cStorage == "file"

      // [A1] Mantener el bucket-mutex entre Load y Write para que
      // writer concurrente del mismo SID no pisen sus claves ajenas.
      // Los helpers Load/Write vuelven a adquirir el mutex (recursivo
      // en Harbour) — lock_count++ sin bloquear.
      oMtx := _HixSessionFileBucketMtx( cSid )
      hb_mutexLock( oMtx )

      hCurrent := _HixSessionFileLoad( cSid, nNow )

      // [A2] Tombstone en disco → otro request destruyó/rotó la sesión.
      // Rechazar el Save para que la copia vieja del hash no reviva al
      // usuario tras logout. Limpiar el estado local y expirar la cookie
      // del navegador en esta misma respuesta.
      IF hCurrent != NIL .AND. hb_HGetDef( hCurrent, "revoked", .F. )
         hb_mutexUnlock( oMtx )
         oCtx:hData[ "_sid" ]            := ""
         oCtx:hData[ "session" ]         := { => }
         oCtx:hData[ "_session_dirty" ]  := { => }
         HIX_SetCookie( oCtx:oReq, s_cName, "", - 1 )
         RETURN NIL
      ENDIF

      IF hCurrent == NIL .OR. ValType( hCurrent ) != "H" .OR. ;
         ! hb_HHasKey( hCurrent, "data" )
         hMerged := hb_HClone( hLocal )
      ELSE
         hMerged := hCurrent[ "data" ]
         FOR EACH xKey IN hb_HKeys( hDirty )
            IF hb_HHasKey( hLocal, xKey )
               hMerged[ xKey ] := hLocal[ xKey ]
            ENDIF
         NEXT
      ENDIF

      // [A7] Preservar "created" original — si no estaba, usamos el nNow
      // como aproximación conservadora (equivale a renovar la ventana).
      hEntry := { ;
         "exp"     => _HixSessionExp( nNow ), ;
         "created" => iif( HB_ISHASH( hCurrent ) .AND. hb_HHasKey( hCurrent, "created" ), ;
                           hCurrent[ "created" ], nNow ), ;
         "data"    => hMerged }
      _HixSessionFileWrite( cSid, hEntry )

      hb_mutexUnlock( oMtx )

      // Refrescar el clon local con lo persistido (claves de otros
      // writers quedan visibles para el resto del request).
      oCtx:hData[ "session" ] := hb_HClone( hMerged )

      hb_mutexLock( s_mtxStore )
      s_nGcCount++

      IF s_nGcCount >= s_nGcEvery

         s_nGcCount := 0
         lGc := .T.

      ENDIF

      hb_mutexUnlock( s_mtxStore )

      IF lGc

         _HixSessionFileGc()

      ENDIF

   ELSE
      hb_mutexLock( s_mtxStore )

      IF hb_HHasKey( s_hStore, cSid )

         s_hStore[ cSid ][ "exp" ] := _HixSessionExp( nNow )
         // [A1] Merge-only-dirty: aplicar únicamente las claves que ESTE
         // request mutó, dejando intactas las que otro request paralelo
         // pueda haber escrito en el mismo SID. Sin esto, Save reemplazaba
         // el hash entero y el request perdedor sobrescribía los cambios
         // del ganador.
         hStoreData := s_hStore[ cSid ][ "data" ]
         FOR EACH xKey IN hb_HKeys( hDirty )
            IF hb_HHasKey( hLocal, xKey )
               hStoreData[ xKey ] := hLocal[ xKey ]
            ENDIF
         NEXT
         // Refrescar el clon local para que lecturas post-Save vean las
         // claves de otros writers del mismo SID.
         oCtx:hData[ "session" ] := hb_HClone( hStoreData )

      ENDIF

      s_nGcCount++

      IF s_nGcCount >= s_nGcEvery

         s_nGcCount := 0
         lGc := .T.

      ENDIF

      hb_mutexUnlock( s_mtxStore )

      IF lGc

         _HixSessionGc( nNow )

      ENDIF

   ENDIF

   // [A1] Dirty consumido — próximas lecturas sin Set no re-aplican nada.
   oCtx:hData[ "_session_dirty" ] := { => }

   HIX_SetCookie( oCtx:oReq, s_cName, _HixSidWithRoute( cSid ), s_nTtl, "Strict" )

RETURN NIL

// ============================================================
// HIX_SessionDestroy — elimina la sesión y expira la cookie.
// ============================================================
FUNCTION HIX_SessionDestroy( oCtx )

   LOCAL cSid

   IF ! hb_HHasKey( oCtx:hData, "_sid" )

      RETURN NIL

   ENDIF

   cSid := oCtx:hData[ "_sid" ]

   IF s_cStorage == "file"

      // [A2] Tombstone en vez de borrar: una request paralela con copia
      // vieja del hash no debe recrear el fichero tras el logout.
      _HixSessionFileTombstone( cSid, _HixNow() )
   ELSE
      hb_mutexLock( s_mtxStore )

      IF hb_HHasKey( s_hStore, cSid )

         hb_HDel( s_hStore, cSid )

      ENDIF

      hb_mutexUnlock( s_mtxStore )

   ENDIF

   oCtx:hData[ "_sid"    ] := ""
   oCtx:hData[ "session" ] := { => }
   // [A1] Dirty consumido — Destroy limpia el slot entero.
   oCtx:hData[ "_session_dirty" ] := { => }

   HIX_SetCookie( oCtx:oReq, s_cName, "", - 1 )

RETURN NIL

// ============================================================
// HIX_SessionRotate — generate a new SID preserving session data.
// Must be called after a privilege change (login, sudo) to prevent
// session fixation attacks (A1.19). The old SID is deleted atomically
// and oCtx:hData["_sid"] is updated to the new one.
// ============================================================
FUNCTION HIX_SessionRotate( oCtx )

   LOCAL cOldSid, cNewSid, nNow, hEntry, nCreated, hOld

   IF ! hb_HHasKey( oCtx:hData, "_sid" ) .OR. Empty( oCtx:hData[ "_sid" ] )

      RETURN NIL

   ENDIF

   cOldSid := oCtx:hData[ "_sid" ]
   cNewSid := _HixSessionNewId()
   // [A-09] Sin CSPRNG no rotamos: mantener el SID antiguo es más
   // seguro que crear uno predecible tras un privilege change.
   IF Empty( cNewSid )
      le( "HIX_SessionRotate abortado: CSPRNG no disponible (A-09)" )
      RETURN NIL
   ENDIF
   nNow    := _HixNow()

   // [A7] Preservar la marca "created" del SID antiguo. Rotar NO debe
   // extender la vida máxima absoluta: un atacante que rote el SID a
   // intervalos no debe poder perpetuar la sesión.
   nCreated := nNow
   IF s_cStorage == "file"
      hOld := _HixSessionFileLoad( cOldSid, nNow )
      IF HB_ISHASH( hOld ) .AND. hb_HHasKey( hOld, "created" )
         nCreated := hOld[ "created" ]
      ENDIF
   ELSE
      hb_mutexLock( s_mtxStore )
      IF hb_HHasKey( s_hStore, cOldSid ) .AND. hb_HHasKey( s_hStore[ cOldSid ], "created" )
         nCreated := s_hStore[ cOldSid ][ "created" ]
      ENDIF
      hb_mutexUnlock( s_mtxStore )
   ENDIF

   IF s_cStorage == "file"

      hEntry := { "exp" => _HixSessionExp( nNow ), "created" => nCreated, ;
                  "data" => oCtx:hData[ "session" ] }
      _HixSessionFileWrite( cNewSid, hEntry )
      // [A2] Tombstone del SID antiguo: un Save de otro hilo con el SID
      // viejo no debe revivir la sesión tras la rotación.
      _HixSessionFileTombstone( cOldSid, nNow )

   ELSE

      hb_mutexLock( s_mtxStore )
      // [B1.S1] clonar al escribir al store para no compartir referencia
      s_hStore[ cNewSid ] := { "exp" => _HixSessionExp( nNow ), ;
                               "created" => nCreated, ;
                               "data" => hb_HClone( oCtx:hData[ "session" ] ) }

      IF hb_HHasKey( s_hStore, cOldSid )

         hb_HDel( s_hStore, cOldSid )

      ENDIF

      hb_mutexUnlock( s_mtxStore )

   ENDIF

   oCtx:hData[ "_sid" ] := cNewSid
   HIX_SetCookie( oCtx:oReq, s_cName, _HixSidWithRoute( cNewSid ), s_nTtl, "Strict" )

   // [A13] Invalidar artefactos cacheados ligados al SID antiguo. Un token
   // CSRF minted antes de este punto lleva el SID viejo en su payload y
   // fallará HIX_CsrfBound en la próxima request; también limpiamos cualquier
   // token/stash que un controller haya guardado en oCtx:hData (convención
   // reservada "_csrf_token" / "_csrf_minted").
   IF hb_HHasKey( oCtx:hData, "_csrf_token" )
      hb_HDel( oCtx:hData, "_csrf_token" )
   ENDIF
   IF hb_HHasKey( oCtx:hData, "_csrf_minted" )
      hb_HDel( oCtx:hData, "_csrf_minted" )
   ENDIF

RETURN NIL

// ============================================================
// Helpers internos — modo memory
// ============================================================

STATIC FUNCTION _HixSessionInitStore()

   LOCAL nLifetime, nMaxLifeMin

   IF ! s_lConfigApplied

      nLifetime := UConfig( "session", "lifetime", 60 )
      s_nTtl    := nLifetime * 60
      s_nGcDays := UConfig( "session", "gc_days", s_nGcDays )
      // [A7] max_lifetime en minutos. 0 o ausente → default (24h / 1440 min).
      // Nunca se desactiva: una sesión siempre tiene cap absoluto.
      nMaxLifeMin := UConfig( "session", "max_lifetime", 0 )
      IF nMaxLifeMin > 0
         s_nMaxLife := nMaxLifeMin * 60
      ENDIF
      s_lConfigApplied := .T.

   ENDIF

   // mutexes ya inicializados por INIT PROCEDURE _HixSessionGlobalInit (B1.S4)

   IF s_cStorage == "memory" .AND. s_hStore == NIL

      s_hStore := { => }

   ENDIF

   IF s_cStorage == "file" .AND. ! hb_DirExists( s_cPath )

      hb_DirCreate( s_cPath )

   ENDIF

RETURN NIL

// Strip Apache route suffix from SID cookie value (e.g. "abc.i1" -> "abc").
// MD5 IDs are hex-only so any dot marks a route suffix added by Apache.
// After stripping, the SID MUST pass _HixSidIsValid — otherwise it is
// treated as absent and the caller mints a fresh one. This closes C1
// (dea924d) where a cookie like "pivot/../../victim.txt." reached
// _HixSessionFilePath and tripped HIX_SafeErase on an attacker path.
STATIC FUNCTION _HixSidStrip( cSid )

   LOCAL cStripped, nDot

   IF ValType( cSid ) != "C" .OR. Empty( cSid )
      RETURN ""
   ENDIF

   nDot := RAt( ".", cSid )

   IF nDot > 0
      cStripped := Left( cSid, nDot - 1 )
   ELSE
      cStripped := cSid
   ENDIF

   IF ! _HixSidIsValid( cStripped )
      RETURN ""
   ENDIF

RETURN cStripped

// [C1] SID shape guard. HMAC-SHA256 IDs minted by _HixSessionNewId
// are 64 hex chars; legacy MD5 IDs were 32. Accept 32..128 hex-only
// strings and nothing else — no slashes, no dots, no null bytes, no
// absolute paths. This is the single point that keeps attacker input
// out of _HixSessionFilePath / _HixSessionFileLoad.
STATIC FUNCTION _HixSidIsValid( cSid )

   LOCAL i, nLen, c

   IF ValType( cSid ) != "C"
      RETURN .F.
   ENDIF

   nLen := Len( cSid )

   IF nLen < 32 .OR. nLen > 128
      RETURN .F.
   ENDIF

   FOR i := 1 TO nLen
      c := SubStr( cSid, i, 1 )
      IF ! ( ( c >= "0" .AND. c <= "9" ) .OR. ;
             ( c >= "a" .AND. c <= "f" ) .OR. ;
             ( c >= "A" .AND. c <= "F" ) )
         RETURN .F.
      ENDIF
   NEXT

RETURN .T.

// Append route suffix to SID for Apache stickysession cookie (e.g. "abc" -> "abc.i1").
STATIC FUNCTION _HixSidWithRoute( cSid )

   IF ! Empty( s_cRoute )

      RETURN cSid + "." + s_cRoute

   ENDIF

RETURN cSid

// Session ID generator: HMAC-SHA256(timestamp:counter:prng, secret).
// Even if the message components are observable, the SID is computationally
// unpredictable without the session key — closes weak-RNG enumeration (A1.11).
STATIC FUNCTION _HixSessionNewId()

   LOCAL nCount, cMsg, cKey, cEntropy

   IF s_mtxSidCtr == NIL ; s_mtxSidCtr := hb_mutexCreate() ; ENDIF

   hb_mutexLock( s_mtxSidCtr )
   s_nSidCounter++
   nCount := s_nSidCounter
   hb_mutexUnlock( s_mtxSidCtr )

   // [A-09] CSPRNG ausente en prod → NIL. Rechazamos emitir SID antes
   // que entregar uno predecible: la sesión queda sin identificador y el
   // caller debe tratarlo como fallo de arranque de sesión.
   cEntropy := HIX_EntropyChunk()
   IF cEntropy == NIL
      RETURN ""
   ENDIF

   // [§3 A1.15/16] sin fallback hardcodeado — clave configurada o vacía
   cKey := s_cSeed
   // [H13] Fuente de entropía: OS CSPRNG (HIX_EntropyChunk → RAND_bytes).
   cMsg := hb_NToS( Int( hb_TToSec( hb_DateTime() ) ) ) + ":" + ;
           hb_NToS( hb_MilliSeconds()                 ) + ":" + ;
           hb_NToS( nCount                            ) + ":" + ;
           cEntropy

RETURN hb_HMAC_SHA256( cMsg, cKey )

// Public wrapper — test hook only. Not part of the public API.
FUNCTION HIX_SessionNewId()
RETURN _HixSessionNewId()

// [Instinct #3] HIX_MwSessionConfigured — .T. si HIX_MwSessionSetup
// se ha invocado. El guard de arranque lo usa para saber si debe
// exigir keys.session no vacía.
FUNCTION HIX_MwSessionConfigured()
RETURN s_lConfigApplied

// [B1.S4] HIX_MwSessionConfig — configuración actual del módulo (para tests y diagnóstico).
// prefix/crypt/seed_set/gc_days expuestos en v2.4.3 para verificar que el loader
// propaga las cuatro claves de hix.json > session a HIX_MwSessionSetup.
// Seed en bool para no filtrar el valor en logs de monitor/diagnóstico.
FUNCTION HIX_MwSessionConfig()
RETURN { ;
   "storage"       => s_cStorage,         ;
   "ttl"           => s_nTtl,             ;
   "max_lifetime"  => s_nMaxLife,         ;
   "gc_every"      => s_nGcEvery,         ;
   "config_applied"=> s_lConfigApplied,   ;
   "prefix"        => s_cPrefix,          ;
   "crypt"         => s_lCrypt,           ;
   "seed_set"      => ! Empty( s_cSeed ), ;
   "gc_days"       => s_nGcDays,          ;
   "path"          => s_cPath             }

// Test hooks — expose internal STATIC functions for unit tests.
FUNCTION HIX_SessionFileWriteForTest( cSid, hEntry )
RETURN _HixSessionFileWrite( cSid, hEntry )

FUNCTION HIX_SessionFileLoadForTest( cSid, nNow )
RETURN _HixSessionFileLoad( cSid, nNow )

FUNCTION HIX_SessionMemSetForTest( cSid, hEntry )

   IF s_hStore == NIL ; s_hStore := { => } ; ENDIF
   IF s_mtxStore == NIL ; s_mtxStore := hb_mutexCreate() ; ENDIF

   hb_mutexLock( s_mtxStore )
   s_hStore[ cSid ] := hEntry
   hb_mutexUnlock( s_mtxStore )

RETURN NIL

// [A1] Test hook: returns a clone of the in-memory entry for cSid.
FUNCTION HIX_SessionMemGetForTest( cSid )

   LOCAL hEntry := NIL

   IF s_hStore == NIL ; RETURN NIL ; ENDIF
   IF s_mtxStore == NIL ; s_mtxStore := hb_mutexCreate() ; ENDIF

   hb_mutexLock( s_mtxStore )
   IF hb_HHasKey( s_hStore, cSid )
      hEntry := hb_HClone( s_hStore[ cSid ] )
   ENDIF
   hb_mutexUnlock( s_mtxStore )

RETURN hEntry

// [A1] Test hook: force storage mode without re-initialising the whole module.
FUNCTION HIX_SessionSetStorageForTest( cMode )
   IF ValType( cMode ) == "C" .AND. ! Empty( cMode )
      s_cStorage := Lower( cMode )
   ENDIF
RETURN s_cStorage

FUNCTION HIX_SessionFileGcForTest()
RETURN _HixSessionFileGc()

// [A2] Test hook: returns .T. if the file-mode SID carries a revoked tombstone.
FUNCTION HIX_SessionFileIsTombstoneForTest( cSid )
   LOCAL hEntry := _HixSessionFileLoad( cSid, _HixNow() )
RETURN hEntry != NIL .AND. hb_HGetDef( hEntry, "revoked", .F. )

// [A4] Test hook: devuelve la semilla activa (para verificar auto-generación).
FUNCTION HIX_SessionSeedForTest()
RETURN s_cSeed

// [A12] Test hook: devuelve el estado actual de cifrado.
FUNCTION HIX_SessionCryptForTest()
RETURN s_lCrypt

// [A12] Test hook: fuerza el valor de s_lCrypt (solo tests).
FUNCTION HIX_SessionSetCryptForTest( lVal )
   IF ValType( lVal ) == "L" ; s_lCrypt := lVal ; ENDIF
RETURN s_lCrypt

// [A12] Test hook: fuerza la semilla activa (solo tests, para disparar el
// guard de seed vacío sin depender de la auto-generación A4).
FUNCTION HIX_SessionSetSeedForTest( cVal )
   IF ValType( cVal ) == "C" ; s_cSeed := cVal ; ENDIF
RETURN s_cSeed

// [A12] Test hook: estado del hilo GC periódico.
FUNCTION HIX_SessionGcThreadActiveForTest()
RETURN s_hGcThread != NIL

// [A13] Test hook: tamaño efectivo del pool de mutexes de sesión.
FUNCTION HIX_SessionMtxPoolSizeForTest()
RETURN iif( s_aFileMtx == NIL, 0, Len( s_aFileMtx ) )

// [A13] Test hook: devuelve el mutex que un SID usaría (identidad por hash).
FUNCTION HIX_SessionMtxForSidForTest( cSid )
RETURN _HixSessionFileBucketMtx( cSid )

// [A12] Test hook: ejecuta solo el guard "seed vacío + crypt=.T." sin pasar
// por todo el Setup (que repoblaría la semilla vía A4). Imita el fragmento
// defensivo de HIX_MwSessionSetup para que el test T09 pueda cubrirlo.
FUNCTION HIX_SessionApplyEmptySeedGuardForTest()
   IF s_lCrypt .AND. Empty( s_cSeed )
      s_lCrypt := .F.
   ENDIF
RETURN s_lCrypt

// [A4] Test hook: limpia el estado de Setup para poder reconfigurar desde cero.
FUNCTION HIX_SessionResetSetupForTest()
   s_cSeed := ""
   s_lConfigApplied := .F.
RETURN NIL

// [A7] Test hook — fija la vida máxima absoluta para que los tests
// no esperen 24 horas reales. Setea en segundos.
FUNCTION HIX_SessionSetMaxLifeForTest( nSecs )
   IF ValType( nSecs ) == "N" .AND. nSecs > 0
      s_nMaxLife := nSecs
   ENDIF
RETURN s_nMaxLife

FUNCTION HIX_SessionMaxLifeForTest()
RETURN s_nMaxLife

STATIC FUNCTION _HixNow()
RETURN Int( hb_TToSec( hb_DateTime() ) )

STATIC FUNCTION _HixSessionGc( nNow )

   LOCAL aKeys, cKey, i

   hb_mutexLock( s_mtxStore )
   aKeys := hb_HKeys( s_hStore )

   FOR i := 1 TO Len( aKeys )

      cKey := aKeys[ i ]

      IF hb_HHasKey( s_hStore, cKey ) .AND. s_hStore[ cKey ][ "exp" ] < nNow

         hb_HDel( s_hStore, cKey )

      ENDIF

   NEXT

   hb_mutexUnlock( s_mtxStore )

RETURN NIL

// ============================================================
// Helpers internos — modo file
// ============================================================

STATIC FUNCTION _HixSessionFilePath( cSid )
RETURN s_cPath + hb_ps() + s_cPrefix + cSid

STATIC FUNCTION _HixSessionFileLoad( cSid, nNow )

   LOCAL cFile, cData, hEntry, cMac, nSep, oMtx

   cFile := _HixSessionFilePath( cSid )
   oMtx  := _HixSessionFileBucketMtx( cSid )

   // [B1.S2] Bucket-mutex por SID — evita R/M/W entrelazado con Write y
   // que el lector vea un fichero medio-escrito por otro hilo.
   hb_mutexLock( oMtx )

   BEGIN SEQUENCE

      IF ! File( cFile )
         BREAK
      ENDIF

      cData := hb_MemoRead( cFile )

      IF Empty( cData )
         BREAK
      ENDIF

      // M-04: formato AEAD (AES-256-GCM) con prefijo "A1|" antes del
      // base64. El tag GCM autentica el payload → no hace falta HMAC extra.
      // Convive con el formato legacy (base64(HMAC|Blowfish(JSON))).
      IF Left( cData, 3 ) == "A1|"
         cData := HIX_AeadOpen( HIX_AeadKeyFromSeed( s_cSeed ), ;
                                hb_base64Decode( SubStr( cData, 4 ) ) )
         IF ! HB_ISSTRING( cData ) .OR. Empty( cData )
            lw( "Session file: AEAD open failed — rejecting " + cSid )
            HIX_SafeErase( cFile )
            BREAK
         ENDIF
      ELSE
         cData := hb_base64Decode( cData )

         nSep := At( "|", cData )

         IF nSep == 0
            // Legacy format without MAC — reject to prevent deserialization attacks.
            lw( "Session file: no MAC — rejecting " + cSid )
            HIX_SafeErase( cFile )
            BREAK
         ENDIF

         cMac  := Left( cData, nSep - 1 )
         cData := SubStr( cData, nSep + 1 )

         IF ! HIX_TokenConstantEq( cMac, hb_HMAC_SHA256( cData, s_cSeed ) )
            lw( "Session file: HMAC mismatch — rejecting " + cSid )
            HIX_SafeErase( cFile )
            BREAK
         ENDIF

         IF s_lCrypt
            cData := hb_blowfishDecrypt( hb_blowfishKey( s_cSeed ), cData )
         ENDIF
      ENDIF

      // JSON instead of hb_Deserialize — prevents object/codeblock injection (A1.18).
      hb_jsonDecode( cData, @hEntry )

      IF ValType( hEntry ) != "H"
         hEntry := NIL
         BREAK
      ENDIF

      IF ! hb_HHasKey( hEntry, "exp" )
         hEntry := NIL
         BREAK
      ENDIF

      // [A2] Tombstones carry { "exp", "revoked": .T. } sin "data" —
      // una sesión destruida/rotada deja un marcador que rechaza futuros
      // Save con copias viejas del hash. El caller inspecciona "revoked".
      IF ! hb_HGetDef( hEntry, "revoked", .F. ) .AND. ! hb_HHasKey( hEntry, "data" )
         hEntry := NIL
         BREAK
      ENDIF

      IF hEntry[ "exp" ] < nNow
         HIX_SafeErase( cFile )
         hEntry := NIL
         BREAK
      ENDIF

   END SEQUENCE

   hb_mutexUnlock( oMtx )

RETURN hEntry

// [A2] Write a tombstone for cSid — marks the session as revoked so
// any pending Save with a stale clone gets rejected. Uses the same
// serialization as regular entries (HMAC + optional Blowfish) so GC
// and Load behave uniformly. Expiry matches TTL; GC removes it when
// past, mirroring normal session lifetime.
STATIC FUNCTION _HixSessionFileTombstone( cSid, nNow )
   LOCAL hEntry := { "exp" => _HixSessionExp( nNow ), "revoked" => .T. }
   _HixSessionFileWrite( cSid, hEntry )
RETURN NIL

STATIC FUNCTION _HixSessionFileWrite( cSid, hEntry )

   LOCAL cData, cMac, cFinal, cFile, cTmp, oMtx, oErr, cBlob
   LOCAL lOk := .F.

   // JSON serialization prevents codeblock/object injection on read (A1.18).
   cData := hb_jsonEncode( hEntry )

   // M-04: si libcrypto está disponible usamos AES-256-GCM
   // (confidencialidad + integridad en un solo paso). Fallback Blowfish+
   // HMAC se mantiene para builds sin libcrypto resuelto.
   IF s_lCrypt .AND. HIX_AeadAvailable()
      cBlob := HIX_AeadSeal( HIX_AeadKeyFromSeed( s_cSeed ), cData )
      IF HB_ISSTRING( cBlob ) .AND. ! Empty( cBlob )
         cFinal := "A1|" + hb_base64Encode( cBlob )
      ENDIF
   ENDIF

   IF ! HB_ISSTRING( cFinal )
      IF s_lCrypt
         cData := hb_blowfishEncrypt( hb_blowfishKey( s_cSeed ), cData )
      ENDIF

      // Prepend HMAC-SHA256 for integrity (Encrypt-then-MAC) (A1.18).
      cMac   := hb_HMAC_SHA256( cData, s_cSeed )
      cFinal := hb_base64Encode( cMac + "|" + cData )
   ENDIF
   cFile  := _HixSessionFilePath( cSid )
   // Tmp único por hilo + ms para evitar colisión entre escritores concurrentes
   cTmp   := cFile + ".tmp." + hb_NToS( hb_ThreadSelf() ) + "." + hb_NToS( Int( hb_MilliSeconds() ) )

   oMtx := _HixSessionFileBucketMtx( cSid )
   hb_mutexLock( oMtx )

   BEGIN SEQUENCE WITH {| oE | Break( oE ) }
      // [B1.S2] Escritura atómica: tmp + rename. Sin esto hb_MemoWrit
      // truncaba el destino ANTES de escribir → si otro hilo leía en la
      // ventana veía 0 bytes → HMAC fail → HIX_SafeErase → logout aleatorio.
      hb_MemoWrit( cTmp, cFinal )
      // Windows: FRename no sobreescribe → borrar destino primero.
      // Bajo el bucket-mutex ningún lector del mismo bucket puede colarse
      // en la ventana entre FErase y FRename.
      IF File( cFile )
         FErase( cFile )
      ENDIF
      FRename( cTmp, cFile )
      lOk := .T.
   RECOVER USING oErr
      le( "_HixSessionFileWrite: " + oErr:description + " sid=" + cSid )
   END SEQUENCE

   IF ! lOk .AND. File( cTmp )
      FErase( cTmp )
   ENDIF

   hb_mutexUnlock( oMtx )

RETURN NIL

STATIC FUNCTION _HixSessionFileDelete( cSid )

   LOCAL cFile, oMtx

   cFile := _HixSessionFilePath( cSid )
   oMtx  := _HixSessionFileBucketMtx( cSid )

   // [B1.S2] Delete también bajo bucket-mutex para no interferir con Write.
   hb_mutexLock( oMtx )

   IF File( cFile )
      HIX_SafeErase( cFile )
   ENDIF

   hb_mutexUnlock( oMtx )

RETURN NIL

STATIC FUNCTION _HixSessionFileGc()

   LOCAL aFiles, aEntry, cFile, cData, hSess, nNow, oErr
   LOCAL nSep2, cPayload, hSessChk, cMac, cSid, oMtx
   LOCAL lHmacOk, lExpired

   // The exp field is authoritative (A1.20): no date-based pre-filter.
   // We read every file and delete only when exp < now or unreadable.
   nNow   := _HixNow()
   aFiles := Directory( s_cPath + hb_ps() + s_cPrefix + "*" )

   FOR EACH aEntry IN aFiles

      cFile := s_cPath + hb_ps() + aEntry[ 1 ]

      // [B1.S3] Extraer SID del nombre y adquirir bucket-mutex antes de
      // decidir borrar. Sin este lock, un Write concurrente entre nuestro
      // read y nuestro erase podría dejar sin sesión a un usuario activo.
      cSid := SubStr( aEntry[ 1 ], Len( s_cPrefix ) + 1 )
      // Ignorar temporales de Write (sess_XXX.tmp.<tid>.<ms>) — Write ya
      // los limpia; si algún crash dejó huérfanos, un GC posterior podría
      // barrerlos, pero por seguridad no los tocamos aquí.
      IF ".tmp." $ cSid
         LOOP
      ENDIF
      oMtx := _HixSessionFileBucketMtx( cSid )

      hb_mutexLock( oMtx )

      BEGIN SEQUENCE WITH {| oE | Break( oE ) }

         // Re-read bajo el mutex — no confiar en la lectura de fuera.
         IF ! File( cFile )
            BREAK   // ya no existe (Delete concurrente) — nada que hacer
         ENDIF

         cData := hb_MemoRead( cFile )

         IF Empty( cData )
            // Unreadable / empty — safe to delete.
            TRY ; HIX_SafeErase( cFile ) ; CATCH oErr ; END
            BREAK
         ENDIF

         // [B1.S3] Validar HMAC/AEAD ANTES de decidir borrar por exp.
         // Sin la validación un fichero con bytes basura que casualmente
         // parsee JSON podría escapar del GC (o falsos-borrados).
         hSess    := NIL
         lHmacOk  := .F.

         IF Left( cData, 3 ) == "A1|"
            // M-04: formato AEAD — el tag GCM autentica el payload.
            cPayload := HIX_AeadOpen( HIX_AeadKeyFromSeed( s_cSeed ), ;
                                      hb_base64Decode( SubStr( cData, 4 ) ) )
            IF HB_ISSTRING( cPayload ) .AND. ! Empty( cPayload )
               lHmacOk  := .T.
               hSessChk := NIL
               hb_jsonDecode( cPayload, @hSessChk )
               hSess := hSessChk
            ENDIF
         ELSE
            cData := hb_base64Decode( cData )
            nSep2 := At( "|", cData )

            IF nSep2 > 0
               cMac     := Left(   cData, nSep2 - 1 )
               cPayload := SubStr( cData, nSep2 + 1 )
               lHmacOk  := HIX_TokenConstantEq( cMac, hb_HMAC_SHA256( cPayload, s_cSeed ) )

               IF lHmacOk
                  IF s_lCrypt
                     cPayload := hb_blowfishDecrypt( hb_blowfishKey( s_cSeed ), cPayload )
                  ENDIF
                  hSessChk := NIL
                  hb_jsonDecode( cPayload, @hSessChk )
                  hSess := hSessChk
               ENDIF
            ENDIF
         ENDIF

         // Sin MAC/AEAD válido → corrupto o manipulado → borrar.
         IF ! lHmacOk
            TRY ; HIX_SafeErase( cFile ) ; CATCH oErr ; END
            BREAK
         ENDIF

         lExpired := ! ( ValType( hSess ) == "H" .AND. ;
                         hb_HHasKey( hSess, "exp" ) .AND. ;
                         hSess[ "exp" ] >= nNow )

         IF ! lExpired
            // Sesión vigente — NO borrar (posiblemente reescrita por Write
            // concurrente entre Directory() y este punto).
            BREAK
         ENDIF

         // HMAC válido + exp expirado → borrar con confianza.
         TRY ; HIX_SafeErase( cFile ) ; CATCH oErr ; END

      END SEQUENCE

      hb_mutexUnlock( oMtx )

   NEXT

RETURN NIL
