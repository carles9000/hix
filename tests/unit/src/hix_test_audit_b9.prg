/*-----------------------------------------------------------
  File ......: hix_test_audit_b9.prg
  Author.....: Charly 9000
  Created....: 2026-11-28
  Description: Regression test for audit finding B9 — el clasificador
               de protocolo de `hix_socket.prg` hacia una comprobacion
               de subcadena sobre los primeros 512 bytes del peek:

                 IF "upgrade: websocket" $ Lower(cPeek) -> HIX_CONN_WS

               Cualquier peticion HTTP normal que llevara esa cadena
               dentro de la URL, un header value o un body que entrara
               en los primeros 512 bytes se enrutaba al pool WS. Un
               atacante podia agotar el pool WS con peticiones HTTP
               legitimas.

               Fix v2.5.7:
                 HIX_DetectProtocol parsea el preambulo HTTP: linea de
                 peticion + cabeceras hasta CRLF/CRLF (o fin del peek).
                 Solo devuelve HIX_CONN_WS si:
                   - metodo == GET,
                   - header Upgrade: websocket (case-insensitive),
                   - header Connection contiene el token "upgrade"
                     (lista separada por comas).
                 Cualquier otro caso cae a HIX_CONN_HTTP (si el verbo
                 esta en HIX_HTTP_VERBS) o HIX_CONN_UNKNOWN.

               La ruta de LongPoll mantiene el chequeo por subcadena
               porque el token canonico "x-hix-longpoll: true" es una
               linea de cabecera entera; fuera del scope de B9.
  Usage      : ./app.exe --cli Audit/B09
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"

STATIC FUNCTION _CRLF()
RETURN Chr( 13 ) + Chr( 10 )

STATIC FUNCTION _ValidWsGet()
RETURN "GET /chat HTTP/1.1" + _CRLF() + ;
       "Host: localhost" + _CRLF() + ;
       "Upgrade: websocket" + _CRLF() + ;
       "Connection: Upgrade" + _CRLF() + ;
       "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==" + _CRLF() + ;
       "Sec-WebSocket-Version: 13" + _CRLF() + _CRLF()

FUNCTION HIX_TestAuditB9_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   _SafeB9( hCtx, "B9.valid",      {|| _B9_ValidWs(          hCtx ) } )
   _SafeB9( hCtx, "B9.connlist",   {|| _B9_ConnectionList(   hCtx ) } )
   _SafeB9( hCtx, "B9.urlinject",  {|| _B9_UrlSubstring(     hCtx ) } )
   _SafeB9( hCtx, "B9.bodyinj",    {|| _B9_BodySubstring(    hCtx ) } )
   _SafeB9( hCtx, "B9.headerinj",  {|| _B9_HeaderValueSubstr( hCtx ) } )
   _SafeB9( hCtx, "B9.noconn",     {|| _B9_UpgradeNoConnection( hCtx ) } )
   _SafeB9( hCtx, "B9.connclose",  {|| _B9_UpgradeConnectionClose( hCtx ) } )
   _SafeB9( hCtx, "B9.notget",     {|| _B9_PostUpgrade(      hCtx ) } )
   _SafeB9( hCtx, "B9.plainhttp",  {|| _B9_PlainHttp(        hCtx ) } )
   _SafeB9( hCtx, "B9.empty",      {|| _B9_Empty(            hCtx ) } )
   _SafeB9( hCtx, "B9.longpoll",   {|| _B9_LongPoll(         hCtx ) } )

   HIX_MetricsClose()

RETURN hCtx

STATIC PROCEDURE _SafeB9( hCtx, cTag, bTest )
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
// Valid WebSocket handshake preamble -> HIX_CONN_WS
// ============================================================
STATIC PROCEDURE _B9_ValidWs( hCtx )
   LOCAL cRes := HIX_DetectProtocol( _ValidWsGet() )
   HixTU_Check( hCtx, cRes == HIX_CONN_WS, ;
      "B9.1 handshake WS valido -> HIX_CONN_WS", "WS", cRes )
RETURN

// RFC permite Connection con lista: "keep-alive, Upgrade"
STATIC PROCEDURE _B9_ConnectionList( hCtx )
   LOCAL cPeek := "GET / HTTP/1.1" + _CRLF() + ;
                  "Host: x" + _CRLF() + ;
                  "Upgrade: websocket" + _CRLF() + ;
                  "Connection: keep-alive, Upgrade" + _CRLF() + _CRLF()
   LOCAL cRes := HIX_DetectProtocol( cPeek )
   HixTU_Check( hCtx, cRes == HIX_CONN_WS, ;
      "B9.2 Connection list con token upgrade -> HIX_CONN_WS", "WS", cRes )
RETURN

// ============================================================
// Vectores de inyeccion que ANTES del fix pasaban como WS
// ============================================================
STATIC PROCEDURE _B9_UrlSubstring( hCtx )
   // URL con "upgrade: websocket" como query — no debe clasificar como WS
   LOCAL cPeek := "GET /echo?q=upgrade:%20websocket HTTP/1.1" + _CRLF() + ;
                  "Host: localhost" + _CRLF() + ;
                  "Accept: text/html" + _CRLF() + _CRLF()
   LOCAL cRes := HIX_DetectProtocol( cPeek )
   HixTU_Check( hCtx, cRes == HIX_CONN_HTTP, ;
      "B9.3 upgrade: websocket en URL -> HIX_CONN_HTTP", "HTTP", cRes )
RETURN

STATIC PROCEDURE _B9_BodySubstring( hCtx )
   // POST con el token dentro de los primeros 512 bytes del body
   LOCAL cPeek := "POST /api/logs HTTP/1.1" + _CRLF() + ;
                  "Host: localhost" + _CRLF() + ;
                  "Content-Type: text/plain" + _CRLF() + ;
                  "Content-Length: 25" + _CRLF() + _CRLF() + ;
                  "trying upgrade: websocket"
   LOCAL cRes := HIX_DetectProtocol( cPeek )
   HixTU_Check( hCtx, cRes == HIX_CONN_HTTP, ;
      "B9.4 token en body -> HIX_CONN_HTTP", "HTTP", cRes )
RETURN

STATIC PROCEDURE _B9_HeaderValueSubstr( hCtx )
   // Header no relacionado (User-Agent, Referer) con el token en su valor
   LOCAL cPeek := "GET /page HTTP/1.1" + _CRLF() + ;
                  "Host: localhost" + _CRLF() + ;
                  "User-Agent: Mozilla upgrade: websocket probe" + _CRLF() + ;
                  "Connection: keep-alive" + _CRLF() + _CRLF()
   LOCAL cRes := HIX_DetectProtocol( cPeek )
   HixTU_Check( hCtx, cRes == HIX_CONN_HTTP, ;
      "B9.5 token en User-Agent -> HIX_CONN_HTTP", "HTTP", cRes )
RETURN

// ============================================================
// Handshake WS incompleto — debe caer a HTTP
// ============================================================
STATIC PROCEDURE _B9_UpgradeNoConnection( hCtx )
   LOCAL cPeek := "GET /chat HTTP/1.1" + _CRLF() + ;
                  "Host: localhost" + _CRLF() + ;
                  "Upgrade: websocket" + _CRLF() + _CRLF()
   LOCAL cRes := HIX_DetectProtocol( cPeek )
   HixTU_Check( hCtx, cRes == HIX_CONN_HTTP, ;
      "B9.6 Upgrade sin Connection -> HIX_CONN_HTTP", "HTTP", cRes )
RETURN

STATIC PROCEDURE _B9_UpgradeConnectionClose( hCtx )
   LOCAL cPeek := "GET /chat HTTP/1.1" + _CRLF() + ;
                  "Host: localhost" + _CRLF() + ;
                  "Upgrade: websocket" + _CRLF() + ;
                  "Connection: close" + _CRLF() + _CRLF()
   LOCAL cRes := HIX_DetectProtocol( cPeek )
   HixTU_Check( hCtx, cRes == HIX_CONN_HTTP, ;
      "B9.7 Connection: close pero Upgrade -> HIX_CONN_HTTP", "HTTP", cRes )
RETURN

STATIC PROCEDURE _B9_PostUpgrade( hCtx )
   LOCAL cPeek := "POST /chat HTTP/1.1" + _CRLF() + ;
                  "Host: localhost" + _CRLF() + ;
                  "Upgrade: websocket" + _CRLF() + ;
                  "Connection: Upgrade" + _CRLF() + _CRLF()
   LOCAL cRes := HIX_DetectProtocol( cPeek )
   HixTU_Check( hCtx, cRes == HIX_CONN_HTTP, ;
      "B9.8 POST con handshake WS -> HIX_CONN_HTTP", "HTTP", cRes )
RETURN

// ============================================================
// Casos neutros — HTTP normal, vacio, longpoll
// ============================================================
STATIC PROCEDURE _B9_PlainHttp( hCtx )
   LOCAL cPeek := "GET / HTTP/1.1" + _CRLF() + ;
                  "Host: localhost" + _CRLF() + _CRLF()
   LOCAL cRes := HIX_DetectProtocol( cPeek )
   HixTU_Check( hCtx, cRes == HIX_CONN_HTTP, ;
      "B9.9 GET normal -> HIX_CONN_HTTP", "HTTP", cRes )
RETURN

STATIC PROCEDURE _B9_Empty( hCtx )
   LOCAL cRes := HIX_DetectProtocol( "" )
   HixTU_Check( hCtx, cRes == HIX_CONN_UNKNOWN, ;
      "B9.10 peek vacio -> HIX_CONN_UNKNOWN", "UNKNOWN", cRes )
RETURN

STATIC PROCEDURE _B9_LongPoll( hCtx )
   // Regresion: LongPoll sigue funcionando (fuera del scope de B9)
   LOCAL cPeek := "POST /lp/sub HTTP/1.1" + _CRLF() + ;
                  "Host: localhost" + _CRLF() + ;
                  "X-Hix-LongPoll: true" + _CRLF() + _CRLF()
   LOCAL cRes := HIX_DetectProtocol( cPeek )
   HixTU_Check( hCtx, cRes == HIX_CONN_LONGPOLL, ;
      "B9.11 LongPoll sigue detectandose", "LONGPOLL", cRes )
RETURN
