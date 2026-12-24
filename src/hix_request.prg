/*-----------------------------------------------------------
  File ......: hix_request.prg
  Author.....: Carles Aubia Floresvi (Charly 9000)
  Created....: 2026-04-23
  Description: THixRequest — HTTP request parser (headers, body, multipart,
               query string, cookies).
  License....: This Source Code Form is subject to the terms of the
               Mozilla Public License, v. 2.0. (https://mozilla.org/MPL/2.0/).
               Copyright (c) 2026 Carles Aubia Floresví - HIX Server Project
 -----------------------------------------------------------*/
#DEFINE HIX_LOG_MODULE HIX_MOD_REQUEST

#INCLUDE "hix_logger.ch"

// Request activo en el hilo actual (accesible desde PRG/HRB via HIX_GetRequest)
THREAD STATIC s_oCurrentReq := NIL

// [A14] Override para tests: si NIL se usa UConfig("server","ssl"); si
// .T./.F. se fuerza. HIX_IsHttpsServer() lee este flag.
STATIC s_xHttpsOverride := NIL

CLASS THixRequest

   // Canal de IO (lectura y escritura)
   DATA oIO
   DATA cIP

   // Request line
   DATA cMethod    INIT ""
   DATA cPath      INIT ""
   DATA cQuery     INIT ""
   DATA cProtocol  INIT ""

   // Headers y body
   DATA hParam        INIT { => }  // route params (:id, :id!)
   DATA hHeaders      INIT { => }
   DATA cBody         INIT NIL    // NIL = no leído aún
   DATA cBodyPre      INIT ""     // bytes del body pre-leídos con los headers
   DATA xJsonBody     INIT NIL    // NIL = no parseado aún
   DATA lJsonError    INIT .F.   // [A3.3.2] .T. si el último JsonBody fue parse-error
   DATA hFormBody     INIT NIL    // NIL = no parseado aún
   DATA hQueryParams  INIT NIL    // NIL = no parseado aún
   DATA hCookies      INIT NIL    // NIL = no parseado aún
   DATA aMultipart    INIT NIL    // NIL = no parseado aún

   // Keep-alive derivado de los headers
   DATA lKeepAlive    INIT .F.

   // Modo streaming chunked activo
   DATA lStreaming     INIT .F.

   // Marca persistente: este request pasó por RespondStart en algún momento.
   // Se pone a .T. la primera vez y NO se resetea en RespondEnd, así el worker
   // HTTP puede excluir su duración del bucket req_ms_avg (que es HTTP no-stream)
   // y contabilizarla en stream_ms_avg al finalizar.
   DATA lWasStream     INIT .F.

   // Modo proxied: resolver cIP desde X-Forwarded-For / X-Real-IP
   DATA lProxied      INIT .F.

   // Marca que la respuesta ya fue enviada (evita doble Respond desde PRG dinámico)
   DATA lResponded    INIT .F.

   // [D7] Mutex que protege el check+set de lResponded. Sin el, dos hilos
   // (ej. worker principal + handler zombi detach-eado tras 504) podian
   // pasar ambos el guard IF ::lResponded y escribir dos respuestas en
   // la misma conexion keep-alive. Se crea en New(); si el objeto se
   // instancia sin New() (tests, factorias), _TryAcquireResponse hace
   // check+set sin lock como fallback de seguridad.
   DATA oRespMutex    INIT NIL

   // [D8] Mutex que protege las operaciones sobre cEchoBuffer. El buffer
   // es una string mutada por concatenacion (+=) desde HIX_Echo. Si el
   // hijo zombie sigue vivo tras un 504 y sigue llamando HIX_Echo, el
   // padre que lee/flushea desde el worker colisiona con el hijo sobre
   // la misma referencia -> escrituras perdidas. Se crea en New(); las
   // factorias que instancian THixRequest sin New() caen al fallback
   // single-thread (lock saltado).
   DATA oEchoMutex    INIT NIL

   // Buffer de salida acumulado por U*/HIX_Echo* (estado compartido entre hilos via referencia)
   DATA cEchoBuffer     INIT ""
   DATA cResponseMime   INIT "html"
   DATA nResponseStatus INIT 200

   // Datos resueltos del proxy inverso (sólo si lProxied y proxy de confianza)
   DATA cRealClientIP  INIT ""   // IP real del cliente
   DATA cProtoScheme   INIT ""   // "http" | "https"
   DATA cFwdHost       INIT ""   // Host original
   DATA cFwdPort       INIT ""   // Puerto original

   // Cabeceras extra para fusionar en cada Respond() — usado por MW (ej. CORS, Session)
   DATA hExtraHeaders INIT { => }

   // Datos de middleware accesibles desde controladores .prg (cross-thread via oReq)
   DATA hData         INIT { => }

   // Error de lectura: HIX_REQ_ERR_NONE | HIX_REQ_ERR_CLOSED | HIX_REQ_ERR_BADREQ
   DATA nReadError    INIT HIX_REQ_ERR_NONE

   METHOD New( oIO, cIP )
   METHOD Read( nTimeout )                    // Paso 1: leer oIO → parsea request line + headers
   METHOD ReadBody()                          // Paso 2: leer body raw (lazy, según Content-Length)
   METHOD JsonBody()                          // Body parseado como JSON → hash/array (lazy)
   METHOD FormBody()                          // Body parseado como form-urlencoded → hash (lazy)
   METHOD ContentType()                       // Valor del header Content-Type (lowercase)
   METHOD IsJson()                            // Content-Type es application/json
   METHOD IsForm()                            // Content-Type es application/x-www-form-urlencoded
   METHOD IsMultipart()                       // Content-Type es multipart/form-data
   METHOD MultipartBoundary()                 // Extrae boundary del Content-Type
   METHOD MultipartFiles()                    // Array de partes multipart (lazy, cacheado)
   METHOD Respond( xData, nStatus, cMime, hExtra )    // Atajo: envía respuesta HTTP
   METHOD Redirect( cUrl, nStatus )                   // Redirección HTTP 301/302 (AJAX-aware)
   METHOD IsAjax()                                    // .T. si X-Requested-With: XMLHttpRequest
   METHOD RespondStart( cMime, nStatus, hExtra )      // Inicia streaming chunked (envía headers)
   METHOD RespondChunk( cData )                       // Envía un trozo de datos
   METHOD RespondEnd()                                // Finaliza streaming (chunk 0\r\n\r\n)
   METHOD RespondStream( cMime, bBlock, nStatus, hExtra ) // RespondStart + bBlock(Self) + RespondEnd
   METHOD PeerAlive() INLINE iif( ::oIO == NIL, .F., ::oIO:PeerAlive() )
   METHOD Header( cKey, xDef )                // Acceso normalizado a headers
   METHOD QueryParam( cKey, xDef )            // Acceso lazy a query string (URL-decoded)
   METHOD QueryParamsAll()                    // Hash completo de query params (lazy parse)
   METHOD Cookie( cName, xDef )               // Acceso lazy a cookies (Cookie: header)
   METHOD ContentLength()
   METHOD Scheme()      // "https" | "http" — desde Forwarded / X-Forwarded-Proto
   METHOD IsHttps()     // .T. si Scheme() == "https"
   METHOD RealHost()    // Host original — Forwarded host= / X-Forwarded-Host / Host:
   METHOD RealPort()    // Puerto original — Forwarded port= / X-Forwarded-Port
   METHOD RealIP()      // IP real respetando trusted proxy (vs cIP que es siempre TCP)
   METHOD _TryAcquireResponse()               // [D7] check+set atomico de lResponded
   METHOD EchoAppend( cData )                 // [D18] append atomico al cEchoBuffer
   METHOD EchoTakeAndClear()                  // [D18] take+clear atomico del cEchoBuffer
   METHOD EchoReset()                         // [D18] clear atomico del cEchoBuffer

ENDCLASS

