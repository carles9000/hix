/*-----------------------------------------------------------
  File ......: hix_helpers.prg
  Author.....: Carles Aubia Floresvi (Charly 9000)
  Created....: 2026-05-11
  Description: Global U* convenience functions for routes and controllers
               (UGet, UPost, USendJson, etc.).
  License....: This Source Code Form is subject to the terms of the
               Mozilla Public License, v. 2.0. (https://mozilla.org/MPL/2.0/).
               Copyright (c) 2026 Carles Aubia Floresví - HIX Server Project
 -----------------------------------------------------------*/

#DEFINE HIX_LOG_MODULE HIX_MOD_REQUEST
#INCLUDE "hix_logger.ch"

// ------------------------------------------------------------
// REQUEST — DATA READING
// ------------------------------------------------------------

FUNCTION UMethod()

   LOCAL o := HIX_GetRequest()

RETURN iif( o != NIL, o:cMethod, "" )

FUNCTION UPath()

   LOCAL o := HIX_GetRequest()

RETURN iif( o != NIL, o:cPath, "" )

FUNCTION UQuery()

   LOCAL o := HIX_GetRequest()

RETURN iif( o != NIL, o:cQuery, "" )

FUNCTION UGet( cKey, xDef )

   LOCAL o := HIX_GetRequest()

   hb_default( @xDef, "" )

   IF PCount() == 0

      IF o == NIL

         RETURN { => }

      ENDIF

      RETURN o:QueryParamsAll()

   ENDIF

RETURN iif( o != NIL, o:QueryParam( cKey, xDef ), xDef )

FUNCTION UPost( cKey, xDef )

   LOCAL o := HIX_GetRequest()
   LOCAL h

   hb_default( @xDef, "" )

   IF o == NIL

      RETURN iif( PCount() == 0, { => }, xDef )

   ENDIF

   IF o:IsJson()

      h := o:JsonBody()

      IF ValType( h ) != "H"

         RETURN iif( PCount() == 0, { => }, xDef )

      ENDIF

      HB_HCaseMatch( h, .F. )

      IF PCount() == 0

         RETURN hb_HClone( h )

      ENDIF

      RETURN hb_HGetDef( h, cKey, xDef )

   ENDIF

   h := o:FormBody()
   HB_HCaseMatch( h, .F. )

   IF PCount() == 0

      RETURN hb_HClone( h )

   ENDIF

RETURN hb_HGetDef( h, cKey, xDef )

FUNCTION UParam( cKey, xDef )

   LOCAL o      := HIX_GetRequest()
   LOCAL lDef   := ( PCount() >= 2 )
   LOCAL cLabel, hCopy

   IF PCount() == 0

      IF o == NIL

         RETURN { => }

      ENDIF

      hCopy := hb_HClone( o:hParam )
      HB_HCaseMatch( hCopy, .F. )
      RETURN hCopy

   ENDIF

   cLabel := iif( ValType( cKey ) == "N", hb_NToS( cKey ), cKey )

   IF ValType( cKey ) == "N"

      cKey := "_" + hb_NToS( cKey )

   ENDIF

   IF o != NIL

      HB_HCaseMatch( o:hParam, .F. )

      IF hb_HHasKey( o:hParam, cKey )

         RETURN o:hParam[ cKey ]

      ENDIF

      // v2.4.3 — fallback a querystring si la ruta no declara :cKey como
      // route param. Grid/paginación (?page=N, ?sort=col) pasaban invisibles
      // a controllers que usan UParam como accesor único. Portado de
      // lediz/enhance; UGet() sigue existiendo como accesor explícito.
      hCopy := o:QueryParamsAll()

      IF hb_IsHash( hCopy )

         HB_HCaseMatch( hCopy, .F. )

         IF hb_HHasKey( hCopy, cKey )

            RETURN hCopy[ cKey ]

         ENDIF

      ENDIF

   ENDIF

   IF lDef

      RETURN xDef

   ENDIF

   HIX_Throw( HIX_NewError( _( 'ERR_PARAM_NOT_FOUND', cLabel ), "Request", 400, "UParam" ) )

