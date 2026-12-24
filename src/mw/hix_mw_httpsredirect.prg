/*-----------------------------------------------------------
  File ......: hix_mw_httpsredirect.prg
  Author.....: Charly 9000
  Created....: 2026-12-13
  Modified...: 2026-12-13
  Version....: 1.0.0
  Description: HTTPS redirect middleware for HIX.
               Forces every request to HTTPS by replying with
               301 Moved Permanently (or 308 if configured) to
               `https://<host><path>?<query>` whenever the
               request arrives on plain HTTP. Honours
               X-Forwarded-Proto so it works behind TLS proxies.
  Usage      : HIX_MwHttpsRedirectSetup( 301 )
               oSrv:Use( "HIX_MwHttpsRedirect" )
  Notes      : Web: yes | API: yes (301 is cached by browsers;
                                    308 preserves POST body)
 -----------------------------------------------------------*/

// ============================================================
// HTTPS Redirect — upgrade plain HTTP to TLS
//
// Concept:
//   If `oReq:IsHttps()` is .F. the middleware rewrites the URL
//   with scheme `https://` and responds with a redirect. If a
//   reverse-proxy terminates TLS and forwards plain HTTP with
//   `X-Forwarded-Proto: https`, oReq:IsHttps() already returns
//   .T. (see hix_request.prg METHOD Scheme) — no redirect loop.
//
// Status codes:
//   - 301 (default): permanent, cached. Browsers may rewrite
//     subsequent GETs to https for the whole origin.
//   - 308: same, but preserves the method/body on redirect.
//     Use this if the route accepts POST/PUT and you want the
//     client to resend to the HTTPS URL without downgrading to
//     GET (RFC 7538).
//
// Host resolution:
//   Uses oReq:RealHost() which honours X-Forwarded-Host when
//   trust_proxy is enabled. Falls back to the `Host` header
//   and finally the configured server name.
//
// Web: yes — force browser traffic to TLS.
// API: yes — tells misbehaving clients to switch to https.
//
// Example — global, permanent redirect:
//   HIX_MwHttpsRedirectSetup( 301 )
//   oSrv:Use( "HIX_MwHttpsRedirect" )
//
// Example — per-route 308 to preserve POST bodies:
//   oSrv:AddRoutePost( "webhook", "/webhook", {||...}, ;
//      { HIX_MwHttpsRedirectFactory( 308 ) } )
// ============================================================

#DEFINE HIX_LOG_MODULE HIX_MOD_ROUTER
#INCLUDE "hix_logger.ch"
#INCLUDE "hix_const.ch"

STATIC s_nHttpsRedirStatus := 301

// ============================================================
// HIX_MwHttpsRedirectSetup — configure the redirect status.
// Call before oSrv:Start().
// ============================================================
PROCEDURE HIX_MwHttpsRedirectSetup( nStatus )

   IF ValType( nStatus ) == "N" .AND. ( nStatus == 301 .OR. nStatus == 302 .OR. ;
                                        nStatus == 307 .OR. nStatus == 308 )
      s_nHttpsRedirStatus := nStatus
   ENDIF

RETURN

// ============================================================
// HIX_MwHttpsRedirect — redirect to HTTPS if the request is plain.
// ============================================================
FUNCTION HIX_MwHttpsRedirect( oCtx )
RETURN _HixMwHttpsRedirRun( oCtx, s_nHttpsRedirStatus )

// ============================================================
// HIX_MwHttpsRedirectFactory — per-route block with custom status.
// ============================================================
FUNCTION HIX_MwHttpsRedirectFactory( nStatus )

   LOCAL nSt := iif( ValType( nStatus ) == "N" .AND. ( nStatus == 301 .OR. ;
                      nStatus == 302 .OR. nStatus == 307 .OR. nStatus == 308 ), ;
                     nStatus, 301 )

RETURN {| oCtx | _HixMwHttpsRedirRun( oCtx, nSt ) }

// ============================================================
// Test hook.
// ============================================================
FUNCTION HIX_MwHttpsRedirectConfig()
RETURN { "status" => s_nHttpsRedirStatus }

// ---- private helper ----

STATIC FUNCTION _HixMwHttpsRedirRun( oCtx, nStatus )

   LOCAL cHost, cPath, cQuery, cUrl

   IF oCtx:oReq:IsHttps()
      RETURN .T.
   ENDIF

   cHost := oCtx:oReq:RealHost()

   IF Empty( cHost )
      cHost := oCtx:oReq:Header( "host", "" )
   ENDIF

   // [HR1] Sin host no podemos construir una URL absoluta: cerrar la
   // peticion con 400 en lugar de emitir Location://<path>.
   IF Empty( cHost )
      oCtx:oReq:Respond( hb_jsonEncode( { "error" => "missing_host" } ), 400, "json" )
      oCtx:lHandled := .T.
      RETURN .F.
   ENDIF

   cPath  := oCtx:oReq:cPath
   cQuery := iif( ValType( oCtx:oReq:cQuery ) == "C", oCtx:oReq:cQuery, "" )

   cUrl := "https://" + cHost + cPath

   IF ! Empty( cQuery )
      cUrl += "?" + cQuery
   ENDIF

   oCtx:oReq:Respond( "", nStatus, "html", { "Location" => cUrl } )
   oCtx:lHandled := .T.

RETURN .F.