// ------------------------------------------------------------
METHOD New( oIO, cIP, lProxied ) CLASS THixRequest

   hb_default( @lProxied, .F. )
   ::oIO        := oIO
   ::cIP        := cIP
   ::lProxied   := lProxied
   ::oRespMutex := hb_mutexCreate()   // [D7]
   ::oEchoMutex := hb_mutexCreate()   // [D18]
   HB_HCaseMatch( ::hParam,   .F. )
   HB_HCaseMatch( ::hHeaders, .F. )
   HB_HCaseMatch( ::hData, .F. )

RETURN Self

// ------------------------------------------------------------
// Read — lee del canal IO y parsea request line + headers.
// Devuelve .F. si el canal falla o la request line es inválida.
// ------------------------------------------------------------
METHOD Read( nTimeout ) CLASS THixRequest

   LOCAL cRaw, nEnd, cFirstLine, aParts, nQ, nCRLF2
   LOCAL aLines, cLine, nPos, nStart, cConn
   LOCAL cFwd, cReal, cFwdHeader, hFwd, aFwd, cCandidate, cProto
   LOCAL hSeenSingle, cHdrKey, cHdrVal, cTE, cCL, nParsedLen

   // [2.7.0] nTimeout opcional — el worker lo cachea de pool_http.read_timeout_ms
   // y lo pasa. Si no se pasa (callers antiguos o tests), ReadHeaders usa su
   // default HIX_DEFAULT_READ_TIMEOUT.
   cRaw := ::oIO:ReadHeaders( nTimeout )

   IF cRaw == NIL

      // [D14] Distinguir header-flood de cierre/timeout. ReadHeaders marca
      // lHeadersOverflow cuando acumuló >= HIX_MAX_HEADER_SIZE sin encontrar
      // CRLFCRLF. El worker promueve este error a 431; CLOSED sigue cerrando
      // silenciosamente (no hay nadie al otro lado a quien contestar).
      IF ::oIO:lHeadersOverflow
         ::nReadError := HIX_REQ_ERR_HEADERS_TOOLARGE
      ELSE
         ::nReadError := HIX_REQ_ERR_CLOSED
      ENDIF
      RETURN .F.

   ENDIF

   HIX_Metric( HIXM_BYTES_IN, Len( cRaw ) )

   // ---- Request line ----
   nEnd := At( HIX_CRLF, cRaw )

   IF nEnd == 0 ; nEnd := At( Chr( 10 ), cRaw ) ; ENDIF

   IF nEnd == 0 ; RETURN .F. ; ENDIF

   cFirstLine := Left( cRaw, nEnd - 1 )
   aParts     := hb_ATokens( AllTrim( cFirstLine ), " " )

   // [D15] RFC 9112 §3: request-line = method SP request-target SP HTTP-version.
   // Exactamente 3 tokens. Más de 3 implica espacios internos (smuggling vector
   // o cliente roto); menos de 3 ya se rechazaba. Any !=3 → 400.
   IF Len( aParts ) != 3

      lw( "D15: malformed request line, parts=" + hb_NToS( Len( aParts ) ) )
      ::nReadError := HIX_REQ_ERR_BADREQ
      RETURN .F.

   ENDIF

   ::cMethod   := Upper( AllTrim( aParts[ 1 ] ) )
   ::cPath     := AllTrim( aParts[ 2 ] )
   ::cProtocol := Upper( AllTrim( aParts[ 3 ] ) )

   // [D15] Método debe ser un token RFC 7230. Rechaza "GET\x00",
   // "GET\x7F", "GET POST" (que ya se cortó arriba por len != 3)
   // y métodos con control chars inyectados.
   IF ! _HixIsHttpToken( ::cMethod )
      lw( "D15: non-token HTTP method rejected" )
      ::nReadError := HIX_REQ_ERR_BADREQ
      RETURN .F.
   ENDIF

   // [D15] Versión HTTP: solo 1.0 y 1.1.
   IF ! _HixIsValidHttpVersion( ::cProtocol )
      lw( "D15: unsupported HTTP version: " + Left( ::cProtocol, 32 ) )
      ::nReadError := HIX_REQ_ERR_BADREQ
      RETURN .F.
   ENDIF

   nQ := At( "?", ::cPath )

   IF nQ > 0

      ::cQuery := SubStr( ::cPath, nQ + 1 )
      ::cPath  := Left( ::cPath, nQ - 1 )

   ENDIF

   // ---- Headers ----
   nStart := At( HIX_CRLF, cRaw )

   IF nStart > 0

      aLines      := hb_ATokens( SubStr( cRaw, nStart + 2 ), Chr( 10 ) )
      hSeenSingle := { => }   // F1: tracking de cabeceras single-value

      FOR EACH cLine IN aLines

         cLine := StrTran( cLine, Chr( 13 ), "" )

         IF Empty( cLine )

            EXIT

         ENDIF

         nPos  := At( ":", cLine )

         IF nPos > 0

            // [D15] RFC 9112 §5.1: espacio entre field-name y ":" DEBE
            // rechazarse con 400. Vector clásico de smuggling (algunos
            // proxies normalizan "Host : x" como "Host: x", otros no).
            // nPos-1 == último char del name; si es espacio → malformado.
            IF nPos > 1 .AND. SubStr( cLine, nPos - 1, 1 ) == " "
               lw( "D15: whitespace before header colon" )
               ::nReadError := HIX_REQ_ERR_BADREQ
               ::lKeepAlive := .F.
               RETURN .F.
            ENDIF

            cHdrKey := Lower( AllTrim( Left( cLine, nPos - 1 ) ) )
            cHdrVal := AllTrim( SubStr( cLine, nPos + 1 ) )

            // [D15] Nombre de header debe ser token no vacío. Rechaza
            // ": val" (nombre vacío), "fo o: val" (interno con espacio
            // ya atrapado arriba), control chars y símbolos fuera de
            // tchar. Protege parsers down-stream y la whitelist single-value.
            IF ! _HixIsHttpToken( cHdrKey )
               lw( "D15: non-token header name rejected: " + Left( cHdrKey, 32 ) )
               ::nReadError := HIX_REQ_ERR_BADREQ
               ::lKeepAlive := .F.
               RETURN .F.
            ENDIF

            // Claim 3 / F1 + [D16] — RFC 9112 §6.1: rechazar duplicados en
            // cabeceras single-value. Smuggling vector clásico; zero tolerance
            // aunque los valores coincidan. D16 amplía el set para cerrar
            // vectores de envenenamiento de identidad/sesión (authorization,
            // cookie) y de framing (content-type).
            IF cHdrKey == "content-length"    .OR. ;
               cHdrKey == "transfer-encoding" .OR. ;
               cHdrKey == "host"              .OR. ;
               cHdrKey == "authorization"     .OR. ;
               cHdrKey == "cookie"            .OR. ;
               cHdrKey == "content-type"

               IF hb_HHasKey( hSeenSingle, cHdrKey )
                  lw( _( "REQ_DUP_HEADER", cHdrKey ) )
                  ::nReadError := HIX_REQ_ERR_BADREQ
                  ::lKeepAlive := .F.
                  RETURN .F.
               ENDIF
               hSeenSingle[ cHdrKey ] := .T.

               // F2 — Content-Length no puede llevar coma (lista de
               // valores) aunque sean iguales. "10, 10" es un vector
               // conocido que algunos parsers aceptan.
               IF cHdrKey == "content-length" .AND. "," $ cHdrVal
                  lw( _( "REQ_INVALID_CONTENT_LENGTH", cHdrVal ) )
                  ::nReadError := HIX_REQ_ERR_BADREQ
                  ::lKeepAlive := .F.
                  RETURN .F.
               ENDIF

            ENDIF

            // [D16] Para cabeceras *no* single-value, combinar duplicados
            // con ", " (RFC 7230 §3.2.2). Mantener el silent-overwrite
            // dejaba al parser down-stream ver solo la última copia,
            // mientras un proxy upstream podía ver la primera — vector
            // de divergencia. Combinar es la lectura canónica del RFC
            // y evita la divergencia sin romper clientes legítimos.
            IF hb_HHasKey( ::hHeaders, cHdrKey )
               ::hHeaders[ cHdrKey ] += ", " + cHdrVal
            ELSE
               ::hHeaders[ cHdrKey ] := cHdrVal
            ENDIF

         ENDIF

      NEXT

   ENDIF

   // Claim 3 / F2-F3 — HTTP framing strict (RFC 9112 §6.1).
   cTE := AllTrim( hb_HGetDef( ::hHeaders, "transfer-encoding", "" ) )
   cCL := iif( hb_HHasKey( ::hHeaders, "content-length" ), ::hHeaders[ "content-length" ], NIL )

   // F3 defense-in-depth — Transfer-Encoding + Content-Length es ambigüedad
   // garantizada (smuggling clásico). Rechazar antes de inspeccionar TE.
   IF ! Empty( cTE ) .AND. cCL != NIL
      lw( _( "REQ_TE_AND_CL_CONFLICT" ) )
      ::nReadError := HIX_REQ_ERR_BADREQ
      ::lKeepAlive := .F.
      RETURN .F.
   ENDIF

   // F3 — HIX no decodifica chunked ni acepta ningún TE de entrada en v1.
   // RFC 9112 deprecó "identity"; cualquier otro valor requiere parser
   // del protocolo que no tenemos. Responder 501.
   IF ! Empty( cTE )
      lw( _( "REQ_TE_UNSUPPORTED" ) + ": " + cTE )
      ::nReadError := HIX_REQ_ERR_TE_UNSUPPORTED
      ::lKeepAlive := .F.
      RETURN .F.
   ENDIF

   // F2 — validar Content-Length estricto (solo [0-9]+). Val() aceptaba
   // hex, signos, whitespace interno — todos inputs que divergen entre
   // parsers y habilitan smuggling.
   IF cCL != NIL
      nParsedLen := _HixParseContentLength( cCL )
      IF nParsedLen == -1
         lw( _( "REQ_INVALID_CONTENT_LENGTH", cCL ) )
         ::nReadError := HIX_REQ_ERR_BADREQ
         ::lKeepAlive := .F.
         RETURN .F.
      ELSEIF nParsedLen == -2
         // Oversized — el worker ya tiene rama 413. Reutilizamos.
         ::nReadError := HIX_REQ_ERR_TOOLARGE
         ::lKeepAlive := .F.
         RETURN .F.
      ENDIF
   ENDIF

   // ---- Keep-alive ----
   cConn := Lower( hb_HGetDef( ::hHeaders, "connection", "" ) )

   IF ::cProtocol == "HTTP/1.1"

      ::lKeepAlive := ( cConn != "close" )
   ELSE
      ::lKeepAlive := ( cConn == "keep-alive" )

   ENDIF

   // v2.4.3 — seed scheme from transport; proxy headers only override below.
   // Without this, a direct TLS request leaves cProtoScheme empty and the
   // "Secure" cookie flag never fires in HIX_SetCookie().
   ::cProtoScheme := iif( ::oIO != NIL .AND. ::oIO:lUseSSL, "https", "http" )

   IF ::lProxied .AND. HIX_IsTrustedProxy( ::cIP )

      // RFC 7239 Forwarded: tiene precedencia sobre X-Forwarded-*
      cFwdHeader := hb_HGetDef( ::hHeaders, "forwarded", "" )

      IF ! Empty( cFwdHeader )

         hFwd := HIX_ParseForwarded( cFwdHeader )

         // [H1] Validar formato de IP antes de confiar. Un proxy mal
         // configurado puede inyectar "attacker';DROP;--" en Forwarded: for=
         // y acabar en access log, rate limiter o SQL downstream. Si el valor
         // no parsea como IPv4/IPv6, dejamos cRealClientIP vacío y RealIP()
         // cae al peer TCP (::cIP, que sí es fiable: viene del socket).
         IF hb_HHasKey( hFwd, "for"   ) .AND. _HixIsValidIp( hFwd[ "for" ] )
            ::cRealClientIP := hFwd[ "for" ]
         ENDIF

         IF hb_HHasKey( hFwd, "proto" ) ; ::cProtoScheme  := hFwd[ "proto" ] ; ENDIF

         IF hb_HHasKey( hFwd, "host"  ) ; ::cFwdHost      := hFwd[ "host"  ] ; ENDIF

         IF hb_HHasKey( hFwd, "port"  ) ; ::cFwdPort      := hFwd[ "port"  ] ; ENDIF

      ELSE
         // Fallback: X-Forwarded-For — tomar primera IP no-proxy de la cadena
         cFwd := hb_HGetDef( ::hHeaders, "x-forwarded-for", "" )

         IF ! Empty( cFwd )

            aFwd := hb_ATokens( cFwd, "," )

            FOR EACH cCandidate IN aFwd

               cCandidate := AllTrim( cCandidate )

               // [H1] Saltar entradas con formato IP inválido
               IF ! _HixIsValidIp( cCandidate ) ; LOOP ; ENDIF

               IF ! HIX_IsTrustedProxy( cCandidate )

                  ::cRealClientIP := cCandidate
                  EXIT

               ENDIF

            NEXT

            // [H1] Si cRealClientIP sigue vacío tras el filtrado, probamos el
            // primero de la cadena pero solo si es una IP válida.
            IF Empty( ::cRealClientIP ) .AND. _HixIsValidIp( AllTrim( aFwd[ 1 ] ) )

               ::cRealClientIP := AllTrim( aFwd[ 1 ] )

            ENDIF

         ELSE
            cReal := AllTrim( hb_HGetDef( ::hHeaders, "x-real-ip", "" ) )

            // [H1] Validar X-Real-IP antes de confiar
            IF ! Empty( cReal ) .AND. _HixIsValidIp( cReal )
               ::cRealClientIP := cReal
            ENDIF

         ENDIF

         // v2.4.3 — only override transport-seeded scheme when header present.
         cProto := AllTrim( hb_HGetDef( ::hHeaders, "x-forwarded-proto", "" ) )
         IF ! Empty( cProto ) ; ::cProtoScheme := cProto ; ENDIF
         ::cFwdHost     := AllTrim( hb_HGetDef( ::hHeaders, "x-forwarded-host",  "" ) )
         ::cFwdPort     := AllTrim( hb_HGetDef( ::hHeaders, "x-forwarded-port",  "" ) )

      ENDIF

   ENDIF

   // Extraer bytes del body que llegaron pegados a los headers (chunk unico)
   nCRLF2 := At( HIX_CRLF + HIX_CRLF, cRaw )

   IF nCRLF2 > 0

      ::cBodyPre := SubStr( cRaw, nCRLF2 + 4 )

   ENDIF

   // [E16] sanitizar campos attacker-controlled antes de logearlos.
   // Un atacante que envia "GET /foo%0d%0a INJ HTTP/1.1" dejaria la
   // secuencia CR/LF en ::cPath; sin sanitize forja lineas de log.
   ld( "REQ " + HIX_LogSanitize( ::cMethod, 16 ) + " " + ;
                HIX_LogSanitize( ::cPath, 256 ) + " [" + ;
                HIX_LogSanitize( ::cIP, 64 ) + "]" )

