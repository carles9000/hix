/*-----------------------------------------------------------
  File ......: hix_test_audit_h11.prg
  Author.....: Charly 9000
  Created....: 2026-11-27
  Description: Regression test for audit finding H11 — body size
               limit bypass via two paths:

               (a) Transfer-Encoding: chunked bodies — the MW
                   reads Content-Length only, so a chunked
                   request skipped the limit entirely.
               (b) Non-strict Content-Length parsing — the MW
                   called Val() on the header, so a client
                   sending "99999999999999" or "10abc" could
                   confuse the parser (Val returns 1e13 or 10).

               Status in HEAD:
                 - Chunked bodies are rejected with 501 at
                   hix_request.prg:257 (HIX_REQ_ERR_TE_UNSUPPORTED).
                 - Content-Length is parsed with
                   _HixParseContentLength (strict ^[0-9]+$) at
                   hix_request.prg:264; invalid headers yield
                   HTTP 400 before any MW runs. ContentLength()
                   also funnels through the same parser.
                 - Fix v2.5.13 — HIX_MwBodyLimit now consumes
                   oReq:ContentLength() instead of Val() for
                   defense in depth and consistency.
  Usage      : ./app.exe --cli Audit/H11
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"

FUNCTION HIX_TestAuditH11_Run()
   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   _TestContentLengthStrictInvalid(  hCtx )
   _TestContentLengthStrictValid(    hCtx )
   _TestContentLengthOverflow(       hCtx )
   _TestBodyLimitUsesStrictParser(   hCtx )
   _TestNoValFallbackInBodyLimit(    hCtx )

   HIX_MetricsClose()

RETURN hCtx

// ============================================================
// 1. ContentLength() devuelve 0 cuando el header no pasa el
//    parser estricto — "10abc" habría dado Val()=10 (bypass).
// ============================================================
STATIC PROCEDURE _TestContentLengthStrictInvalid( hCtx )
   LOCAL oReq := THixRequest():New( NIL, "127.0.0.1" )
   LOCAL nGot

   oReq:hHeaders[ "content-length" ] := "10abc"
   nGot := oReq:ContentLength()

   HixTU_Check( hCtx, nGot == 0, ;
      "H11.1 ContentLength('10abc') -> 0 (parser estricto, no Val)", ;
      "0", hb_NToS( nGot ) )
RETURN

// ============================================================
// 2. ContentLength() devuelve el número cuando el header es
//    puramente numérico (comportamiento normal preservado).
// ============================================================
STATIC PROCEDURE _TestContentLengthStrictValid( hCtx )
   LOCAL oReq := THixRequest():New( NIL, "127.0.0.1" )
   LOCAL nGot

   oReq:hHeaders[ "content-length" ] := "512"
   nGot := oReq:ContentLength()

   HixTU_Check( hCtx, nGot == 512, ;
      "H11.2 ContentLength('512') -> 512", ;
      "512", hb_NToS( nGot ) )
RETURN

// ============================================================
// 3. Signo o espacios en medio -> 0 (parser estricto rechaza).
// ============================================================
STATIC PROCEDURE _TestContentLengthOverflow( hCtx )
   LOCAL oReq := THixRequest():New( NIL, "127.0.0.1" )
   LOCAL nGot

   oReq:hHeaders[ "content-length" ] := "+100"
   nGot := oReq:ContentLength()

   HixTU_Check( hCtx, nGot == 0, ;
      "H11.3 ContentLength('+100') -> 0 (sin signos)", ;
      "0", hb_NToS( nGot ) )
RETURN

// ============================================================
// 4. HIX_MwBodyLimit con un Content-Length malformado NO
//    rechaza — porque ContentLength() devuelve 0, por debajo
//    del límite. (En producción Read() ya habría devuelto 400
//    con HIX_REQ_ERR_BADREQ; aquí probamos el MW aislado.)
// ============================================================
STATIC PROCEDURE _TestBodyLimitUsesStrictParser( hCtx )
   LOCAL oReq, oCtx
   LOCAL lRes

   HIX_MwBodyLimitSetup( 1024 )

   oReq := THixRequest():New( NIL, "127.0.0.1" )
   oReq:hHeaders[ "content-length" ] := "10abc"

   oCtx := THixContext():New( oReq )
   lRes := HIX_MwBodyLimit( oCtx )

   HixTU_Check( hCtx, lRes .AND. ! oCtx:lHandled, ;
      "H11.4 MwBodyLimit con CL malformado no responde 413 " + ;
      "(ContentLength()=0, no 'Val'=10)", ;
      "pass y no handled", ;
      "lRes=" + hb_ValToStr( lRes ) + " handled=" + hb_ValToStr( oCtx:lHandled ) )
RETURN

// ============================================================
// 5. El fuente del MW no debe usar Val() sobre content-length
//    tras el fix — defensa antirregresión.
// ============================================================
STATIC PROCEDURE _TestNoValFallbackInBodyLimit( hCtx )
   LOCAL cPath := hb_DirBase() + ".." + hb_ps() + ".." + hb_ps() + ;
                  "src" + hb_ps() + "mw" + hb_ps() + "hix_mw_bodylimit.prg"
   LOCAL cSrc, lOk

   IF ! hb_FileExists( cPath )
      HixTU_Check( hCtx, .F., ;
         "H11.5 hix_mw_bodylimit.prg encontrado para barrido", ;
         "existe", "no encontrado: " + cPath )
      RETURN
   ENDIF

   cSrc := hb_MemoRead( cPath )
   lOk := ! ( "Val( oCtx:oReq:Header(" $ cSrc )

   HixTU_Check( hCtx, lOk, ;
      "H11.5 bodylimit sin Val() sobre content-length", ;
      "sin hits", iif( lOk, "ok", "aun aparece Val()" ) )
RETURN
