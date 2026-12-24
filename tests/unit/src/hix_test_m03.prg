/*-----------------------------------------------------------
  File .......: hix_test_m03.prg
  Author.....: Charly 9000
  Created....: 2026-12-12
  Description: Unit test for security audit finding M-03 — exposición
               por defecto en env=prod.

               Root cause: los defaults son permisivos (admin.enabled
               = .T., monitor.enabled = .T., server.ssl = .F.) y el
               boot no valida que el operador haya configurado
               credenciales. Un hix.json con env=prod + admin sin
               user/password expone el panel sin protección.

               Invariantes (post-fix):
                 1) env=prod + admin.enabled=.T. + user=''/password='' +
                    passhash='' → HIX_ValidConfig desactiva admin.
                 2) env=dev deja la config intacta (default dev/local).
                 3) env=prod con admin.user y admin.password configurados
                    mantiene admin habilitado.

               Bug actual: ninguna validación — el panel queda abierto
               con cualquier credencial vacía.

  Usage      : ./app.exe --cli M03
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestM03_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL cTmpDir, cTmpFile

   HIX_MetricsInit()

   cTmpDir  := hb_DirBase() + "tmp_m03" + hb_ps()
   cTmpFile := cTmpDir + "hix.json"

   hb_DirCreate( cTmpDir )

   TRY
      _SafeM03( hCtx, "M03.prod_no_creds_disables_admin", {|| _M03_ProdNoCreds( hCtx, cTmpFile ) } )
      _SafeM03( hCtx, "M03.dev_leaves_admin_alone",       {|| _M03_DevKeepsAdmin( hCtx, cTmpFile ) } )
      _SafeM03( hCtx, "M03.prod_with_creds_keeps_admin",  {|| _M03_ProdWithCreds( hCtx, cTmpFile ) } )
   FINALLY
      IF File( cTmpFile ) ; FErase( cTmpFile ) ; ENDIF
      hb_DirRemoveAll( cTmpDir )

      HIX_MetricsClose()
   END

RETURN hCtx


STATIC PROCEDURE _SafeM03( hCtx, cTag, bTest )

   LOCAL oError, cDetail

   TRY
      Eval( bTest )
   CATCH oError
      cDetail := oError:description
      HixTU_Check( hCtx, .F., cTag + " threw: " + cDetail, "no throw", cDetail )
   END

RETURN


STATIC FUNCTION _WriteCfg( cFile, hCfg )
   hb_MemoWrit( cFile, hb_jsonEncode( hCfg, .T. ) )
   HIX_LoadConfig( cFile, .T. )
RETURN HIX_GetConfig()


STATIC PROCEDURE _M03_ProdNoCreds( hCtx, cTmpFile )

   LOCAL hCfg, lEnabled

   hCfg := _WriteCfg( cTmpFile, { ;
      "server" => { "host" => "127.0.0.1", "port" => 9999 }, ;
      "app"    => { "env" => "prod" }, ;
      "admin"  => { "enabled" => .T., "user" => "", "password" => "" } ;
   } )

   lEnabled := hCfg[ "admin" ][ "enabled" ]

   HixTU_Check( hCtx, lEnabled == .F., ;
      "M03: env=prod + admin sin credenciales → admin.enabled forzado a .F.", ;
      ".F.", iif( lEnabled, ".T.", ".F." ) )

RETURN


STATIC PROCEDURE _M03_DevKeepsAdmin( hCtx, cTmpFile )

   LOCAL hCfg, lEnabled

   hCfg := _WriteCfg( cTmpFile, { ;
      "server" => { "host" => "127.0.0.1", "port" => 9999 }, ;
      "app"    => { "env" => "dev" }, ;
      "admin"  => { "enabled" => .T., "user" => "", "password" => "" } ;
   } )

   lEnabled := hCfg[ "admin" ][ "enabled" ]

   HixTU_Check( hCtx, lEnabled == .T., ;
      "M03: env=dev no toca admin.enabled (modo local)", ;
      ".T.", iif( lEnabled, ".T.", ".F." ) )

RETURN


STATIC PROCEDURE _M03_ProdWithCreds( hCtx, cTmpFile )

   LOCAL hCfg, lEnabled

   hCfg := _WriteCfg( cTmpFile, { ;
      "server" => { "host" => "127.0.0.1", "port" => 9999 }, ;
      "app"    => { "env" => "prod" }, ;
      "admin"  => { "enabled" => .T., "user" => "admin", "password" => "s3cret-pass-very-long" } ;
   } )

   lEnabled := hCfg[ "admin" ][ "enabled" ]

   HixTU_Check( hCtx, lEnabled == .T., ;
      "M03: env=prod con admin.user y admin.password → admin sigue habilitado", ;
      ".T.", iif( lEnabled, ".T.", ".F." ) )

RETURN