RETURN .T.

// ------------------------------------------------------------
// ReadBody — lee el body del canal según Content-Length.
// Idempotente: si ya se leyó, devuelve el valor cacheado.
// ------------------------------------------------------------
METHOD ReadBody() CLASS THixRequest

   LOCAL nLen, cData, nRemain, cMore

   IF ::cBody != NIL

      RETURN ::cBody

   ENDIF

   nLen := ::ContentLength()

   IF nLen <= 0

      ::cBody := ""
      RETURN ::cBody

   ENDIF

   // [A2.11] Sumar cBodyPre al bound: los bytes ya leídos con los
   // headers cuentan hacia el total en memoria. Aunque en la impl
   // actual Len(cBodyPre) <= 1023 (recv de 1024 en ReadHeaders), el
   // chequeo defensivo evita bypass si el buffer inicial crece en el
   // futuro.
   IF nLen + Len( ::cBodyPre ) > HIX_MAX_BODY_SIZE

      lw( _( "REQ_BODY_TOO_LARGE", hb_ntos( nLen + Len( ::cBodyPre ) ) ) )
      // Drenar el body oversized y cerrar keep-alive.
      // Sin drenar, proxies como Cloudflare Tunnel se quedan bloqueados
      // subiendo bytes hacia un origen que ya respondió — el fetch del
      // cliente cuelga esperando la respuesta que el proxy no libera
      // hasta que la request esté completa. Descartar los bytes restantes
      // (Content-Length menos los ya pre-leídos con los headers) hace
      // que la transacción HTTP quede bien formada.
      ::oIO:Drain( nLen - Len( ::cBodyPre ) )
      ::nReadError := HIX_REQ_ERR_TOOLARGE
      ::lKeepAlive := .F.
      ::cBody      := ""
      RETURN ::cBody

   ENDIF

   // Usar bytes pre-leídos junto con los headers (requests pequeños en un solo recv)
   cData   := ::cBodyPre
   nRemain := nLen - Len( cData )

   IF nRemain > 0

      // Bucle de lectura hasta completar Content-Length — Read() puede
      // devolver menos bytes que los solicitados (TCP fragmentation,
      // backpressure del cliente). Solo salimos si Read() retorna NIL o
      // "", que indican EOF/cierre del peer.
      DO WHILE nRemain > 0
         cMore := ::oIO:Read( nRemain )
         // NO usar Empty() — Space(N) matchea Empty pero son N bytes
         // legítimos del body. Solo NIL/"" indica EOF del peer.
         IF cMore == NIL .OR. Len( cMore ) == 0
            EXIT
         ENDIF
         cData   += cMore
         nRemain := nLen - Len( cData )
      ENDDO

      // Claim 3 / F4 — cuerpo truncado: peer cerró antes de enviar los
      // bytes anunciados. Cerramos keep-alive para no corromper el
      // siguiente request en el socket. RFC 9112 §6.1.
      // [D12] Descartar los bytes parciales: antes se devolvían al
      // handler via ::cBody, que podía parsear un JSON a medio llegar o
      // leer un multipart cortado. Ahora cBody queda vacío + nReadError
      // flagged; el worker rechaza con 400 antes del dispatch y los
      // handlers que lleguen por otra vía (UJson/UPost lazy) ven "".
      IF Len( cData ) < nLen
         lw( _( "REQ_BODY_TRUNCATED", hb_ntos( Len( cData ) ), hb_ntos( nLen ) ) )
         ::nReadError := HIX_REQ_ERR_TRUNCATED
         ::lKeepAlive := .F.
         cData        := ""
      ENDIF
   ELSEIF nRemain < 0
      cData := Left( cData, nLen )

   ENDIF

   ::cBody := cData

   IF ! Empty( ::cBody )

      HIX_Metric( HIXM_BYTES_IN, Len( ::cBody ) )

   ENDIF

