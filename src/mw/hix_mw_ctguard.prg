/*-----------------------------------------------------------
  File ......: hix_mw_ctguard.prg
  Author.....: Charly 9000
  Created....: 2026-12-13
  Modified...: 2026-12-13
  Version....: 1.0.0
  Description: Content-Type guard middleware for HIX.
               Enforces that body-carrying methods (POST/PUT/
               PATCH) present a Content-Type matching an allow-
               list. Rejects with 415 Unsupported Media Type
               otherwise. Methods without a body (GET, HEAD,
               DELETE, OPTIONS) are passed through unchanged.
  Usage      : HIX_MwContentTypeGuardSetup( { "application/json" } )
               oSrv:Use( "HIX_MwContentTypeGuard" )
  Notes      : Web: yes (form endpoints) | API: yes (JSON only)
 -----------------------------------------------------------*/

// ============================================================
// Content-Type Guard — reject payloads with the wrong MIME
//
// Concept:
//   Parses the incoming `Content-Type` (strips the `;charset`
//   suffix and lowercases) and matches it against the allow-
//   list. If the method carries a body and the type is not
//   allowed, responds 415 `{ "error": "unsupported_media_type" }`
//   before the router fires.
//
// Default allow-list (if Setup is never called):
//   application/json
//
// Methods inspected:
//   POST, PUT, PATCH (methods with a semantic body). HTTP
//   allows GET to carry a body but the RFC treats it as
//   undefined — the guard ignores GET/HEAD/DELETE/OPTIONS.
//
// Empty body handling:
//   A POST with Content-Length == 0 still requires a valid
//   Content-Type unless `lAllowEmpty` is .T.. Many clients
//   omit the header on empty bodies (fetch with no body); set
//   lAllowEmpty .T. to accept them.
//
// Web: yes — enforce `application/x-www-form-urlencoded` on
//            form endpoints and reject stray `text/plain`.
// API: yes — guarantee `application/json` reaches the handler.
//
// Example — default (JSON only):
//   oSrv:Use( "HIX_MwContentTypeGuard" )
//
// Example — accept form posts and JSON:
//   HIX_MwContentTypeGuardSetup( { ;
//      "application/json", ;
//      "application/x-www-form-urlencoded", ;
//      "multipart/form-data" } )
//   oSrv:Use( "HIX_MwContentTypeGuard" )
//
// Example — strict JSON on an API, default elsewhere:
//   oSrv:AddRoutePost( "api", "/api/v1/users", {||...}, ;
//      { HIX_MwContentTypeGuardFactory( { "application/json" } ) } )
// ============================================================

#DEFINE HIX_LOG_MODULE HIX_MOD_ROUTER
#INCLUDE "hix_logger.ch"
#INCLUDE "hix_const.ch"

STATIC s_aCtAllowed  := { "application/json" }
STATIC s_lCtAllowEmp := .F.

// ============================================================
// HIX_MwContentTypeGuardSetup — set the global allow-list.
// Call before oSrv:Start().
//
//   aAllowed    — array of accepted MIME types (lowercase).
//   lAllowEmpty — accept POST/PUT/PATCH with 0-byte body and
//                 no Content-Type header. Default .F.
// ============================================================
PROCEDURE HIX_MwContentTypeGuardSetup( aAllowed, lAllowEmpty )

   s_aCtAllowed := _HixCtBuildList( aAllowed )

   IF ValType( lAllowEmpty ) == "L"
      s_lCtAllowEmp := lAllowEmpty
   ENDIF

RETURN

// ============================================================
// HIX_MwContentTypeGuard — check Content-Type against allow-list.
// ============================================================
FUNCTION HIX_MwContentTypeGuard( oCtx )
RETURN _HixMwCtGuardRun( oCtx, s_aCtAllowed, s_lCtAllowEmp )

// ============================================================
// HIX_MwContentTypeGuardFactory — per-route block with custom list.
// ============================================================
FUNCTION HIX_MwContentTypeGuardFactory( aAllowed, lAllowEmpty )

   LOCAL aList := _HixCtBuildList( aAllowed )
   LOCAL lEmp  := iif( ValType( lAllowEmpty ) == "L", lAllowEmpty, .F. )

RETURN {| oCtx | _HixMwCtGuardRun( oCtx, aList, lEmp ) }

// ============================================================
// Test hook.
// ============================================================
FUNCTION HIX_MwContentTypeGuardConfig()
RETURN { "allowed" => AClone( s_aCtAllowed ), "allow_empty" => s_lCtAllowEmp }

// ---- private helpers ----

STATIC FUNCTION _HixCtBuildList( aAllowed )

   LOCAL aOut := {}
   LOCAL i

   IF ValType( aAllowed ) == "A"
      FOR i := 1 TO Len( aAllowed )
         IF ValType( aAllowed[ i ] ) == "C" .AND. ! Empty( aAllowed[ i ] )
            AAdd( aOut, Lower( AllTrim( aAllowed[ i ] ) ) )
         ENDIF
      NEXT
   ENDIF

   IF Len( aOut ) == 0
      aOut := { "application/json" }
   ENDIF

RETURN aOut

STATIC FUNCTION _HixMwCtGuardRun( oCtx, aAllowed, lAllowEmpty )

   LOCAL cMethod, cRaw, cCt, nSemi, nLen

   cMethod := Upper( AllTrim( oCtx:oReq:cMethod ) )

   IF ! ( cMethod == "POST" .OR. cMethod == "PUT" .OR. cMethod == "PATCH" )
      RETURN .T.
   ENDIF

   nLen := oCtx:oReq:ContentLength()
   cRaw := oCtx:oReq:Header( "content-type", "" )

   // Cuerpo vacio sin Content-Type: pasa solo si Setup lo permite.
   IF nLen == 0 .AND. Empty( cRaw )
      IF lAllowEmpty
         RETURN .T.
      ENDIF
   ENDIF

   cCt   := Lower( AllTrim( cRaw ) )
   nSemi := At( ";", cCt )
   IF nSemi > 0
      cCt := AllTrim( Left( cCt, nSemi - 1 ) )
   ENDIF

   IF AScan( aAllowed, {| c | c == cCt } ) == 0

      lw( "CtGuard: rejected " + cMethod + " " + oCtx:oReq:cPath + " ct=" + cCt )
      oCtx:oReq:Respond( hb_jsonEncode( { "error" => "unsupported_media_type" } ), 415, "json" )
      oCtx:lHandled := .T.
      RETURN .F.

   ENDIF

RETURN .T.