RETURN ""

FUNCTION UHeader( cKey, xDef )

   LOCAL o := HIX_GetRequest()

   hb_default( @xDef, "" )

RETURN iif( o != NIL, o:Header( cKey, xDef ), xDef )

FUNCTION UCookie( cKey, xDef )

   LOCAL o := HIX_GetRequest()

   hb_default( @xDef, "" )

RETURN iif( o != NIL, o:Cookie( cKey, xDef ), xDef )

FUNCTION UBody()

   LOCAL o := HIX_GetRequest()

RETURN iif( o != NIL, o:ReadBody(), "" )

FUNCTION UJson()

   LOCAL o := HIX_GetRequest()
   LOCAL x

   IF o == NIL ; RETURN NIL ; ENDIF

   x := o:JsonBody()

   // [A3.3.2] retornar NIL si fue un parse-error — body vacío sigue siendo {=>}
   IF o:lJsonError ; RETURN NIL ; ENDIF

RETURN x

FUNCTION UContentType()

   LOCAL o := HIX_GetRequest()

RETURN iif( o != NIL, o:ContentType(), "" )

// ------------------------------------------------------------
// REQUEST — STATE AND NEGOTIATION
// ------------------------------------------------------------

FUNCTION UIsPost()
RETURN Upper( UMethod() ) == "POST"

FUNCTION UIsGet()
RETURN Upper( UMethod() ) == "GET"

FUNCTION UIsAjax()

   LOCAL o := HIX_GetRequest()

RETURN iif( o != NIL, o:IsAjax(), .F. )

FUNCTION UIsHttps()

   LOCAL o := HIX_GetRequest()

RETURN iif( o != NIL, o:IsHttps(), .F. )

FUNCTION UScheme()

   LOCAL o := HIX_GetRequest()

RETURN iif( o != NIL, o:Scheme(), "http" )

FUNCTION UIsJson()

   LOCAL o := HIX_GetRequest()

RETURN iif( o != NIL, o:IsJson(), .F. )

FUNCTION UWantsJson()

   LOCAL o := HIX_GetRequest()

RETURN iif( o != NIL, HIX_WantsJson( o ), .F. )

FUNCTION UIP()

   LOCAL o := HIX_GetRequest()

RETURN iif( o != NIL, HIX_GetClientIP( o ), "" )

FUNCTION UHost()

   LOCAL o := HIX_GetRequest()

RETURN iif( o != NIL, o:RealHost(), "" )

FUNCTION UPort()

   LOCAL o := HIX_GetRequest()

RETURN iif( o != NIL, o:RealPort(), 0 )

FUNCTION UIsForm()

   LOCAL o := HIX_GetRequest()

RETURN iif( o != NIL, o:IsForm(), .F. )

FUNCTION UIsMultipart()

   LOCAL o := HIX_GetRequest()

RETURN iif( o != NIL, o:IsMultipart(), .F. )

FUNCTION UFiles()

   LOCAL o := HIX_GetRequest()

RETURN iif( o != NIL, o:MultipartFiles(), {} )

FUNCTION UContentLength()

   LOCAL o := HIX_GetRequest()

RETURN iif( o != NIL, o:ContentLength(), 0 )

FUNCTION URequest()
RETURN HIX_GetRequest()

// ------------------------------------------------------------
// RESPONSE — OUTPUTS (USend)
// ------------------------------------------------------------