RETURN ::cBody

// ------------------------------------------------------------
// Respond — envía una respuesta HTTP usando este canal.
// Elimina la necesidad de PRIVATE hHIXConn/lHIXKeepAlive.
// ------------------------------------------------------------
METHOD Respond( xData, nStatus, cMime, hExtra ) CLASS THixRequest

   LOCAL hMerged, cValType, xTmp

   // [D7] check+set atomico. Antes: dos hilos (worker + zombie tras 504)
   // podian ambos superar IF ::lResponded y escribir dos respuestas en
   // la misma conexion. Ahora solo uno gana el acquire; el otro bail-ea.
   IF ! ::_TryAcquireResponse()
      lw( "THixRequest:Respond doble — ignorado (D7)" )
      RETURN .F.
   ENDIF

   hb_default( @nStatus, 200  )
   hb_default( @hExtra,  { => } )
   // hb_default( @cMime,  UGetMime() )  // Charly hem de implementar el mime

   IF cMime == NIL

      cValType := ValType( xData )

      IF cValType == "H" .OR. cValType == "A"

         cMime := "json"
      ELSEIF HIX_WantsJson( Self )
         cMime := "json"
      ELSE
         cMime := "html"

      ENDIF

   ENDIF

   IF ! Empty( ::hExtraHeaders )

      hMerged := hb_HClone( ::hExtraHeaders )
      hb_HMerge( hMerged, hExtra )
      hExtra := hMerged

   ENDIF

   // [D7] ::lResponded ya fue a .T. dentro de _TryAcquireResponse.
   ::nResponseStatus  := nStatus

   // [H16] RealIP() unifica: H1 ya valida el formato, y rate-limiter usa
   // la misma vía. Si el valor del proxy era basura, RealIP() cae a ::cIP.
   HIX_AccessLog( ::RealIP(), ::cMethod, ::cPath, ::cProtocol, nStatus )

RETURN HIX_ResponseRaw( ::oIO, xData, cMime, nStatus, ::lKeepAlive, hExtra )

METHOD Redirect( cUrl, nStatus ) CLASS THixRequest

   hb_default( @nStatus, 302 )

   IF ::IsAjax()

      ::Respond( { "redirect" => cUrl } )
   ELSE
      ::Respond( "", nStatus, "html", { "Location" => cUrl } )

   ENDIF

RETURN Self

METHOD IsAjax() CLASS THixRequest
RETURN Lower( ::Header( "x-requested-with", "" ) ) == "xmlhttprequest"

// ------------------------------------------------------------
METHOD RespondStart( cMime, nStatus, hExtra ) CLASS THixRequest

   LOCAL hMerged

   // [D7] mismo acquire que Respond(): un zombie que llame RespondStart
   // despues de que el worker principal ya escribio la respuesta
   // (regular o chunked) interleavaria framing chunked en la misma
   // conexion. El acquire aqui lo bloquea deterministicamente.
   IF ! ::_TryAcquireResponse()
      lw( "THixRequest:RespondStart doble — ignorado (D7)" )
      RETURN .F.
   ENDIF

   hb_default( @cMime,   "html" )
   hb_default( @nStatus, 200    )
   hb_default( @hExtra,  { => }   )

   IF ! Empty( ::hExtraHeaders )

      hMerged := hb_HClone( ::hExtraHeaders )
      hb_HMerge( hMerged, hExtra )
      hExtra := hMerged

   ENDIF

   // Reclasificar la conexión: el worker HTTP incrementó ACTIVE_HTTP al arrancar,
   // pero un stream (SSE) debe contarse como ACTIVE_OTROS mientras dura para que
   // /server-info -> Connections lo muestre bajo "sse / longpoll" y no bajo "http".
   // Sólo se hace una vez por request (::lWasStream evita doble-swap).
   IF ! ::lWasStream
      HIX_MetricDec( HIXM_ACTIVE_HTTP  )
      HIX_Metric(    HIXM_ACTIVE_OTROS )
   ENDIF

   ::lStreaming := .T.
   ::lWasStream := .T.
   // [H16] RealIP() unifica: H1 ya valida el formato, y rate-limiter usa
   // la misma vía. Si el valor del proxy era basura, RealIP() cae a ::cIP.
   HIX_AccessLog( ::RealIP(), ::cMethod, ::cPath, ::cProtocol, nStatus )

RETURN HIX_ResponseStreamStart( ::oIO, cMime, nStatus, ::lKeepAlive, hExtra )

METHOD RespondChunk( cData ) CLASS THixRequest

RETURN ::oIO:WriteChunk( cData )

METHOD RespondEnd() CLASS THixRequest

   ::lStreaming  := .F.
   // [D7] lResponded ya era .T. desde RespondStart; mantenemos la
   // asignacion como no-op defensivo (streams iniciados sin pasar por
   // RespondStart, p.ej. tests legacy que llenan el buffer a mano).
   ::lResponded  := .T.

RETURN ::oIO:WriteChunkEnd()

METHOD RespondStream( cMime, bBlock, nStatus, hExtra ) CLASS THixRequest

   hb_default( @cMime,   "html" )
   hb_default( @nStatus, 200    )
   hb_default( @hExtra,  { => }   )
   ::RespondStart( cMime, nStatus, hExtra )
   Eval( bBlock, Self )
   ::RespondEnd()

RETURN Self

// ------------------------------------------------------------
METHOD Header( cKey, xDef ) CLASS THixRequest

   hb_default( @xDef, "" )

RETURN hb_HGetDef( ::hHeaders, Lower( cKey ), xDef )

