/*-----------------------------------------------------------
  File .......: hix_test_m01.prg
  Author.....: Charly 9000
  Created....: 2026-12-12
  Description: Unit test for security audit finding M-01 — claves
               declaradas en defaults pero sin overlay en el
               validator.

               Ejemplo canónico: `security.host_prefix`.
                 - hix_config_data.prg:141 declara el default (.F.).
                 - hix_config_data.prg:310 lo escribe en el hash.
                 - La sección de overlay (hix_config_data.prg
                   ~líneas 350-440) NUNCA mergea `security.host_prefix`
                   desde el hix.json del usuario.
               Resultado: un operador que active `host_prefix: true`
               en su `hix.json` no consigue efecto; el valor se
               descarta en la primera recarga.

               Mismo patrón que C-01 pero sin impacto crítico porque
               el default ya es "seguro" (`.F.`). Aun así, es
               engañoso: la clave aparece en la config, pero no
               hace nada.

               Invariante (post-fix):
                 1) Si hix.json trae `security.host_prefix: true`,
                    UConfig("security","host_prefix") debe
                    devolver .T. tras LoadConfig.

               Bug actual: el valor se descarta.

  Usage      : ./app.exe --cli M01
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestM01_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL cTmpDir, cTmpFile

   HIX_MetricsInit()

   cTmpDir  := hb_DirBase() + "tmp_m01" + hb_ps()
   cTmpFile := cTmpDir + "hix.json"

   hb_DirCreate( cTmpDir )

   TRY
      _SafeM01( hCtx, "M01.host_prefix_merged", {|| _M01_HostPrefixMerged( hCtx, cTmpFile ) } )
   FINALLY
      IF File( cTmpFile ) ; FErase( cTmpFile ) ; ENDIF
      hb_DirRemoveAll( cTmpDir )

      HIX_MetricsClose()
   END

RETURN hCtx


STATIC PROCEDURE _SafeM01( hCtx, cTag, bTest )

   LOCAL oError, cDetail

   TRY
      Eval( bTest )
   CATCH oError
      cDetail := oError:description
      HixTU_Check( hCtx, .F., cTag + " threw: " + cDetail, "no throw", cDetail )
   END

RETURN


STATIC PROCEDURE _M01_HostPrefixMerged( hCtx, cTmpFile )

   LOCAL hCfg, lVal

   hCfg := { ;
      "server"   => { "host" => "127.0.0.1", "port" => 9999 }, ;
      "app"      => { "env" => "prod" }, ;
      "security" => { "host_prefix" => .T. } ;
   }

   hb_MemoWrit( cTmpFile, hb_jsonEncode( hCfg, .T. ) )
   HIX_LoadConfig( cTmpFile, .T. )

   lVal := UConfig( "security", "host_prefix", .F. )

   HixTU_Check( hCtx, lVal == .T., ;
      "M01: security.host_prefix declarado en hix.json debe mergearse", ;
      ".T.", iif( lVal, ".T.", ".F." ) )

RETURN