// Base Response Function — acumula en buffer (no envia directamente)
FUNCTION USend( xData, nStatus, cMime, hExtra )

   LOCAL o    := HIX_GetRequest()
   LOCAL cOut

   hb_default( @nStatus, 200 )

   IF o == NIL

      RETURN NIL

   ENDIF

   IF cMime == NIL .OR. cMime == "html"

      IF ValType( xData ) == "H" .OR. ValType( xData ) == "A"

         cMime := "json"
      ELSEIF HIX_WantsJson( o )
         cMime := "json"
      ELSE
         hb_default( @cMime, "html" )

      ENDIF

   ENDIF

   cOut := iif( ValType( xData ) == "H" .OR. ValType( xData ) == "A", ;
      hb_jsonEncode( xData ), UStr( xData ) )
   HIX_SetStatus( nStatus )
   HIX_SetMime( cMime )

   IF ! Empty( hExtra )

      hb_HMerge( o:hExtraHeaders, hExtra )

   ENDIF

   HIX_Echo( cOut )

RETURN NIL

// Flush buffer — envia lo acumulado y resetea.
// Primer flush: inicia chunked stream (RespondStart + RespondChunk).
// Flushes posteriores: solo RespondChunk.
// El dispatcher llama RespondEnd() al terminar la ejecucion.
FUNCTION UFlush()

   LOCAL o := HIX_GetRequest()

   IF o == NIL .OR. o:lResponded .OR. Empty( o:cEchoBuffer )

      RETURN NIL

   ENDIF

   IF o:lStreaming

      o:RespondChunk( o:cEchoBuffer )
   ELSE
      o:RespondStart( o:cResponseMime, o:nResponseStatus )
      o:RespondChunk( o:cEchoBuffer )

   ENDIF

   o:cEchoBuffer := ""

RETURN NIL

// Send View response — must echo so the router sends a response
FUNCTION USendView( cView, ... )

   LOCAL cHtml := UView( cView, ... )

   IF ! Empty( cHtml )

      HIX_SetMime( "html" )
      HIX_Echo( cHtml )

   ENDIF

RETURN cHtml

// Send HTML Response
FUNCTION USendHtml( cHtml, nStatus )

   hb_default( @nStatus, 200 )
   USend( cHtml, nStatus, "html" )

RETURN NIL

// Send Plain Text Response
FUNCTION USendText( cText, nStatus )

   hb_default( @nStatus, 200 )
   USend( cText, nStatus, "text" )

RETURN NIL

// Send JSON Response
FUNCTION USendJson( xData, nStatus )

   hb_default( @nStatus, 200 )
   USend( xData, nStatus, "json" )

RETURN NIL

// Send 204 No Content Response
FUNCTION USendEmpty()

   LOCAL o := HIX_GetRequest()

   IF o != NIL

      o:Respond( "", 204, "html" )

   ENDIF

RETURN NIL

// Send Redirect Response
FUNCTION URedirect( cUrl, nStatus )

   LOCAL o := HIX_GetRequest()

   hb_default( @nStatus, 302 )

   IF o != NIL

      o:Redirect( cUrl, nStatus )

   ENDIF

RETURN NIL

// Send HTTP Error Response
FUNCTION USendError( nStatus, cDetail )

   LOCAL o := HIX_GetRequest()

   hb_default( @nStatus, 500 )
   hb_default( @cDetail, "" )

   IF o != NIL

      HIX_HttpError( o, nStatus, cDetail )

   ENDIF

RETURN NIL

// ------------------------------------------------------------
// RESPONSE — MODIFIERS
// ------------------------------------------------------------

// Set a Custom Response Header
FUNCTION USetHeader( cKey, cVal )

   LOCAL o := HIX_GetRequest()

   IF o != NIL

      o:hExtraHeaders[ cKey ] := cVal

   ENDIF

RETURN NIL

// Set a Response Cookie
FUNCTION USetCookie( cName, cVal, nMaxAge )

   LOCAL o := HIX_GetRequest()

   hb_default( @nMaxAge, 0 )

   IF o != NIL

      HIX_SetCookie( o, cName, cVal, nMaxAge )

   ENDIF

RETURN NIL

// ------------------------------------------------------------
// STREAMING (USendStream)
// ------------------------------------------------------------