METHOD ContentLength() CLASS THixRequest
   LOCAL nLen
   // Claim 3 / F2 — parsing estricto. Read() ya rechaza requests con
   // Content-Length inválido antes de llegar aquí; esta rama es
   // defensiva por si se instancia THixRequest sin pasar por Read()
   // (tests) o si el header llega vacío.
   nLen := _HixParseContentLength( ::Header( "content-length", "" ) )
RETURN iif( nLen < 0, 0, nLen )

METHOD ContentType() CLASS THixRequest
RETURN Lower( ::Header( "content-type", "" ) )

METHOD IsJson() CLASS THixRequest
RETURN "application/json" $ ::ContentType()

METHOD IsForm() CLASS THixRequest
RETURN "application/x-www-form-urlencoded" $ ::ContentType()

// ------------------------------------------------------------
// JsonBody — parsea el body como JSON. Lazy + cacheado.
// Devuelve hash, array, o hash vacío si el body es inválido.
// ------------------------------------------------------------
METHOD JsonBody() CLASS THixRequest

   LOCAL cRaw, xData

   IF ::xJsonBody != NIL

      RETURN ::xJsonBody

   ENDIF

   cRaw := ::ReadBody()

   IF Empty( cRaw )

      ::xJsonBody := { => }
      RETURN ::xJsonBody

   ENDIF

   // A1.24 — pre-scan de profundidad antes de hb_jsonDecode.
   // Un JSON con miles de `[[[…` puede desbordar la pila del parser recursivo
   // interno de Harbour. Rechazamos antes de invocarlo.
   IF _HixJsonDepth( cRaw ) > HIX_MAX_JSON_DEPTH

      lw( "JSON depth exceeded (" + hb_ntos( HIX_MAX_JSON_DEPTH ) + ")" )
      ::lJsonError := .T.   // [A3.3.2] distingue de body vacío
      ::xJsonBody  := { => }
      RETURN ::xJsonBody

   ENDIF

   xData := hb_jsonDecode( cRaw )

   IF xData == NIL

      lw( _( "REQ_JSON_INVALID", Left( cRaw, 80 ) ) )
      ::lJsonError := .T.   // [A3.3.2] parse error — UJson() retornará NIL
      ::xJsonBody  := { => }
   ELSE
      ::xJsonBody := xData

   ENDIF

RETURN ::xJsonBody

// ------------------------------------------------------------
// _HixJsonDepth — profundidad máxima de anidamiento de {}/[] en un
// string JSON. Ignora brackets dentro de strings (comillas dobles con
// escapes `\`). Uso: guard anti stack-overflow antes de hb_jsonDecode.
// Puede sobrestimar en JSON sintácticamente inválido — inocuo (mejor
// rechazar por seguridad que dejar que el parser explote).
// ------------------------------------------------------------
STATIC FUNCTION _HixJsonDepth( cData )

   LOCAL nLen  := Len( cData )
   LOCAL i     := 0
   LOCAL cCh
   LOCAL nDepth := 0
   LOCAL nMax   := 0
   LOCAL lInStr := .F.

   DO WHILE ++i <= nLen

      cCh := SubStr( cData, i, 1 )

      IF lInStr
         IF cCh == Chr( 92 )       // backslash — escapa el siguiente
            i++
         ELSEIF cCh == '"'
            lInStr := .F.
         ENDIF
      ELSE
         IF cCh == '"'
            lInStr := .T.
         ELSEIF cCh == "{" .OR. cCh == "["
            nDepth++
            IF nDepth > nMax ; nMax := nDepth ; ENDIF
            IF nMax > HIX_MAX_JSON_DEPTH ; EXIT ; ENDIF
         ELSEIF cCh == "}" .OR. cCh == "]"
            IF nDepth > 0 ; nDepth-- ; ENDIF
         ENDIF
      ENDIF

   ENDDO

RETURN nMax

// Test hook público — expone _HixJsonDepth para audit tests.
FUNCTION HIX_JsonDepthForTest( cData )
RETURN _HixJsonDepth( cData )

// ------------------------------------------------------------
// FormBody — parsea body application/x-www-form-urlencoded.
// Lazy + cacheado. Devuelve hash de pares key→value.
// ------------------------------------------------------------
METHOD FormBody() CLASS THixRequest

   LOCAL cRaw, aPairs, cPair, nEq

   IF ::hFormBody != NIL

      RETURN ::hFormBody

   ENDIF

   ::hFormBody := { => }

   cRaw := ::ReadBody()

   IF ! ::IsForm() .AND. ! ::IsMultipart()

      // Fallback: tolerate missing Content-Type when body has key=value pairs.
      // Skip if body is explicitly JSON (Content-Type: application/json).
      IF ::IsJson() .OR. At( "=", cRaw ) == 0

         RETURN ::hFormBody

      ENDIF

   ENDIF

   IF ! Empty( cRaw )

      aPairs := hb_ATokens( cRaw, "&" )

      FOR EACH cPair IN aPairs

         nEq := At( "=", cPair )

         IF nEq > 0

            ::hFormBody[ HIX_UrlDecode( AllTrim( Left( cPair, nEq - 1 ) ) ) ] := ;
               HIX_UrlDecode( AllTrim( SubStr( cPair, nEq + 1 ) ) )
         ELSEIF ! Empty( AllTrim( cPair ) )
            ::hFormBody[ HIX_UrlDecode( AllTrim( cPair ) ) ] := ""

         ENDIF

      NEXT

   ENDIF

RETURN ::hFormBody

// ------------------------------------------------------------
// QueryParam — parsea ::cQuery la primera vez (lazy, URL-decoded).
// ------------------------------------------------------------
METHOD QueryParam( cKey, xDef ) CLASS THixRequest

   LOCAL aPairs, cPair, nEq

   hb_default( @xDef, "" )

   IF ::hQueryParams == NIL

      ::hQueryParams := { => }

      IF ! Empty( ::cQuery )

         aPairs := hb_ATokens( ::cQuery, "&" )

         FOR EACH cPair IN aPairs

            nEq := At( "=", cPair )

            IF nEq > 0

               ::hQueryParams[ Lower( HIX_UrlDecode( AllTrim( Left( cPair, nEq - 1 ) ) ) ) ] := ;
                  HIX_UrlDecode( AllTrim( SubStr( cPair, nEq + 1 ) ) )

            ENDIF

         NEXT

      ENDIF

   ENDIF

RETURN hb_HGetDef( ::hQueryParams, Lower( cKey ), xDef )

METHOD QueryParamsAll() CLASS THixRequest

   ::QueryParam( "", "" )   // fuerza el parse lazy

RETURN hb_HClone( ::hQueryParams )

// ------------------------------------------------------------
// Cookie — parsea "Cookie: a=1; b=2" lazy. Devuelve xDef si no existe.
// ------------------------------------------------------------
METHOD Cookie( cName, xDef ) CLASS THixRequest

   LOCAL cRaw

   hb_default( @xDef, "" )

   IF ::hCookies == NIL
      cRaw       := ::Header( "cookie", "" )
      ::hCookies := iif( Empty( cRaw ), { => }, _HixParseCookies( cRaw ) )
   ENDIF

   // [A14] Normalización lazy: si el prefijo __Host- está habilitado y
   // el cliente ya envió "__Host-<name>" pero el call site pregunta
   // por "<name>" sin prefijo, devolver la versión con prefijo (y
   // viceversa). No pisa un valor que ya exista con el nombre exacto.
   IF ! hb_HHasKey( ::hCookies, cName )
      IF ! hb_LeftEq( cName, "__Host-" ) .AND. ;
         hb_HHasKey( ::hCookies, "__Host-" + cName )
         RETURN ::hCookies[ "__Host-" + cName ]
      ENDIF
      IF hb_LeftEq( cName, "__Host-" ) .AND. ;
         hb_HHasKey( ::hCookies, SubStr( cName, 8 ) )
         RETURN ::hCookies[ SubStr( cName, 8 ) ]
      ENDIF
   ENDIF

RETURN hb_HGetDef( ::hCookies, cName, xDef )

