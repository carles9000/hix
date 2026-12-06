/*-----------------------------------------------------------
  File ......: hix_test_audit_a14.prg
  Author.....: Charly 9000
  Created....: 2026-11-27
  Description: Regression test for audit finding A14 — cookie
               hardening: HIX_SetCookie defaults to SameSite=Lax
               and only sets Secure when the request came over
               HTTPS. Session / admin cookies should emit
               SameSite=Strict, Secure must track the server
               TLS state (not per-request), and the __Host-
               prefix should be opt-in.

               Fix (v2.5.8/9):
                 - HIX_SetCookie firma extendida con 5º param
                   cSameSite (default "Lax"); validación STRICT/
                   LAX/NONE + downgrade de SameSite=None sin TLS.
                 - HIX_IsHttpsServer() lee UConfig("server",
                   "ssl") (con override para tests) — Secure
                   cuando el server es TLS, no per-request.
                 - HIX_HostPrefixEnabled() → security.host_prefix
                   (default .F.); si activo + Secure, renombra
                   la cookie a __Host-<name>.
                 - THixRequest:Cookie normaliza lookups cuando
                   el cliente envió la variante con/sin prefijo.
                 - Call sites críticos (HIXSID × 3, hix_admin,
                   hix_csrf_login) pasan cSameSite="Strict".
  Usage      : ./app.exe --cli Audit/A14
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"

FUNCTION HIX_TestAuditA14_Run()
   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _TestDefaultHostPrefixFalse( hCtx )
      _TestSameSiteStrictNoTls(    hCtx )
      _TestSecureWhenHttpsServer(  hCtx )
      _TestInvalidSameSiteFallsLax(hCtx )
      _TestSameSiteNoneDowngrade(  hCtx )
      _TestHostPrefixApplied(      hCtx )
      _TestHostPrefixNoDouble(     hCtx )
      _TestRequestCookieNormalise( hCtx )
   FINALLY
      HIX_IsHttpsServerForTest( NIL )
   END

   HIX_MetricsClose()

RETURN hCtx

// ============================================================
// 1. Default security.host_prefix tras HIX_InitDefault() es .F.
// ============================================================
STATIC PROCEDURE _TestDefaultHostPrefixFalse( hCtx )
   LOCAL hCfg := HIX_InitDefault()
   LOCAL lVal := hb_HGetDef( hb_HGetDef( hCfg, "security", { => } ), "host_prefix", .T. )
   HixTU_Check( hCtx, lVal == .F., ;
      "A14.1 HIX_InitDefault security.host_prefix == .F.", ;
      ".F.", hb_ValToExp( lVal ) )
RETURN

// ============================================================
// 2. Sin TLS + cSameSite="Strict" → "SameSite=Strict" sin Secure.
// ============================================================
STATIC PROCEDURE _TestSameSiteStrictNoTls( hCtx )
   LOCAL cLine

   HIX_IsHttpsServerForTest( .F. )
   cLine := _EmitAndRead( "HIXSID", "abc", 0, "Strict" )

   HixTU_Check( hCtx, ;
      ( "SameSite=Strict" $ cLine ) .AND. ! ( "Secure" $ cLine ), ;
      "A14.2 Strict sin TLS emite SameSite=Strict y NO Secure", ;
      "SameSite=Strict; !Secure", _Vis( cLine ) )
RETURN

// ============================================================
// 3. Con TLS + default → SameSite=Lax; Secure.
// ============================================================
STATIC PROCEDURE _TestSecureWhenHttpsServer( hCtx )
   LOCAL cLine

   HIX_IsHttpsServerForTest( .T. )
   cLine := _EmitAndRead( "pref", "dark", 0, NIL )

   HixTU_Check( hCtx, ;
      ( "SameSite=Lax" $ cLine ) .AND. ( "Secure" $ cLine ), ;
      "A14.3 TLS + default → SameSite=Lax; Secure", ;
      "SameSite=Lax; Secure", _Vis( cLine ) )
RETURN

// ============================================================
// 4. cSameSite inválido → degrada a "Lax".
// ============================================================
STATIC PROCEDURE _TestInvalidSameSiteFallsLax( hCtx )
   LOCAL cLine

   HIX_IsHttpsServerForTest( .F. )
   cLine := _EmitAndRead( "x", "y", 0, "Weird" )

   HixTU_Check( hCtx, "SameSite=Lax" $ cLine, ;
      "A14.4 cSameSite inválido ('Weird') → Lax", ;
      "SameSite=Lax", _Vis( cLine ) )
RETURN

// ============================================================
// 5. cSameSite="None" sin TLS → downgrade a "Lax".
// ============================================================
STATIC PROCEDURE _TestSameSiteNoneDowngrade( hCtx )
   LOCAL cLine

   HIX_IsHttpsServerForTest( .F. )
   cLine := _EmitAndRead( "x", "y", 0, "None" )

   HixTU_Check( hCtx, ;
      ( "SameSite=Lax" $ cLine ) .AND. ! ( "SameSite=None" $ cLine ), ;
      "A14.5 None sin TLS → degradado a Lax", ;
      "SameSite=Lax", _Vis( cLine ) )
RETURN

// ============================================================
// 6. host_prefix=.T. + TLS → cabecera contiene __Host-HIXSID=
// ============================================================
STATIC PROCEDURE _TestHostPrefixApplied( hCtx )
   LOCAL cLine, xPrev

   xPrev := _SetHostPrefix( .T. )
   HIX_IsHttpsServerForTest( .T. )
   cLine := _EmitAndRead( "HIXSID", "deadbeef", 0, "Strict" )

   HixTU_Check( hCtx, hb_LeftEq( cLine, "__Host-HIXSID=deadbeef" ), ;
      "A14.6 host_prefix=.T. + TLS → cookie '__Host-HIXSID='", ;
      "__Host-HIXSID=…", Left( cLine, 30 ) )

   _SetHostPrefix( xPrev )
RETURN

// ============================================================
// 7. host_prefix=.T. + nombre ya prefijado → no duplica.
// ============================================================
STATIC PROCEDURE _TestHostPrefixNoDouble( hCtx )
   LOCAL cLine, xPrev

   xPrev := _SetHostPrefix( .T. )
   HIX_IsHttpsServerForTest( .T. )
   cLine := _EmitAndRead( "__Host-pinned", "v", 0, "Strict" )

   HixTU_Check( hCtx, ;
      hb_LeftEq( cLine, "__Host-pinned=v" ) .AND. ;
      ! ( "__Host-__Host-" $ cLine ), ;
      "A14.7 prefijo ya presente → no se duplica", ;
      "__Host-pinned=v…", Left( cLine, 30 ) )

   _SetHostPrefix( xPrev )
RETURN

// ============================================================
// 8. Request-side: THixRequest:Cookie("HIXSID") devuelve el valor
//    cuando el cliente envió "__Host-HIXSID=abc".
// ============================================================
STATIC PROCEDURE _TestRequestCookieNormalise( hCtx )
   LOCAL oReq := THixRequest():New()
   LOCAL cVal

   oReq:hHeaders[ "cookie" ] := "__Host-HIXSID=abcdef; other=1"
   cVal := oReq:Cookie( "HIXSID", "" )

   HixTU_Check( hCtx, cVal == "abcdef", ;
      "A14.8 Cookie('HIXSID') resuelve __Host-HIXSID del cliente", ;
      "abcdef", cVal )
RETURN

// ============================================================
// Helpers
// ============================================================

// Emite una cookie contra un THixRequest fresco y devuelve la línea
// Set-Cookie resultante (string — se asume cookie única).
STATIC FUNCTION _EmitAndRead( cName, cVal, nMaxAge, cSameSite )
   LOCAL oReq := THixRequest():New()
   LOCAL x

   HIX_SetCookie( oReq, cName, cVal, nMaxAge, cSameSite )
   x := hb_HGetDef( oReq:hExtraHeaders, "Set-Cookie", "" )
   IF ValType( x ) == "A" .AND. Len( x ) > 0
      RETURN x[ 1 ]
   ENDIF
RETURN hb_CStr( x )

// Toggle de security.host_prefix sobre el hash en memoria; devuelve el
// valor previo para que el test lo pueda restaurar.
STATIC FUNCTION _SetHostPrefix( lNew )
   LOCAL hCfg := HIX_GetConfig()
   LOCAL xPrev

   IF ! hb_HHasKey( hCfg, "security" )
      hCfg[ "security" ] := { => }
   ENDIF
   xPrev := hb_HGetDef( hCfg[ "security" ], "host_prefix", .F. )
   hCfg[ "security" ][ "host_prefix" ] := lNew
RETURN xPrev

// Representación compacta para mensajes de error de test.
STATIC FUNCTION _Vis( cLine )
RETURN iif( Len( cLine ) > 80, Left( cLine, 80 ) + "…", cLine )