// Start a Chunked Stream Response -- returns .T. if headers were flushed
// to the peer, .F. if the socket is already dead or no active request.
FUNCTION USendStreamStart( cMime, nStatus, hExtra )

   LOCAL o := HIX_GetRequest()

   hb_default( @cMime,   "html" )
   hb_default( @nStatus, 200 )
   hb_default( @hExtra,  { => } )

   IF o == NIL ; RETURN .F. ; ENDIF

RETURN o:RespondStart( cMime, nStatus, hExtra )

// Send a Single Chunk of Data -- returns .F. as soon as the peer is gone.
// Stream handlers MUST check the return so the worker frees itself: without
// a timeout (stream: true) an ignored .F. leaks the worker forever.
FUNCTION USendChunk( cData )

   LOCAL o := HIX_GetRequest()

   IF o == NIL ; RETURN .F. ; ENDIF

RETURN o:RespondChunk( cData )

// End the Stream Response -- returns .T./.F. as with the other stream
// helpers. A .F. here typically means the peer disconnected before the
// terminator chunk; the caller can safely ignore it at cleanup time.
FUNCTION USendStreamEnd()

   LOCAL o := HIX_GetRequest()

   IF o == NIL ; RETURN .F. ; ENDIF

RETURN o:RespondEnd()

// Non-destructive peer liveness check for stream handlers.
// Returns .T. if the peer is still connected, .F. if a FIN/RST has been
// observed on the socket. SSL sessions currently degrade to .T. (see
// THixIO:PeerAlive). Use as primary exit in SSE/long-poll loops.
FUNCTION UPeerAlive()

   LOCAL o := HIX_GetRequest()

   IF o == NIL ; RETURN .F. ; ENDIF

RETURN o:PeerAlive()

// ------------------------------------------------------------
// UTILITIES AND ENVIRONMENT
// ------------------------------------------------------------

// Get full config hash / section / scalar (thin wrapper over HIX_GetConfig).
FUNCTION UGetConfig( cSection, cKey )

   LOCAL nArgs := PCount()

   IF nArgs == 0 ; RETURN HIX_GetConfig() ; ENDIF

   IF nArgs == 1 ; RETURN HIX_GetConfig( cSection ) ; ENDIF

RETURN HIX_GetConfig( cSection, cKey )

// Get Current Environment (dev/prod). [F7] Default "prod" fail-closed.
FUNCTION UEnv()  ; RETURN UConfig( "app", "env", "prod" )
FUNCTION UProd() ; RETURN UConfig( "app", "env", "prod" )

// Check if Environment is Development
FUNCTION UIsDev()  ; RETURN UEnv() == "dev"
FUNCTION UIsProd() ; RETURN UEnv() == "prod"

// Get Configuration Value — defensive (returns xDef if section/key missing).
FUNCTION UConfig( cSection, cKey, xDef )

   LOCAL hCfg := HIX_GetConfig()

   IF ! hb_IsHash( hCfg ) .OR. ! hb_HHasKey( hCfg, cSection )

      RETURN xDef

   ENDIF

   IF ! hb_HHasKey( hCfg[ cSection ], cKey )

      RETURN xDef

   ENDIF

RETURN hCfg[ cSection ][ cKey ]

// Read a value from the middleware setup config (www/middlewares/config.json "setup" section).
// UMwConfig( "auth", "session_user_key" )  -> "_auth_user"
FUNCTION UMwConfig( cSection, cKey, xDef )
RETURN HIX_MwConfig( cSection, cKey, xDef )

// Get Current Timestamp in String Format
FUNCTION UNow()
RETURN hb_TToS( hb_DateTime() )

// Direct Echo to Buffer
FUNCTION UEcho( ... )  ; RETURN HIX_Echo( ... )
FUNCTION UWrite( ... ) ; RETURN HIX_Echo( ... )

// Set MIME for buffer output — alias (json, html, text...) or full MIME type
FUNCTION USetMime( cMime )

   hb_default( @cMime, "html" )
   HIX_SetMime( cMime )