// ------------------------------------------------------------
// IsMultipart / MultipartBoundary / MultipartFiles
// ------------------------------------------------------------
METHOD IsMultipart() CLASS THixRequest
RETURN "multipart/form-data" $ ::ContentType()

METHOD MultipartBoundary() CLASS THixRequest

   LOCAL cCT, nPos

   cCT  := ::Header( "content-type", "" )       // raw — sin Lower() para preservar case
   nPos := At( "boundary=", Lower( cCT ) )       // buscar case-insensitive

   IF nPos == 0

      RETURN ""

   ENDIF

RETURN AllTrim( SubStr( cCT, nPos + 9 ) )

METHOD MultipartFiles() CLASS THixRequest

   LOCAL cBoundary, cRaw, hPart

   IF ::aMultipart != NIL

      RETURN ::aMultipart

   ENDIF

   cBoundary := ::MultipartBoundary()

   IF Empty( cBoundary )

      ::aMultipart := {}
      RETURN ::aMultipart

   ENDIF

   cRaw         := ::ReadBody()
   ::aMultipart := HIX_ParseMultipart( cRaw, cBoundary )

   // Rellenar hFormBody con los campos de texto (sin filename)

   IF ::hFormBody == NIL

      ::hFormBody := { => }

   ENDIF

   // [F3] first-wins para duplicados: dos partes con el mismo "name"
   //      deben resolverse al primer valor, no al ultimo. Un atacante
   //      podia ir detras de un campo legitimo con otra parte del
   //      mismo nombre y sobrescribir el valor (ej. role=admin).
   FOR EACH hPart IN ::aMultipart

      IF Empty( hPart[ "filename" ] ) ;
         .AND. ! hb_HHasKey( ::hFormBody, hPart[ "name" ] )

         ::hFormBody[ hPart[ "name" ] ] := hPart[ "data" ]

      ENDIF

   NEXT

RETURN ::aMultipart

// ------------------------------------------------------------
// Métodos proxy inverso
// ------------------------------------------------------------
METHOD Scheme() CLASS THixRequest
RETURN iif( Empty( ::cProtoScheme ), "http", Lower( ::cProtoScheme ) )

METHOD IsHttps() CLASS THixRequest
RETURN ::Scheme() == "https"

METHOD RealHost() CLASS THixRequest
RETURN iif( Empty( ::cFwdHost ), ::Header( "host", "" ), ::cFwdHost )

METHOD RealPort() CLASS THixRequest
RETURN ::cFwdPort

METHOD RealIP() CLASS THixRequest
RETURN iif( Empty( ::cRealClientIP ), ::cIP, ::cRealClientIP )

// ------------------------------------------------------------
// [D7] _TryAcquireResponse — check+set atomico de lResponded.
// Retorna .T. si el hilo gana el derecho de responder; .F. si
// otro hilo ya lo hizo.
//
// El unico mutex que la clase necesita (hoy) protege este par:
// leer el flag y, si esta .F., ponerlo .T. en el mismo paso.
// Sin mutex, un worker y un zombi post-504 podian ambos leer
// .F., ambos poner .T. y ambos escribir sobre la conexion.
//
// Fallback sin mutex: si oRespMutex es NIL (objeto creado sin
// New() en tests legacy), se hace check+set sin lock. Esta rama
// NO corrige la race, pero conserva semantica single-thread
// para codigo que nunca creo el mutex.
// ------------------------------------------------------------
METHOD _TryAcquireResponse() CLASS THixRequest

   LOCAL lOk

   IF ::oRespMutex == NIL
      IF ::lResponded
         RETURN .F.
      ENDIF
      ::lResponded := .T.
      RETURN .T.
   ENDIF

   hb_mutexLock( ::oRespMutex )
   lOk := ! ::lResponded
   IF lOk
      ::lResponded := .T.
   ENDIF
   hb_mutexUnlock( ::oRespMutex )

RETURN lOk

// ------------------------------------------------------------
// [D18] EchoAppend — concat atomico a cEchoBuffer.
// HIX_Echo hace oReq:cEchoBuffer += cData, que en Harbour se expande a
// leer, concatenar, asignar: tres pasos no atomicos. Dos hilos que
// compartan referencia al mismo oReq (padre worker + hijo detach-eado
// tras 504) pueden solapar las tres fases y perder escrituras. Lock
// mutex -> operacion -> unlock garantiza orden total.
// ------------------------------------------------------------
METHOD EchoAppend( cData ) CLASS THixRequest

   IF ::oEchoMutex == NIL
      ::cEchoBuffer += cData
      RETURN Self
   ENDIF

   hb_mutexLock( ::oEchoMutex )
   ::cEchoBuffer += cData
   hb_mutexUnlock( ::oEchoMutex )

RETURN Self

// ------------------------------------------------------------
// [D18] EchoTakeAndClear — lee y vacia cEchoBuffer atomicamente.
// El patron HIX_EchoFlush/HIX_EchoGet hacia cOut := buf ; buf := "":
// un hijo zombie podia meter un append entre la lectura y la
// asignacion, perdiendo bytes. Con el lock la ventana desaparece.
// ------------------------------------------------------------
METHOD EchoTakeAndClear() CLASS THixRequest

   LOCAL cOut

   IF ::oEchoMutex == NIL
      cOut := ::cEchoBuffer
      ::cEchoBuffer := ""
      RETURN cOut
   ENDIF

   hb_mutexLock( ::oEchoMutex )
   cOut := ::cEchoBuffer
   ::cEchoBuffer := ""
   hb_mutexUnlock( ::oEchoMutex )

RETURN cOut

// ------------------------------------------------------------
// [D18] EchoReset — vacia cEchoBuffer atomicamente.
// ------------------------------------------------------------
METHOD EchoReset() CLASS THixRequest

   IF ::oEchoMutex == NIL
      ::cEchoBuffer := ""
      RETURN Self
   ENDIF

   hb_mutexLock( ::oEchoMutex )
   ::cEchoBuffer := ""
   hb_mutexUnlock( ::oEchoMutex )

RETURN Self

// ============================================================
// HIX_WantsJson — .T. si el cliente prefiere JSON como respuesta.
// Prioridad: 1) Accept: application/json  2) X-Requested-With: XMLHttpRequest
// 3) ruta /api/
// ============================================================
FUNCTION HIX_WantsJson( oReq )

   LOCAL cAccept

   cAccept := oReq:Header( "accept", "" )

   IF "application/json" $ cAccept

      RETURN .T.

   ENDIF

   IF Lower( oReq:Header( "x-requested-with", "" ) ) == "xmlhttprequest"

      RETURN .T.

   ENDIF

   IF __objHasData( oReq, "CPATH" ) .AND. Left( oReq:cPath, 5 ) == "/api/"

      RETURN .T.

   ENDIF

RETURN .F.

// ============================================================
// HIX_UrlDecode — decodifica URL-encoding (%XX y + → espacio).
// ============================================================
FUNCTION HIX_UrlDecode( cStr )

   LOCAL cResult := "", i, c, cHex, nHi, nLo

   cStr := StrTran( cStr, "+", " " )
   i := 1

   DO WHILE i <= Len( cStr )

      c := SubStr( cStr, i, 1 )

      IF c == "%" .AND. i + 2 <= Len( cStr )

         cHex := Upper( SubStr( cStr, i + 1, 2 ) )
         nHi  := _HixHexVal( SubStr( cHex, 1, 1 ) )
         nLo  := _HixHexVal( SubStr( cHex, 2, 1 ) )

         IF nHi >= 0 .AND. nLo >= 0

            IF nHi * 16 + nLo != 0   // [A3.3.6] strip null-byte (%00)
               cResult += Chr( nHi * 16 + nLo )
            ENDIF
            i += 3
         ELSE
            cResult += c
            i++

         ENDIF

      ELSE
         cResult += c
         i++

      ENDIF

   ENDDO

RETURN cResult

