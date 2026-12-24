/*-----------------------------------------------------------
  File .......: hix_test_m11.prg
  Author.....: Charly 9000
  Created....: 2026-12-13
  Description: Unit test for security audit finding M-11 — blacklist
               incompleta de extensiones servibles como estatico.

               Root cause: la blacklist pre-audit (dbf/cdx/fpt/hbp/
               hbx/hbh/pem/key...) no incluia config (json/ini/
               yaml/toml/conf/cfg), logs ni dumps (log/sql/sqlite/
               db) ni otros formatos sensibles (xml/env). Un
               request a /www/config.json o /www/app.log en un
               deploy con www/ "blando" devolvia los contenidos.

               Invariantes (post-fix):
                 1) Extensiones previas (dbf, hbp, pem...) siguen
                    bloqueadas.
                 2) Extensiones nuevas (json, ini, log, sql, db,
                    xml, env...) estan bloqueadas.
                 3) Extensiones servibles (html, css, js, png...)
                    NO estan bloqueadas.
                 4) Case-insensitive: "Config.JSON" tambien se
                    bloquea.

  Usage      : ./app.exe --cli M11
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestM11_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _SafeM11( hCtx, "M11.legacy_blocked",   {|| _M11_LegacyBlocked( hCtx )  } )
      _SafeM11( hCtx, "M11.new_blocked",      {|| _M11_NewBlocked( hCtx )     } )
      _SafeM11( hCtx, "M11.servable_allowed", {|| _M11_Servable( hCtx )       } )
      _SafeM11( hCtx, "M11.case_insensitive", {|| _M11_CaseInsensitive( hCtx )} )
   FINALLY
      HIX_MetricsClose()
   END

RETURN hCtx


STATIC PROCEDURE _SafeM11( hCtx, cTag, bTest )

   LOCAL oError, cDetail

   TRY
      Eval( bTest )
   CATCH oError
      cDetail := oError:description
      HixTU_Check( hCtx, .F., cTag + " threw: " + cDetail, "no throw", cDetail )
   END

RETURN


STATIC PROCEDURE _M11_LegacyBlocked( hCtx )

   LOCAL aLegacy := { "dbf", "cdx", "hbp", "hbx", "hbh", "ch", ;
                      "bak", "pem", "key", "crt", "pfx" }
   LOCAL cExt

   FOR EACH cExt IN aLegacy
      HixTU_Check( hCtx, HIX_ExtBlacklisted( "x." + cExt ), ;
         "M11: " + cExt + " sigue bloqueado", ".T.", ;
         iif( HIX_ExtBlacklisted( "x." + cExt ), ".T.", ".F." ) )
   NEXT

RETURN


STATIC PROCEDURE _M11_NewBlocked( hCtx )

   LOCAL aNew := { "json", "ini", "yaml", "yml", "toml", "conf", "cfg", ;
                   "log", "sql", "sqlite", "db", "xml", "env" }
   LOCAL cExt

   FOR EACH cExt IN aNew
      HixTU_Check( hCtx, HIX_ExtBlacklisted( "x." + cExt ), ;
         "M11: nueva ext " + cExt + " bloqueada", ".T.", ;
         iif( HIX_ExtBlacklisted( "x." + cExt ), ".T.", ".F." ) )
   NEXT

RETURN


STATIC PROCEDURE _M11_Servable( hCtx )

   LOCAL aOk := { "html", "htm", "css", "js", "mjs", "png", "jpg", ;
                  "jpeg", "gif", "svg", "ico", "woff", "woff2", "ttf" }
   LOCAL cExt

   FOR EACH cExt IN aOk
      HixTU_Check( hCtx, ! HIX_ExtBlacklisted( "x." + cExt ), ;
         "M11: " + cExt + " sigue servible", ".F.", ;
         iif( HIX_ExtBlacklisted( "x." + cExt ), ".T.", ".F." ) )
   NEXT

RETURN


STATIC PROCEDURE _M11_CaseInsensitive( hCtx )

   HixTU_Check( hCtx, HIX_ExtBlacklisted( "Config.JSON" ), ;
      "M11: .JSON bloqueado (uppercase)", ".T.", ;
      iif( HIX_ExtBlacklisted( "Config.JSON" ), ".T.", ".F." ) )

   HixTU_Check( hCtx, HIX_ExtBlacklisted( "APP.Log" ), ;
      "M11: .Log bloqueado (mixed case)", ".T.", ;
      iif( HIX_ExtBlacklisted( "APP.Log" ), ".T.", ".F." ) )

   HixTU_Check( hCtx, HIX_ExtBlacklisted( "DUMP.SQL" ), ;
      "M11: .SQL bloqueado (uppercase)", ".T.", ;
      iif( HIX_ExtBlacklisted( "DUMP.SQL" ), ".T.", ".F." ) )

RETURN