RETURN NIL

// Get current buffer MIME
FUNCTION UGetMime()
RETURN HIX_GetMime()

// Set HTTP status for buffer output
FUNCTION USetStatus( nStatus )

   hb_default( @nStatus, 200 )
   HIX_SetStatus( nStatus )

RETURN NIL


// ------------------------------------------------------------
// CONTEXT — SESSION AND JWT (via HIX_GetContext)
// ------------------------------------------------------------

// USession()        -> THixSessionProxy (Set/Get/Save/Destroy) — works in .prg sub-threads
// USession(cKey)    -> value for key, NIL if not found
// USession(cKey, x) -> value for key, x as default
FUNCTION USession( cKey, xDef )

   IF PCount() == 0

      RETURN THixSessionProxy():New( UContext() )

   ENDIF

RETURN HIX_Session( cKey, xDef )

// USessionRotate() — rotate SID after login to prevent session fixation (A1.19).
// Call after a successful authentication before USession():Save().
FUNCTION USessionRotate()

   LOCAL oCtx := UContext()

   IF oCtx != NIL ; HIX_SessionRotate( oCtx ) ; ENDIF

RETURN NIL

// UJwt()        -> full JWT payload hash
// UJwt(cKey)    -> claim value, NIL if not found
// UJwt(cKey, x) -> claim value, x as default
FUNCTION UJwt( cKey, xDef )
RETURN HIX_JwtPayload( cKey, xDef )

// UAuthUser()         -> full authenticated user hash (set by auth middleware), or NIL
// UAuthUser( cKey )   -> single field value, NIL if not found
// UAuthUser( cKey, x) -> single field value, x as default
FUNCTION UAuthUser( cKey, xDef )

   LOCAL oReq  := URequest()
   LOCAL hUser := iif( oReq != NIL, hb_HGetDef( oReq:hData, "user", NIL ), NIL )

   IF PCount() == 0

      RETURN hUser

   ENDIF

RETURN hb_HGetDef( iif( ValType( hUser ) == "H", hUser, { => } ), cKey, xDef )


// UHasScope( cScope ) -> .T. if the current JWT carries the given scope token.
// cScope is a single space-separated token, e.g. "read:products".
// Returns .F. if no JWT is present.
FUNCTION UHasScope( cScope )

   LOCAL hJwt, cGranted, aGranted

   hJwt := HIX_JwtPayload()

   IF ValType( hJwt ) != "H"

      RETURN .F.

   ENDIF

   cGranted := AllTrim( hb_HGetDef( hJwt, "scope", "" ) )

   IF Empty( cGranted )

      RETURN .F.

   ENDIF

   aGranted := hb_ATokens( cGranted, " " )

RETURN AScan( aGranted, {| s | s == AllTrim( cScope ) } ) > 0

// ------------------------------------------------------------
// VIEW / PATH UTILITIES
// ------------------------------------------------------------

// URoot() -> configured web root folder name (e.g. "www")
FUNCTION URoot()
RETURN HIX_GetRoot()

// URootPath() -> absolute filesystem path to web root, with trailing separator
FUNCTION URootPath()
RETURN HIX_GetRootAbsolute()

// UErrorPage(oError) -> renders oError as HTML page and sends it as response
FUNCTION UErrorPage( oError )

   LOCAL cHtml := HIX_ErrorSys( oError )
   LOCAL o     := HIX_GetRequest()

   IF o != NIL

      o:Respond( cHtml, 500, "html" )

   ENDIF

RETURN NIL

