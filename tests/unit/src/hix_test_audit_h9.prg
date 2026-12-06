/*-----------------------------------------------------------
  File ......: hix_test_audit_h9.prg
  Author.....: Charly 9000
  Created....: 2026-11-27
  Description: Regression test for audit finding H9 — security
               headers middleware was too thin:

               (a) HSTS carrying only "max-age=31536000" — sin
                   includeSubDomains los subdominios no quedan
                   forzados a HTTPS, incluso con el header puesto
                   en el apex.
               (b) Sin Referrer-Policy — exfiltracion de URL
                   completas al navegar a terceros.
               (c) Sin Permissions-Policy — camara, microfono,
                   geolocalizacion y otros sensores quedaban
                   disponibles salvo que el operador se acordara.

               Fix v2.5.15:
                 - HIX_MwSecHeadersSetup acepta 6 params:
                   cCSP, nHstsMaxAge, lHstsSubDoms, lHstsPreload,
                   cReferrer, cPermissions. Un valor NIL preserva
                   la configuracion previa.
                 - Defaults conservadores: HSTS max-age=31536000 +
                   includeSubDomains=.T. + preload=.F.,
                   Referrer-Policy=strict-origin-when-cross-origin,
                   Permissions-Policy=camera=(), microphone=(),
                   geolocation=().
                 - Nuevo HIX_MwSecHeadersConfig() snapshot.
                 - Si cReferrer o cPermissions se pasan vacios
                   explicitamente, el MW los omite (opt-out
                   explicito del operador).
  Usage      : ./app.exe --cli Audit/H09
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"

FUNCTION HIX_TestAuditH9_Run()
   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL hSave

   HIX_MetricsInit()

   // Snapshot inicial para restaurar al final — defensivo frente
   // a tests posteriores que esperen el set de defaults.
   hSave := HIX_MwSecHeadersConfig()

   _TestConfigExposesAllKeys(    hCtx )
   _TestDefaultsAreConservative( hCtx )
   _TestHstsIncludesSubDomains(  hCtx )
   _TestReferrerPolicyInjected(  hCtx )
   _TestPermissionsPolicyInject( hCtx )
   _TestPreloadOptIn(            hCtx )
   _TestEmptyStringOptsOut(      hCtx )

   // Restaurar estado inicial
   HIX_MwSecHeadersSetup( hSave[ "csp" ],             ;
                          hSave[ "hsts_max_age" ],    ;
                          hSave[ "hsts_subdomains" ], ;
                          hSave[ "hsts_preload" ],    ;
                          hSave[ "referrer" ],        ;
                          hSave[ "permissions" ] )

   HIX_MetricsClose()

RETURN hCtx

// ============================================================
// 1. HIX_MwSecHeadersConfig expone las 6 claves documentadas.
// ============================================================
STATIC PROCEDURE _TestConfigExposesAllKeys( hCtx )
   LOCAL hCfg := HIX_MwSecHeadersConfig()
   LOCAL aKeys := { "csp", "hsts_max_age", "hsts_subdomains", ;
                    "hsts_preload", "referrer", "permissions" }
   LOCAL cMissing := ""
   LOCAL cKey

   FOR EACH cKey IN aKeys
      IF ! hb_HHasKey( hCfg, cKey )
         cMissing += cKey + " "
      ENDIF
   NEXT

   HixTU_Check( hCtx, Empty( cMissing ), ;
      "H9.1 Config expone csp/hsts_*/referrer/permissions", ;
      "todas presentes", iif( Empty( cMissing ), "ok", "faltan: " + cMissing ) )
RETURN

// ============================================================
// 2. Defaults conservadores — HSTS 1 ano + subdomains + referrer
//    + permissions no vacios.
// ============================================================
STATIC PROCEDURE _TestDefaultsAreConservative( hCtx )
   LOCAL hCfg := HIX_MwSecHeadersConfig()
   LOCAL lOk

   lOk := hCfg[ "hsts_max_age" ] >= 31536000 .AND. ;
          hCfg[ "hsts_subdomains" ] == .T. .AND.   ;
          ! Empty( hCfg[ "referrer" ] ) .AND.      ;
          ! Empty( hCfg[ "permissions" ] )

   HixTU_Check( hCtx, lOk, ;
      "H9.2 defaults: HSTS >=1ano + subdomains + ref/perm no vacios", ;
      "ok", ;
      "max_age=" + hb_NToS( hCfg[ "hsts_max_age" ] ) + ;
      " sub=" + hb_ValToStr( hCfg[ "hsts_subdomains" ] ) + ;
      " ref='" + hCfg[ "referrer" ] + ;
      "' perm='" + hCfg[ "permissions" ] + "'" )
