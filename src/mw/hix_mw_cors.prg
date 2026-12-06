/*-----------------------------------------------------------
  File ......: hix_mw_cors.prg
  Author.....: Charly 9000
  Created....: 2026-05-25
  Modified...: 2026-05-25
  Version....: 1.0.0
  Description: Cross-Origin Resource Sharing (CORS) middleware for HIX.
               Injects Access-Control-* headers on every response and
               short-circuits OPTIONS preflight requests with 204.
  Usage      : HIX_MwCorsSetup( "*", "GET,POST", "Content-Type" )
               oSrv:Use( "HIX_MwCors" )
  Notes      : Web: yes | API: yes
 -----------------------------------------------------------*/

// ============================================================
// CORS — Cross-Origin Resource Sharing
//
// Concept:
// Browsers send a preflight OPTIONS request before any
// cross-origin request with a non-simple method or header.
// This middleware answers that preflight (204 No Content)
// and injects the CORS headers on every subsequent response.
//
// Use when:
// - Your API is consumed from a different domain/port (SPA, mobile)
// - You need to control which origins/methods/headers are allowed
//
// Web: fine to use, but rarely needed (same-origin)
// API: essential for any public or cross-domain API
//
// Example:
// HIX_MwCorsSetup( "https://myapp.com", "GET,POST,PUT", ;
// "Content-Type,Authorization" )
// oSrv:Use( "HIX_MwCors" )
// ============================================================

#DEFINE HIX_LOG_MODULE HIX_MOD_ROUTER
#INCLUDE "hix_logger.ch"
#INCLUDE "hix_const.ch"

// [H8] Default origin "" (antes "*"): registrar el MW sin llamar Setup
// deja CORS inactivo (no inyecta headers, no corta preflight). Exige
// opt-in explícito. s_lStrictPreflight=.T. hace que la OPTIONS atraviese
// el resto de la cadena (p.ej. rate-limit) en vez de cortarse en 204
// inmediatamente — parche al bypass detallado en H8.
STATIC s_cCorsOrigin       := ""
STATIC s_cCorsMethods      := "GET,POST,PUT,DELETE,OPTIONS,PATCH"
STATIC s_cCorsHeaders      := "Content-Type,X-Requested-With"
STATIC s_lStrictPreflight  := .F.

// ============================================================
// HIX_MwCorsSetup — configure allowed origin, methods, headers.
// [H8] 4th param lStrictPreflight (default .F. = legacy): si .T.,
// la preflight OPTIONS no corta la cadena — el MW retorna .T. y los
// middlewares siguientes (rate-limit, firewall) procesan la OPTIONS
// antes de que el handler final responda 204.
// Call before oSrv:Start().
// ============================================================
PROCEDURE HIX_MwCorsSetup( cOrigin, cMethods, cHeaders, lStrictPreflight )

   IF ValType( cOrigin  ) == "C" .AND. ! Empty( cOrigin  ) ; s_cCorsOrigin  := cOrigin  ; ENDIF
   IF ValType( cMethods ) == "C" .AND. ! Empty( cMethods ) ; s_cCorsMethods := cMethods ; ENDIF
   IF ValType( cHeaders ) == "C" .AND. ! Empty( cHeaders ) ; s_cCorsHeaders := cHeaders ; ENDIF
   IF ValType( lStrictPreflight ) == "L"                   ; s_lStrictPreflight := lStrictPreflight ; ENDIF

   // [A3.2.1] origin=* + Authorization es inválido por CORS spec: los navegadores
   // bloquean credenciales cuando el origen es wildcard — la petición falla.
   IF s_cCorsOrigin == "*" .AND. "AUTHORIZATION" $ Upper( s_cCorsHeaders )
      lw( "CORS: origin=* con Authorization en Allow-Headers viola CORS spec " + ;
          "(browsers bloqueara credenciales). Usar origen explicito o quitar Authorization." )
   ENDIF

RETURN

// ============================================================
// HIX_MwCors — injects CORS headers; answers OPTIONS preflight.
// [H8] Si s_cCorsOrigin vacío (default sin setup), el MW es no-op:
// no inyecta nada y deja la OPTIONS seguir la cadena. Esto evita
// el default permisivo "*" previo + bypass de rate-limit en
// preflight que señalaba la auditoría.
// Si s_lStrictPreflight=.T. y la petición es OPTIONS, el MW sigue
// inyectando los headers pero RETURN .T. para que la cadena corra
// (rate-limit / firewall ven la petición) — el 204 saldrá cuando
// no haya ruta OPTIONS registrada, pero con los headers ya puestos.
// ============================================================
FUNCTION HIX_MwCors( oCtx )

   LOCAL hCors

   IF Empty( s_cCorsOrigin )
      // [H8] No configurado — same-origin only, MW inactivo.
      RETURN .T.
   ENDIF

   hCors := { ;
      "Access-Control-Allow-Origin"  => s_cCorsOrigin,  ;
      "Access-Control-Allow-Methods" => s_cCorsMethods, ;
      "Access-Control-Allow-Headers" => s_cCorsHeaders, ;
      "Access-Control-Max-Age"       => "86400"          ;
      }

   IF oCtx:oReq:cMethod == "OPTIONS"

      IF s_lStrictPreflight
         // [H8] opt-in: no corta la cadena, sólo inyecta headers.
         // El resto del pipeline (rate-limit, firewall) procesa la
         // preflight normalmente y el handler final responde 204
         // (o 404 si no hay ruta OPTIONS; el navegador igual tendrá
         // los Access-Control-* porque van en hExtraHeaders).
         hb_HMerge( oCtx:oReq:hExtraHeaders, hCors )
         RETURN .T.
      ENDIF

      oCtx:oReq:Respond( "", 204, "text", hCors )
      oCtx:lHandled := .T.
      RETURN .F.

   ENDIF

   hb_HMerge( oCtx:oReq:hExtraHeaders, hCors )

RETURN .T.

// ============================================================
// HIX_MwCorsConfig -- returns current CORS configuration hash.
// Used by tests and diagnostics.
// ============================================================
FUNCTION HIX_MwCorsConfig()
RETURN { ;
   "origin"            => s_cCorsOrigin,      ;
   "methods"           => s_cCorsMethods,     ;
   "headers"           => s_cCorsHeaders,     ;
   "strict_preflight"  => s_lStrictPreflight  }

// [A3.2.1] retorna .T. si la configuración actual tiene el conflicto wildcard+Auth
FUNCTION HIX_MwCorsWildcardAuthConflict()
RETURN s_cCorsOrigin == "*" .AND. "AUTHORIZATION" $ Upper( s_cCorsHeaders )