// -----------------------------------------------------------
// HIX_CloseDbfAreas( [lForce] )
// Cierra todas las areas DBF abiertas en el hilo actual si la
// configuracion [app] auto_close_dbf esta activa (o si lForce=.T.).
// Si [app] auto_close_dbf_log esta activo, escribe en log la
// lista de aliases que quedaron abiertos antes del cierre.
// Uso interno: llamado por el router/dispatcher al terminar la
// ejecucion de una request. Uso publico: se puede invocar desde
// controllers para liberar antes del cierre automatico.
// -----------------------------------------------------------
FUNCTION HIX_CloseDbfAreas( lForce )

   LOCAL lEnabled, lLog, oError
   LOCAL nSaved, nSel, cAlias, cList

   hb_default( @lForce, .F. )

   lEnabled := lForce .OR. UConfig( 'app', 'auto_close_dbf', .F. )

   IF ! lEnabled

      RETURN .F.

   ENDIF

   lLog  := UConfig( 'app', 'auto_close_dbf_log', .F. )
   cList := ''

   TRY

      IF lLog

         nSaved := Select()

         FOR nSel := 1 TO 65535

            cAlias := Alias( nSel )

            IF Empty( cAlias )

               EXIT

            ENDIF

            cList += iif( Empty( cList ), '', ',' ) + cAlias

         NEXT

         IF nSaved > 0

            dbSelectArea( nSaved )

         ENDIF

         IF ! Empty( cList )

            lw( 'auto-close dbf aliases: ' + cList )

         ENDIF

      ENDIF

      dbCloseAll()
   CATCH oError
      le( 'HIX_CloseDbfAreas error: ' + oError:description )
      RETURN .F.

   END

RETURN .T.

// -----------------------------------------------------------
// [A2.12] HIX_TimeoutSec — convierte ms a segundos (double) con
// floor de 1 ms para hb_mutexSubscribe. Evita que un timeout=0
// se interprete como "bloqueante indefinido" (subscribe con
// timeout NIL o <=0 espera hasta la señal, sin timeout real).
// Uso: hb_mutexSubscribe( hMx, HIX_TimeoutSec( nMs ) ).
// -----------------------------------------------------------
FUNCTION HIX_TimeoutSec( nMs )

   IF nMs == NIL .OR. nMs <= 0

      RETURN 0.001

   ENDIF

RETURN nMs / 1000.0

// -----------------------------------------------------------
// [A3.1.7] HIX_PathNormalize — normalización canónica de path HTTP.
// Backslash→slash, colapsa dobles barras, garantiza / inicial.
// Usada en router (antes del match) y dispatcher (antes del
// traversal-check) para que ambas vean el mismo path.
// -----------------------------------------------------------
FUNCTION HIX_PathNormalize( cPath )

   IF ValType( cPath ) != "C"
      RETURN "/"
   ENDIF

   cPath := StrTran( cPath, "\", "/" )

   DO WHILE "//" $ cPath
      cPath := StrTran( cPath, "//", "/" )
   ENDDO

   IF Empty( cPath ) .OR. Left( cPath, 1 ) != "/"
      cPath := "/" + cPath
   ENDIF

RETURN cPath

// --------------------------------------------------------------- //
// [A4.14] HIX_ConstantEq — comparación de strings en tiempo constante.
// Shared helper extraído de hix_jwt.prg (_HixConstantEq) y
// hix_token.prg (_HixTokenConstantEq), que eran copias idénticas.
// Itera toda la longitud sin cortocircuito para evitar timing oracle
// en firmas HMAC (A1.07, A1.08). Early-exit si longitudes difieren
// (A3.5.2) — firmas de distinto largo no son válidas por definición.
// --------------------------------------------------------------- //
FUNCTION HIX_ConstantEq( cA, cB )

   LOCAL nLen, nDiff, nX

   IF Len( cA ) != Len( cB )
      RETURN .F.
   ENDIF

   nLen  := Len( cA )
   nDiff := 0

   FOR nX := 1 TO nLen

      nDiff := hb_BitOr( nDiff, ;
         hb_BitXor( Asc( SubStr( cA, nX, 1 ) ), ;
                    Asc( SubStr( cB, nX, 1 ) ) ) )

   NEXT

RETURN nDiff == 0