RETURN

// ============================================================
// 3. El header Strict-Transport-Security generado incluye
//    "includeSubDomains" cuando lHstsSubDoms=.T. (default).
// ============================================================
STATIC PROCEDURE _TestHstsIncludesSubDomains( hCtx )
   LOCAL oReq, oCtx, cHsts, lRes

   HIX_MwSecHeadersSetup( NIL, 31536000, .T., .F., NIL, NIL )

   oReq := TMockRequest():New( "/x", "GET" )
   oCtx := THixContext():New( oReq )
   lRes := HIX_MwSecHeaders( oCtx )

   cHsts := hb_HGetDef( oReq:hExtraHeaders, "Strict-Transport-Security", "" )

   HixTU_Check( hCtx, lRes .AND. ( "includeSubDomains" $ cHsts ), ;
      "H9.3 HSTS contiene includeSubDomains por defecto", ;
      "contiene includeSubDomains", "HSTS='" + cHsts + "'" )
RETURN

// ============================================================
// 4. Referrer-Policy inyectado en hExtraHeaders.
// ============================================================
STATIC PROCEDURE _TestReferrerPolicyInjected( hCtx )
   LOCAL oReq, oCtx, cRef

   HIX_MwSecHeadersSetup( NIL, NIL, NIL, NIL, "no-referrer", NIL )

   oReq := TMockRequest():New( "/x", "GET" )
   oCtx := THixContext():New( oReq )
   HIX_MwSecHeaders( oCtx )

   cRef := hb_HGetDef( oReq:hExtraHeaders, "Referrer-Policy", "" )

   HixTU_Check( hCtx, cRef == "no-referrer", ;
      "H9.4 Referrer-Policy configurado se inyecta", ;
      "no-referrer", cRef )
RETURN

// ============================================================
// 5. Permissions-Policy inyectado en hExtraHeaders.
// ============================================================
STATIC PROCEDURE _TestPermissionsPolicyInject( hCtx )
   LOCAL oReq, oCtx, cPerm

   HIX_MwSecHeadersSetup( NIL, NIL, NIL, NIL, NIL, "camera=()" )

   oReq := TMockRequest():New( "/x", "GET" )
   oCtx := THixContext():New( oReq )
   HIX_MwSecHeaders( oCtx )

   cPerm := hb_HGetDef( oReq:hExtraHeaders, "Permissions-Policy", "" )

   HixTU_Check( hCtx, cPerm == "camera=()", ;
      "H9.5 Permissions-Policy configurado se inyecta", ;
      "camera=()", cPerm )
RETURN

// ============================================================
// 6. preload es opt-in — .T. explicito agrega "preload" al HSTS.
// ============================================================
STATIC PROCEDURE _TestPreloadOptIn( hCtx )
   LOCAL oReq, oCtx, cHsts

   HIX_MwSecHeadersSetup( NIL, 31536000, .T., .T., NIL, NIL )

   oReq := TMockRequest():New( "/x", "GET" )
   oCtx := THixContext():New( oReq )
   HIX_MwSecHeaders( oCtx )

   cHsts := hb_HGetDef( oReq:hExtraHeaders, "Strict-Transport-Security", "" )

   HixTU_Check( hCtx, "preload" $ cHsts, ;
      "H9.6 preload opt-in agrega token preload al HSTS", ;
      "contiene preload", "HSTS='" + cHsts + "'" )
RETURN

// ============================================================
// 7. Pasar "" explicitamente omite el header — opt-out operador.
// ============================================================
STATIC PROCEDURE _TestEmptyStringOptsOut( hCtx )
   LOCAL oReq, oCtx
   LOCAL lRefPresent, lPermPresent

   HIX_MwSecHeadersSetup( NIL, NIL, NIL, NIL, "", "" )

   oReq := TMockRequest():New( "/x", "GET" )
   oCtx := THixContext():New( oReq )
   HIX_MwSecHeaders( oCtx )

   lRefPresent  := hb_HHasKey( oReq:hExtraHeaders, "Referrer-Policy" )
   lPermPresent := hb_HHasKey( oReq:hExtraHeaders, "Permissions-Policy" )

   HixTU_Check( hCtx, ! lRefPresent .AND. ! lPermPresent, ;
      "H9.7 cadena vacia omite Referrer/Permissions (opt-out)", ;
      "ambos ausentes", ;
      "ref=" + hb_ValToStr( lRefPresent ) + " perm=" + hb_ValToStr( lPermPresent ) )
RETURN
