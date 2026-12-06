/*-----------------------------------------------------------
  File ......: hix_mw_secheaders.prg
  Author.....: Charly 9000
  Created....: 2026-05-25
  Modified...: 2026-05-25
  Version....: 1.0.0
  Description: Security hardening headers middleware for HIX.
               Injects X-Frame-Options, X-Content-Type-Options,
               Strict-Transport-Security, and Content-Security-Policy
               on every response. Always passes (returns .T.).
  Usage      : HIX_MwSecHeadersSetup( "default-src 'self'" )
               oSrv:Use( "HIX_MwSecHeaders" )
  Notes      : Web: yes (critical) | API: yes (recommended)
 -----------------------------------------------------------*/

// ============================================================
// Security Headers — HTTP hardening
//
// Concept:
// Modern browsers enforce a set of HTTP response headers that
// protect users from common attacks like clickjacking, MIME
// sniffing, and protocol downgrade. This middleware sets them
// automatically on every response.
//
// Headers injected:
// X-Frame-Options: DENY
// Prevents the page from being embedded in an <iframe>.
// Blocks clickjacking attacks.
//
// X-Content-Type-Options: nosniff
// Prevents the browser from guessing the MIME type.
// Stops MIME-confusion attacks on uploaded files.
//
// Strict-Transport-Security: max-age=31536000
// Forces HTTPS for 1 year (HSTS). Only effective over TLS.
//
// Content-Security-Policy: <cCSP>
// Controls which resources the browser may load.
// "default-src 'self'" blocks all external content.
//
// This middleware always returns .T. (never blocks a request).
//
// Web: critical — include in every production site
// API: recommended — prevents misuse of API responses as web content
//
// Example — strict CSP for a web app:
// HIX_MwSecHeadersSetup( "default-src 'self'; " + ;
// "script-src 'self' 'nonce-abc123'" )
// oSrv:Use( "HIX_MwSecHeaders" )
//
// Example — per-route factory with relaxed CSP for an API:
// oSrv:AddRouteGet( "api", "/api/*", {||...}, ;
// { HIX_MwSecHeadersFactory( "default-src 'none'" ) } )
// ============================================================

#DEFINE HIX_LOG_MODULE HIX_MOD_ROUTER
#INCLUDE "hix_logger.ch"
#INCLUDE "hix_const.ch"

STATIC s_cSecCSP        := "default-src 'self'"
// [H9] HSTS ampliable (max_age + includeSubDomains + preload).
STATIC s_nHstsMaxAge    := 31536000   // 1 año
STATIC s_lHstsSubDoms   := .T.        // includeSubDomains por defecto
STATIC s_lHstsPreload   := .F.        // preload opt-in (compromiso)
// [H9] Referrer-Policy y Permissions-Policy. Defaults conservadores:
// no filtrar referrer entre orígenes y bloquear sensores comunes.
STATIC s_cReferrer      := "strict-origin-when-cross-origin"
STATIC s_cPermissions   := "camera=(), microphone=(), geolocation=()"

// ============================================================
// HIX_MwSecHeadersSetup — set CSP, HSTS, Referrer-Policy and
// Permissions-Policy. All params opcionales — un valor NIL
// preserva la configuración previa.
// [H9] Antes solo aceptaba cCSP. Ahora:
//   cCSP            — Content-Security-Policy
//   nHstsMaxAge     — HSTS max-age en segundos (default 31536000)
//   lHstsSubDoms    — includeSubDomains en HSTS (default .T.)
//   lHstsPreload    — preload token en HSTS (default .F.)
//   cReferrer       — Referrer-Policy (default strict-origin...)
//   cPermissions    — Permissions-Policy (default sensors off)
// Call before oSrv:Start().
// ============================================================
PROCEDURE HIX_MwSecHeadersSetup( cCSP, nHstsMaxAge, lHstsSubDoms, ;
                                 lHstsPreload, cReferrer, cPermissions )

   IF ValType( cCSP ) == "C" .AND. ! Empty( cCSP ) ; s_cSecCSP := cCSP ; ENDIF
   IF ValType( nHstsMaxAge ) == "N" .AND. nHstsMaxAge >= 0
      s_nHstsMaxAge := nHstsMaxAge
   ENDIF
   IF ValType( lHstsSubDoms ) == "L" ; s_lHstsSubDoms := lHstsSubDoms ; ENDIF
   IF ValType( lHstsPreload ) == "L" ; s_lHstsPreload := lHstsPreload ; ENDIF
   IF ValType( cReferrer    ) == "C" ; s_cReferrer    := cReferrer    ; ENDIF
   IF ValType( cPermissions ) == "C" ; s_cPermissions := cPermissions ; ENDIF

RETURN

// ============================================================
// HIX_MwSecHeaders — injects security headers using global CSP.
// ============================================================
FUNCTION HIX_MwSecHeaders( oCtx )
RETURN _HixMwSecHeadersRun( oCtx, s_cSecCSP )

// ============================================================
// HIX_MwSecHeadersFactory — per-route codeblock with custom CSP.
// ============================================================
FUNCTION HIX_MwSecHeadersFactory( cCSP )
RETURN {| oCtx | _HixMwSecHeadersRun( oCtx, cCSP ) }

// ============================================================
// HIX_MwSecHeadersConfig — snapshot de la configuración actual
// (diagnostico y tests).
// ============================================================
FUNCTION HIX_MwSecHeadersConfig()
RETURN { ;
   "csp"             => s_cSecCSP,      ;
   "hsts_max_age"    => s_nHstsMaxAge,  ;
   "hsts_subdomains" => s_lHstsSubDoms, ;
   "hsts_preload"    => s_lHstsPreload, ;
   "referrer"        => s_cReferrer,    ;
   "permissions"     => s_cPermissions  }

// ---- private helper ----

STATIC FUNCTION _HixMwSecHeadersRun( oCtx, cCSP )

   LOCAL cHsts  := "max-age=" + hb_NToS( s_nHstsMaxAge )
   LOCAL hCore

   IF s_lHstsSubDoms ; cHsts += "; includeSubDomains" ; ENDIF
   IF s_lHstsPreload ; cHsts += "; preload"           ; ENDIF

   hCore := { ;
      "X-Frame-Options"           => "DENY",    ;
      "X-Content-Type-Options"    => "nosniff", ;
      "Strict-Transport-Security" => cHsts,     ;
      "Content-Security-Policy"   => cCSP       }

   // [H9] Solo inyectar Referrer-Policy / Permissions-Policy si están
   // configurados — un operador que quiera omitirlos pasa "" por Setup.
   IF ! Empty( s_cReferrer    ) ; hCore[ "Referrer-Policy"    ] := s_cReferrer    ; ENDIF
   IF ! Empty( s_cPermissions ) ; hCore[ "Permissions-Policy" ] := s_cPermissions ; ENDIF

   hb_HMerge( oCtx:oReq:hExtraHeaders, hCore )

RETURN .T.