// ============================================================
// HIX_UrlEncode — codifica un string para uso en URL path/query.
// RFC 3986 unreserved: A-Z a-z 0-9 - _ . ~ se dejan tal cual.
// Resto -> %XX con el byte en hex mayuscula.
// ============================================================
FUNCTION HIX_UrlEncode( cStr )

   LOCAL cResult := "", i, c, n
   LOCAL cHex := "0123456789ABCDEF"

   IF cStr == NIL ; RETURN "" ; ENDIF

   IF ValType( cStr ) != "C"
      cStr := UStr( cStr )
   ENDIF

   FOR i := 1 TO Len( cStr )

      c := SubStr( cStr, i, 1 )
      n := Asc( c )

      IF ( n >= 48 .AND. n <= 57 )  .OR. ;    // 0-9
         ( n >= 65 .AND. n <= 90 )  .OR. ;    // A-Z
         ( n >= 97 .AND. n <= 122 ) .OR. ;    // a-z
         c == "-" .OR. c == "_" .OR. c == "." .OR. c == "~"

         cResult += c

      ELSE
         cResult += "%" + SubStr( cHex, Int( n / 16 ) + 1, 1 ) + ;
                          SubStr( cHex, ( n % 16 )   + 1, 1 )

      ENDIF

   NEXT

RETURN cResult

STATIC FUNCTION _HixHexVal( c )

   LOCAL n := Asc( c )

   IF n >= 48 .AND. n <= 57  ; RETURN n - 48 ; ENDIF  // '0'-'9'

   IF n >= 65 .AND. n <= 70  ; RETURN n - 55 ; ENDIF  // 'A'-'F'

RETURN -1

// [A3.3.4] Strip characters that break Set-Cookie syntax.
// lIsName=.T. → also strip "=" (cookie-name may not contain it).
// Always strips CRLF (header injection) and ";" (attribute injection).
STATIC FUNCTION _HixSanitizeCookiePart( cStr, lIsName )
   LOCAL cClean, i, cCh, nCode
   hb_default( @lIsName, .F. )
   cClean := ""
   FOR i := 1 TO Len( cStr )
      cCh   := SubStr( cStr, i, 1 )
      nCode := Asc( cCh )
      IF nCode == 13 .OR. nCode == 10 .OR. cCh == ";"
         LOOP
      ENDIF
      IF lIsName .AND. cCh == "="
         LOOP
      ENDIF
      cClean += cCh
   NEXT
RETURN cClean

// [A3.3.3] RFC 6265-compliant cookie parser.
// Splits on ";" only outside double-quoted values; strips surrounding
// quotes from the stored value.  Tolerates missing closing quote by
// resetting quote state on each new pair boundary.
STATIC FUNCTION _HixParseCookies( cRaw )

   LOCAL hResult := { => }
   LOCAL nLen    := Len( cRaw )
   LOCAL i       := 1
   LOCAL nStart  := 1
   LOCAL lInQ    := .F.
   LOCAL cPair, nEq, cName, cVal, cCh

   // RFC 6265 §5.2: cookie names are case-sensitive (unlike HTTP headers).
   // Explicit .T. documents the decision; default is already case-sensitive.
   HB_HCaseMatch( hResult, .T. )

   DO WHILE i <= nLen + 1

      cCh := iif( i <= nLen, SubStr( cRaw, i, 1 ), ";" )

      IF cCh == '"'
         lInQ := ! lInQ
      ELSEIF cCh == ";" .AND. ! lInQ
         cPair := AllTrim( SubStr( cRaw, nStart, i - nStart ) )
         nEq   := At( "=", cPair )
         IF nEq > 0
            cName := AllTrim( Left( cPair, nEq - 1 ) )
            cVal  := AllTrim( SubStr( cPair, nEq + 1 ) )
            IF Len( cVal ) >= 2 .AND. Left( cVal, 1 ) == '"' .AND. Right( cVal, 1 ) == '"'
               cVal := SubStr( cVal, 2, Len( cVal ) - 2 )
            ENDIF
            IF ! Empty( cName )
               hResult[ cName ] := cVal
            ENDIF
         ENDIF
         nStart := i + 1
         lInQ   := .F.
      ENDIF

      i++

   ENDDO

RETURN hResult

// ============================================================
// HIX_SetCookie — añade Set-Cookie a hExtraHeaders del request.
// nMaxAge == 0  → cookie de sesión (sin Max-Age)
// nMaxAge == -1 → expirar inmediatamente (Max-Age=0)
// nMaxAge  > 0  → duración en segundos
// ============================================================
FUNCTION HIX_SetCookie( oReq, cName, cVal, nMaxAge, cSameSite )

   LOCAL cLine, xExisting, cPrefix, i
   LOCAL cSafeName, cSafeVal
   LOCAL lSecure

   hb_default( @nMaxAge, 0 )

   // [A14] SameSite — opcional, default "Lax" para no romper call sites
   // existentes. Call sites críticos (HIXSID, hix_admin) pasan "Strict".
   IF ValType( cSameSite ) != "C" .OR. ! ( Upper( cSameSite ) $ "STRICT,LAX,NONE" )
      cSameSite := "Lax"
   ELSE
      cSameSite := _A14SameSiteCanon( cSameSite )
   ENDIF

   // [A14 + M-13] Secure segun estado real: el request puede llegar
   // por HTTPS via proxy (X-Forwarded-Proto: https) aunque el listener
   // local sea HTTP plano. Sin mirar oReq:IsHttps() emitiriamos cookies
   // sin Secure en topologias clasicas detras de un reverse proxy TLS —
   // vulnerable a MITM entre browser y proxy. Fallback a HIX_IsHttpsServer
   // cubre el caso del listener TLS directo (y health-checks HTTP sobre
   // cert activo). SameSite=None exige Secure por RFC6265bis.
   lSecure := ( ValType( oReq ) == "O" .AND. oReq:IsHttps() ) .OR. ;
              HIX_IsHttpsServer()
   IF cSameSite == "None" .AND. ! lSecure
      cSameSite := "Lax"
      lw( "HIX_SetCookie: SameSite=None requiere Secure — degradado a Lax" )
   ENDIF

   cSafeName := _HixSanitizeCookiePart( cName, .T. )
   cSafeVal  := _HixSanitizeCookiePart( cVal,  .F. )

   IF cSafeName != cName .OR. cSafeVal != cVal
      lw( "HIX_SetCookie: chars eliminados de nombre/valor (inyeccion prevenida)" )
   ENDIF

   // [A14] Prefijo __Host- opcional. Requiere Secure + Path=/ + sin Domain
   // (todo lo que HIX ya emite). Opt-in para no romper apps JS que leen la
   // cookie por nombre literal.
   IF HIX_HostPrefixEnabled() .AND. lSecure .AND. ;
      ! hb_LeftEq( cSafeName, "__Host-" ) .AND. ;
      ! hb_LeftEq( cSafeName, "__Secure-" )
      cSafeName := "__Host-" + cSafeName
   ENDIF

   cLine   := cSafeName + "=" + cSafeVal + "; Path=/; HttpOnly; SameSite=" + cSameSite
   cPrefix := cSafeName + "="

   // [A4.13/A14] Secure obligatorio en server TLS — protege contra
   // intercepción en tránsito y cookie pinning.
   IF lSecure
      cLine += "; Secure"
   ENDIF

   DO CASE

      CASE nMaxAge > 0
         cLine += "; Max-Age=" + hb_NToS( nMaxAge )
      CASE nMaxAge < 0
         cLine += "; Max-Age=0"

   ENDCASE

   IF hb_HHasKey( oReq:hExtraHeaders, "Set-Cookie" )

      xExisting := oReq:hExtraHeaders[ "Set-Cookie" ]

      IF ValType( xExisting ) == "A"

         FOR i := 1 TO Len( xExisting )

            IF Left( xExisting[ i ], Len( cPrefix ) ) == cPrefix

               xExisting[ i ] := cLine
               RETURN NIL

            ENDIF

         NEXT

         AAdd( xExisting, cLine )
      ELSE

         IF Left( xExisting, Len( cPrefix ) ) == cPrefix

            oReq:hExtraHeaders[ "Set-Cookie" ] := cLine
         ELSE
            oReq:hExtraHeaders[ "Set-Cookie" ] := { xExisting, cLine }

         ENDIF

      ENDIF

   ELSE
      oReq:hExtraHeaders[ "Set-Cookie" ] := cLine

   ENDIF

