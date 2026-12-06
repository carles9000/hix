/*-----------------------------------------------------------
  File ......: hix_test_audit_e7.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding E7 — "Route reload
               pierde rutas en vuelo / JSON roto es silencioso".

               Fix v2.5.45:
                 - Extraida HIX_RouteReloadParse(cRoutesDir) como helper
                   publico y puro (no muta s_hRoutes).
                 - hb_jsonDecode retorna nBytes==0 cuando el JSON es
                   invalido; antes se ignoraba y el reload reportaba
                   ok=.T. aunque un atacante corrompiera routes/*.json.
                 - Ahora cada fichero invalido se registra en
                   errors: { file, reason }. Caller inspecciona y aborta.
                 - _HixSysRouteReload: si errors no vacio -> 400 con
                   detalle, NO hace swap de s_hRoutes.

               Invariantes validados:
                 1) Dir inexistente -> { loaded=0, errors=[] }.
                 2) JSON roto       -> errors contiene { file, reason="invalid JSON" }.
                 3) Root objeto {}  -> errors contiene reason="root is not an array".
                 4) JSON valido con ruta OK -> routes contiene la entrada, loaded=1.
                 5) Un fichero roto NO contamina las rutas de otros ficheros validos.
                 6) Ruta con nombre "hix.foo" se descarta (no se puede inyectar sistema).

  Usage      : ./app.exe --cli Audit/E7
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_const.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditE7_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL cTmp

   HIX_MetricsInit()

   // Dir temporal para ficheros de test
   cTmp := _E7_MkTmpDir()

   TRY
      _SafeE7( hCtx, "E7.nonexistent.dir",    {|| _E7_NonExistent( hCtx ) } )
      _SafeE7( hCtx, "E7.invalid.json",       {|| _E7_InvalidJson(  hCtx, cTmp ) } )
      _SafeE7( hCtx, "E7.root.not.array",     {|| _E7_RootNotArr(   hCtx, cTmp ) } )
      _SafeE7( hCtx, "E7.valid.loads",        {|| _E7_ValidLoads(   hCtx, cTmp ) } )
      _SafeE7( hCtx, "E7.partial.failure",    {|| _E7_Partial(      hCtx, cTmp ) } )
      _SafeE7( hCtx, "E7.reject.hix.names",   {|| _E7_RejectSysName( hCtx, cTmp ) } )
   FINALLY
      _E7_RmTmpDir( cTmp )
   END

   HIX_MetricsClose()

RETURN hCtx


STATIC PROCEDURE _SafeE7( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


STATIC FUNCTION _E7_MkTmpDir()

   LOCAL cTmp := hb_DirTemp() + "hix_e7_" + hb_NToS( hb_randomInt( 1, 999999 ) )

   hb_vfDirMake( cTmp )

RETURN cTmp


STATIC PROCEDURE _E7_RmTmpDir( cDir )

   LOCAL aFiles, aFile

   IF ! hb_vfDirExists( cDir ) ; RETURN ; ENDIF

   aFiles := hb_vfDirectory( cDir + hb_ps() + "*" )
   FOR EACH aFile IN aFiles
      hb_vfErase( cDir + hb_ps() + aFile[ 1 ] )
   NEXT
   hb_vfDirRemove( cDir )

RETURN


STATIC PROCEDURE _E7_CleanDir( cDir )

   LOCAL aFiles, aFile

   aFiles := hb_vfDirectory( cDir + hb_ps() + "*" )
   FOR EACH aFile IN aFiles
      hb_vfErase( cDir + hb_ps() + aFile[ 1 ] )
   NEXT

RETURN


// ============================================================
// _E7_NonExistent — dir inexistente -> { loaded=0, errors=[] }
// ============================================================
STATIC PROCEDURE _E7_NonExistent( hCtx )

   LOCAL hRes := HIX_RouteReloadParse( "c:\\nonexistent_dir_e7_" + hb_NToS( hb_randomInt( 1, 999999 ) ) )

   HixTU_Check( hCtx, ValType( hRes ) == "H" .AND. hRes[ "loaded" ] == 0, ;
      "E7: dir inexistente -> loaded=0", 0, hRes[ "loaded" ] )

   HixTU_Check( hCtx, Len( hRes[ "errors" ] ) == 0, ;
      "E7: dir inexistente -> sin errores", 0, Len( hRes[ "errors" ] ) )

RETURN


// ============================================================
// _E7_InvalidJson — fichero con JSON roto -> error "invalid JSON"
// ============================================================
STATIC PROCEDURE _E7_InvalidJson( hCtx, cTmp )

   LOCAL hRes

   _E7_CleanDir( cTmp )
   hb_MemoWrit( cTmp + hb_ps() + "broken.json", "{ this is not json" )

   hRes := HIX_RouteReloadParse( cTmp )

   HixTU_Check( hCtx, Len( hRes[ "errors" ] ) == 1, ;
      "E7: JSON roto -> 1 error", 1, Len( hRes[ "errors" ] ) )

   HixTU_Check( hCtx, hRes[ "errors" ][ 1 ][ "reason" ] == "invalid JSON", ;
      "E7: reason = 'invalid JSON'", "invalid JSON", hRes[ "errors" ][ 1 ][ "reason" ] )

   HixTU_Check( hCtx, hRes[ "errors" ][ 1 ][ "file" ] == "broken.json", ;
      "E7: file = 'broken.json'", "broken.json", hRes[ "errors" ][ 1 ][ "file" ] )

   HixTU_Check( hCtx, hRes[ "loaded" ] == 0, ;
      "E7: con JSON roto, loaded=0", 0, hRes[ "loaded" ] )

RETURN


// ============================================================
// _E7_RootNotArr — JSON valido pero root objeto -> error
// ============================================================
STATIC PROCEDURE _E7_RootNotArr( hCtx, cTmp )

   LOCAL hRes

   _E7_CleanDir( cTmp )
   hb_MemoWrit( cTmp + hb_ps() + "obj_root.json", '{"foo":"bar"}' )

   hRes := HIX_RouteReloadParse( cTmp )

   HixTU_Check( hCtx, Len( hRes[ "errors" ] ) == 1, ;
      "E7: root objeto -> 1 error", 1, Len( hRes[ "errors" ] ) )

   HixTU_Check( hCtx, hRes[ "errors" ][ 1 ][ "reason" ] == "root is not an array", ;
      "E7: reason = 'root is not an array'", "root is not an array", ;
      hRes[ "errors" ][ 1 ][ "reason" ] )

RETURN


// ============================================================
// _E7_ValidLoads — JSON valido con una ruta -> loaded=1, sin errors
// ============================================================
STATIC PROCEDURE _E7_ValidLoads( hCtx, cTmp )

   LOCAL hRes

   _E7_CleanDir( cTmp )
   hb_MemoWrit( cTmp + hb_ps() + "ok.json", ;
      '[{"name":"e7.ok","url":"/e7/ok","action":"nop","method":"GET"}]' )

   hRes := HIX_RouteReloadParse( cTmp )

   HixTU_Check( hCtx, hRes[ "loaded" ] == 1, ;
      "E7: JSON valido con 1 ruta -> loaded=1", 1, hRes[ "loaded" ] )

   HixTU_Check( hCtx, Len( hRes[ "errors" ] ) == 0, ;
      "E7: JSON valido -> sin errores", 0, Len( hRes[ "errors" ] ) )

   HixTU_Check( hCtx, hb_HHasKey( hRes[ "routes" ], "e7.ok" ), ;
      "E7: routes contiene la entrada parseada", .T., hb_HHasKey( hRes[ "routes" ], "e7.ok" ) )

RETURN


// ============================================================
// _E7_Partial — 1 fichero roto + 1 fichero valido:
//   loaded=1, errors=1. No se contaminan.
// ============================================================
STATIC PROCEDURE _E7_Partial( hCtx, cTmp )

   LOCAL hRes

   _E7_CleanDir( cTmp )
   hb_MemoWrit( cTmp + hb_ps() + "bad.json",  "not json at all" )
   hb_MemoWrit( cTmp + hb_ps() + "good.json", ;
      '[{"name":"e7.partial","url":"/e7/p","action":"nop","method":"GET"}]' )

   hRes := HIX_RouteReloadParse( cTmp )

   HixTU_Check( hCtx, hRes[ "loaded" ] == 1, ;
      "E7: parcial -> 1 valido carga", 1, hRes[ "loaded" ] )

   HixTU_Check( hCtx, Len( hRes[ "errors" ] ) == 1, ;
      "E7: parcial -> 1 roto registrado", 1, Len( hRes[ "errors" ] ) )

   HixTU_Check( hCtx, hb_HHasKey( hRes[ "routes" ], "e7.partial" ), ;
      "E7: valida NO contaminada por roto", .T., hb_HHasKey( hRes[ "routes" ], "e7.partial" ) )

RETURN


// ============================================================
// _E7_RejectSysName — rutas con name "hix.*" se descartan (inyeccion)
// ============================================================
STATIC PROCEDURE _E7_RejectSysName( hCtx, cTmp )

   LOCAL hRes

   _E7_CleanDir( cTmp )
   hb_MemoWrit( cTmp + hb_ps() + "evil.json", ;
      '[{"name":"hix.stop","url":"/evil","action":"evil","method":"GET"}]' )

   hRes := HIX_RouteReloadParse( cTmp )

   HixTU_Check( hCtx, ! hb_HHasKey( hRes[ "routes" ], "hix.stop" ), ;
      "E7: name 'hix.*' se descarta", .F., hb_HHasKey( hRes[ "routes" ], "hix.stop" ) )

   HixTU_Check( hCtx, hRes[ "loaded" ] == 0, ;
      "E7: ruta 'hix.*' no suma a loaded", 0, hRes[ "loaded" ] )

RETURN
