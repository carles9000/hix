/*-----------------------------------------------------------
  File ......: hix_test_audit_h12.prg
  Author.....: Charly 9000
  Created....: 2026-11-28
  Description: Regression test for audit finding H12 — error
               leak: descripcion interna emitida en JSON/HTML
               sin tener en cuenta `app.env`.

               Antes:
                 - `HIX_ShowError` JSON path emitia `oErr:Description`
                   literal con un 500, filtrando rutas absolutas,
                   SQL o credenciales incrustadas en el mensaje.
                 - `HIX_HttpError` propagaba `cDetail` hacia JSON y
                   HTML independientemente del env — un call site
                   con detalle sensible (p.ej. path del fichero
                   que fallo al abrir) llegaba al cliente.
                 - `HIX_ErrorSysFallback` (renderer last-resort)
                   mostraba Description/Operation/File sin filtro
                   cuando el template del operador rompia.

               Fix v2.5.19:
                 (1) Nuevo helper `_HixIsDevEnv()` centraliza la
                     lectura de `app.env` (default "dev") +
                     hook publico `HIX_IsDevEnvForTest()`.
                 (2) `HIX_ShowError` JSON: en prod, 5xx sustituye
                     `cDesc` por `HIX_StatusText(nCode)`. 4xx
                     mantiene el mensaje (es informativo, no
                     sensible).
                 (3) `HIX_HttpError`: en prod, 5xx descarta
                     `cDetail` antes de serializar JSON/HTML. 4xx
                     se preserva (Route/Method hints).
                 (4) `HIX_ErrorSysFallback`: en prod omite
                     Description/Operation/File (igual que
                     HIX_ErrorSysProd).

               Dev UX se preserva: todos los detalles siguen
               visibles cuando `app.env=dev` (default).
  Usage      : ./app.exe --cli Audit/H12
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"

FUNCTION HIX_TestAuditH12_Run()
   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL hCfg, cSaveEnv

   HIX_LoadConfig()
   HIX_MetricsInit()

   hCfg := HIX_GetConfig()
   IF ! HB_ISHASH( hCfg )            ; hCfg := { => } ; ENDIF
   IF ! hb_HHasKey( hCfg, "app" )    ; hCfg[ "app" ] := { => } ; ENDIF
   cSaveEnv := hb_HGetDef( hCfg[ "app" ], "env", "dev" )

   TRY
      _SafeRun( hCtx, "H12.env",  {|| _TestEnvHelperProd(          hCtx ) } )
      _SafeRun( hCtx, "H12.env",  {|| _TestEnvHelperDev(           hCtx ) } )
      _SafeRun( hCtx, "H12.show", {|| _TestShowErrorProdHides500Desc( hCtx ) } )
      _SafeRun( hCtx, "H12.show", {|| _TestShowErrorDevKeeps500Desc(  hCtx ) } )
      _SafeRun( hCtx, "H12.http", {|| _TestHttpErrorProdStrips500Detail( hCtx ) } )
      _SafeRun( hCtx, "H12.http", {|| _TestHttpErrorProdKeeps404Detail(  hCtx ) } )
      _SafeRun( hCtx, "H12.http", {|| _TestHttpErrorDevKeeps500Detail(   hCtx ) } )
      _SafeRun( hCtx, "H12.fb",   {|| _TestFallbackProdOmitsInternals(   hCtx ) } )
      _SafeRun( hCtx, "H12.fb",   {|| _TestFallbackDevShowsInternals(    hCtx ) } )
   FINALLY
      HIX_GetConfig()[ "app" ][ "env" ] := cSaveEnv
   END

   HIX_MetricsClose()

RETURN hCtx

STATIC PROCEDURE _SafeRun( hCtx, cTag, bTest )
   LOCAL oErr
   TRY
      Eval( bTest )
   CATCH oErr
      HixTU_Check( hCtx, .F., ;
         cTag + " exception: " + hb_defaultValue( oErr:description, "?" ) + ;
         " @" + hb_defaultValue( oErr:operation, "?" ) + ;
         " file=" + hb_defaultValue( oErr:FileName, "?" ) + ;
         " args=" + hb_jsonEncode( hb_defaultValue( oErr:args, {} ) ), ;
         "sin excepcion", "EXC" )
   END
RETURN

STATIC PROCEDURE _SetEnv( cEnv )
   HIX_GetConfig()[ "app" ][ "env" ] := cEnv
RETURN

// ============================================================
// 1-2. Helper _HixIsDevEnv — expuesto via HIX_IsDevEnvForTest.
// ============================================================
STATIC PROCEDURE _TestEnvHelperProd( hCtx )
   LOCAL lDev
   _SetEnv( "prod" )
   lDev := HIX_IsDevEnvForTest()
   HixTU_Check( hCtx, ! lDev, ;
      "H12.1 env=prod => _HixIsDevEnv() .F.", ".F.", hb_ValToStr( lDev ) )
RETURN

STATIC PROCEDURE _TestEnvHelperDev( hCtx )
   LOCAL lDev
   _SetEnv( "dev" )
   lDev := HIX_IsDevEnvForTest()
   HixTU_Check( hCtx, lDev, ;
      "H12.2 env=dev => _HixIsDevEnv() .T.", ".T.", hb_ValToStr( lDev ) )
RETURN

// ============================================================
// 3-4. HIX_ShowError JSON — 5xx desc se oculta en prod,
//      se preserva en dev.
// ============================================================
STATIC PROCEDURE _TestShowErrorProdHides500Desc( hCtx )
   LOCAL oReq, oErr, hBody, cSensitive

   _SetEnv( "prod" )
   cSensitive := "open failed: c:/secret/pass.dbf lock error"
   oErr := HIX_NewError( cSensitive, "HIX", 500 )

   oReq := TMockReq():New( "GET", "/api/x", "" )
   oReq:hHeaders[ "accept" ] := "application/json"
   HIX_ShowError( oErr, oReq )

   hBody := hb_jsonDecode( oReq:cBodyResp )

   HixTU_Check( hCtx, ValType( hBody ) == "H" .AND. ;
                      ! ( cSensitive $ oReq:cBodyResp ), ;
      "H12.3 prod/5xx: JSON NO filtra oErr:Description", ;
      "sin leak", iif( cSensitive $ oReq:cBodyResp, "LEAK!", "ok" ) )

   HixTU_Check( hCtx, ValType( hBody ) == "H" .AND. ;
                      hb_HGetDef( hBody, "error", "" ) == "Internal Server Error", ;
      "H12.3b prod/5xx: JSON.error = status text", ;
      "Internal Server Error", ;
      hb_HGetDef( hb_defaultValue( hBody, {=>} ), "error", "?" ) )
RETURN

STATIC PROCEDURE _TestShowErrorDevKeeps500Desc( hCtx )
   LOCAL oReq, oErr, hBody, cDesc

   _SetEnv( "dev" )
   cDesc := "dev-detail-xyz-123"
   oErr := HIX_NewError( cDesc, "HIX", 500 )

   oReq := TMockReq():New( "GET", "/api/x", "" )
   oReq:hHeaders[ "accept" ] := "application/json"
   HIX_ShowError( oErr, oReq )

   hBody := hb_jsonDecode( oReq:cBodyResp )

   HixTU_Check( hCtx, ValType( hBody ) == "H" .AND. ;
                      hb_HGetDef( hBody, "error", "" ) == cDesc, ;
      "H12.4 dev/5xx: JSON mantiene descripcion (regresion UX)", ;
      cDesc, hb_HGetDef( hb_defaultValue( hBody, {=>} ), "error", "?" ) )
RETURN

// ============================================================
// 5-7. HIX_HttpError — 5xx detail oculto en prod, 4xx y dev
//      lo conservan.
// ============================================================
STATIC PROCEDURE _TestHttpErrorProdStrips500Detail( hCtx )
   LOCAL oReq, hBody, cSensitive

   _SetEnv( "prod" )
   cSensitive := "stack: c:/app/handlers/pay.prg:142"

   oReq := TMockReq():New( "GET", "/api/pay", "" )
   oReq:hHeaders[ "accept" ] := "application/json"
   HIX_HttpError( oReq, 500, cSensitive )

   hBody := hb_jsonDecode( oReq:cBodyResp )

   HixTU_Check( hCtx, ValType( hBody ) == "H" .AND. ;
                      ! hb_HHasKey( hBody, "detail" ) .AND. ;
                      ! ( cSensitive $ oReq:cBodyResp ), ;
      "H12.5 prod/5xx HttpError: JSON sin 'detail'", ;
      "sin detail", iif( "detail" $ oReq:cBodyResp, "LEAK!", "ok" ) )
RETURN

STATIC PROCEDURE _TestHttpErrorProdKeeps404Detail( hCtx )
   LOCAL oReq, hBody

   _SetEnv( "prod" )

   oReq := TMockReq():New( "GET", "/api/missing", "" )
   oReq:hHeaders[ "accept" ] := "application/json"
   // 404 sin cDetail: HIX_HttpError genera "Route: <path>" automaticamente.
   HIX_HttpError( oReq, 404 )

   hBody := hb_jsonDecode( oReq:cBodyResp )

   HixTU_Check( hCtx, ValType( hBody ) == "H" .AND. ;
                      hb_HHasKey( hBody, "detail" ) .AND. ;
                      "Route:" $ hb_HGetDef( hBody, "detail", "" ), ;
      "H12.6 prod/404 HttpError: conserva 'Route: <path>'", ;
      "Route:...", hb_HGetDef( hb_defaultValue( hBody, {=>} ), "detail", "?" ) )
RETURN

STATIC PROCEDURE _TestHttpErrorDevKeeps500Detail( hCtx )
   LOCAL oReq, hBody, cDetail

   _SetEnv( "dev" )
   cDetail := "dev-trace-abc"

   oReq := TMockReq():New( "GET", "/api/x", "" )
   oReq:hHeaders[ "accept" ] := "application/json"
   HIX_HttpError( oReq, 500, cDetail )

   hBody := hb_jsonDecode( oReq:cBodyResp )

   HixTU_Check( hCtx, ValType( hBody ) == "H" .AND. ;
                      hb_HGetDef( hBody, "detail", "" ) == cDetail, ;
      "H12.7 dev/5xx HttpError: detail preservado (regresion UX)", ;
      cDetail, hb_HGetDef( hb_defaultValue( hBody, {=>} ), "detail", "?" ) )
RETURN

// ============================================================
// 8-9. HIX_ErrorSysFallback — HTML renderer last-resort.
// ============================================================
STATIC PROCEDURE _TestFallbackProdOmitsInternals( hCtx )
   LOCAL oErr, cHtml, cDesc, cOper, cFile

   _SetEnv( "prod" )
   cDesc := "sensitive-desc-aaa"
   cOper := "sensitive-oper-bbb"
   cFile := "c:/secret/path/ccc.prg"
   oErr := HIX_NewError( cDesc, "HIX", 500, cOper, cFile )

   cHtml := HIX_ErrorSysFallback( oErr )

   HixTU_Check( hCtx, ! ( cDesc $ cHtml ) .AND. ;
                      ! ( cOper $ cHtml ) .AND. ;
                      ! ( cFile $ cHtml ), ;
      "H12.8 prod fallback HTML: sin Description/Operation/File", ;
      "sin leak", "LEAK: " + ;
      iif( cDesc $ cHtml, "desc ", "" ) + ;
      iif( cOper $ cHtml, "oper ", "" ) + ;
      iif( cFile $ cHtml, "file ", "" ) )
RETURN

STATIC PROCEDURE _TestFallbackDevShowsInternals( hCtx )
   LOCAL oErr, cHtml, cDesc

   _SetEnv( "dev" )
   cDesc := "dev-fallback-desc-zzz"
   oErr := HIX_NewError( cDesc, "HIX", 500, "op", "f.prg" )

   cHtml := HIX_ErrorSysFallback( oErr )

   HixTU_Check( hCtx, cDesc $ cHtml, ;
      "H12.9 dev fallback HTML: muestra Description (regresion UX)", ;
      "visible", iif( cDesc $ cHtml, "visible", "oculto!" ) )
RETURN