RETURN NIL

// ============================================================
// HIX_SetRequest / HIX_GetRequest — request thread-local
// Permite a PRG/HRB acceder al THixRequest activo via HIX_GetRequest()
// ============================================================
FUNCTION HIX_SetRequest( oReq )

   s_oCurrentReq := oReq

RETURN NIL

FUNCTION HIX_GetRequest()
RETURN s_oCurrentReq

// ============================================================
// [A14] HIX_IsHttpsServer — .T. si el servidor sirve TLS.
// Mira el override de test primero; si NIL, lee UConfig(server,ssl).
// ============================================================
FUNCTION HIX_IsHttpsServer()
   IF s_xHttpsOverride != NIL
      RETURN iif( HB_ISLOGICAL( s_xHttpsOverride ), s_xHttpsOverride, .F. )
   ENDIF
RETURN UConfig( "server", "ssl", .F. )

// [A14] Test hook — fija el flag o restablece el default pasando NIL.
FUNCTION HIX_IsHttpsServerForTest( xVal )
   s_xHttpsOverride := xVal
RETURN NIL

// [A14] HIX_HostPrefixEnabled — lee security.host_prefix (default .F.).
FUNCTION HIX_HostPrefixEnabled()
RETURN UConfig( "security", "host_prefix", .F. )

// [A14] Normaliza "strict"/"STRICT"/"Strict" a "Strict" (etc.).
STATIC FUNCTION _A14SameSiteCanon( cValue )
   LOCAL cUp := Upper( cValue )
   DO CASE
      CASE cUp == "STRICT" ; RETURN "Strict"
      CASE cUp == "NONE"   ; RETURN "None"
   ENDCASE
RETURN "Lax"

// UContext — returns the middleware context from any .prg controller.
// Works across thread boundaries: the context is stored in oReq:hData["_ctx"]
// by _HixEvalAction before dispatching to the execution sub-thread.
FUNCTION UContext()
RETURN hb_HGetDef( s_oCurrentReq:hData, "_ctx", NIL )

// ============================================================
// THixSessionProxy — thin wrapper so USession() returns an
// object with a clean Set/Get/Save/Destroy API.
// ============================================================
CLASS THixSessionProxy

   DATA oCtx
   DATA lLoaded INIT .F.

   METHOD New( oCtx )
   METHOD _EnsureLoaded()
   METHOD Set( cKey, uVal )
   METHOD Get( cKey, uDef )
   METHOD Save()
   METHOD Destroy()

ENDCLASS

METHOD New( oCtx ) CLASS THixSessionProxy

   ::oCtx := oCtx

RETURN Self

METHOD _EnsureLoaded() CLASS THixSessionProxy

   IF ! ::lLoaded

      HIX_MwSession( ::oCtx )
      ::lLoaded := .T.

   ENDIF

RETURN NIL

METHOD Set( cKey, uVal ) CLASS THixSessionProxy

   ::_EnsureLoaded()
   HIX_SessionSet( ::oCtx, cKey, uVal )

RETURN NIL

METHOD Get( cKey, uDef ) CLASS THixSessionProxy

   ::_EnsureLoaded()

RETURN HIX_SessionGet( ::oCtx, cKey, uDef )

METHOD Save() CLASS THixSessionProxy

   ::_EnsureLoaded()
   HIX_SessionSave( ::oCtx )

RETURN NIL

METHOD Destroy() CLASS THixSessionProxy

   ::_EnsureLoaded()
   HIX_SessionDestroy( ::oCtx )

RETURN NIL

// ------------------------------------------------------------
// _HixParseContentLength — strict parser para Content-Length.
// RFC 9112 §6.1: solo dígitos ASCII. Val() aceptaba hex ("0x10"),
// signos, comas y whitespace interno — todos vectores de smuggling.
// Retorna:  nLen >= 0  → valor válido
//           -1         → inválido (sintaxis mala)
//           -2         → válido pero excede HIX_MAX_BODY_SIZE
// ------------------------------------------------------------
STATIC FUNCTION _HixParseContentLength( cRaw )

   LOCAL cTrim, nLen, i, c

   IF cRaw == NIL
      RETU -1
   ENDIF

   cTrim := AllTrim( cRaw )
   IF Empty( cTrim )
      RETU -1
   ENDIF

   FOR i := 1 TO Len( cTrim )
      c := SubStr( cTrim, i, 1 )
      IF c < "0" .OR. c > "9"
         RETU -1
      ENDIF
   NEXT

   nLen := Val( cTrim )

   IF nLen > HIX_MAX_BODY_SIZE
      RETU -2
   ENDIF

RETU nLen

// [H1] Valida formato IPv4/IPv6 sin side effects. Usa HIX_IPAddr2Num
// (motor de firewall) que devuelve {} si el string no parsea. Acepta
// corchetes IPv6 y scope ID porque el parser los normaliza.
// Usado en la resolución de cRealClientIP para rechazar valores sucios
// inyectados via Forwarded/X-Forwarded-For/X-Real-IP por proxies mal
// configurados o atacantes directos cuando el server es trusted.
STATIC FUNCTION _HixIsValidIp( cIP )

   LOCAL cClean

   IF cIP == NIL ; RETURN .F. ; ENDIF
   cClean := AllTrim( cIP )
   IF Empty( cClean ) ; RETURN .F. ; ENDIF

RETURN Len( HIX_IPAddr2Num( cClean ) ) > 0

// [H1] Test hook — expone el validador para hix_test_audit_h1.prg.
FUNCTION HIX_IsValidIpForTest( cIP )
RETURN _HixIsValidIp( cIP )

// [D15] RFC 7230 §3.2.6 token = 1*tchar
//   tchar = "!" / "#" / "$" / "%" / "&" / "'" / "*" / "+" / "-" / "." /
//           "^" / "_" / "`" / "|" / "~" / DIGIT / ALPHA
// Usado para validar el método HTTP y los nombres de header. Una entrada
// vacía, con espacios/control chars o símbolos no listados, se rechaza
// como request malformada (400).
STATIC FUNCTION _HixIsHttpToken( cStr )

   LOCAL i, nLen, nCode

   IF cStr == NIL ; RETURN .F. ; ENDIF
   nLen := Len( cStr )
   IF nLen == 0 ; RETURN .F. ; ENDIF

   FOR i := 1 TO nLen
      nCode := Asc( SubStr( cStr, i, 1 ) )
      IF nCode >= 48 .AND. nCode <= 57  ; LOOP ; ENDIF   // 0-9
      IF nCode >= 65 .AND. nCode <= 90  ; LOOP ; ENDIF   // A-Z
      IF nCode >= 97 .AND. nCode <= 122 ; LOOP ; ENDIF   // a-z
      // tchar symbols
      IF nCode == 33 .OR. nCode == 35 .OR. nCode == 36 .OR. nCode == 37 .OR. ;
         nCode == 38 .OR. nCode == 39 .OR. nCode == 42 .OR. nCode == 43 .OR. ;
         nCode == 45 .OR. nCode == 46 .OR. nCode == 94 .OR. nCode == 95 .OR. ;
         nCode == 96 .OR. nCode == 124 .OR. nCode == 126
         LOOP
      ENDIF
      RETURN .F.
   NEXT

RETURN .T.

// [D15] Versión HTTP válida — solo HTTP/1.0 y HTTP/1.1 soportados.
// HTTP/0.9 (sin Host), HTTP/2 (binario, ALPN) y HTTP/3 (QUIC) no los
// habla este server. Cualquier cosa distinta → 400.
STATIC FUNCTION _HixIsValidHttpVersion( cVer )

   IF cVer == NIL ; RETURN .F. ; ENDIF

RETURN cVer == "HTTP/1.1" .OR. cVer == "HTTP/1.0"

// [D15] Test hooks
FUNCTION HIX_IsHttpTokenForTest( cStr ) ; RETURN _HixIsHttpToken( cStr )
FUNCTION HIX_IsHttpVersionForTest( cVer ) ; RETURN _HixIsValidHttpVersion( cVer )

