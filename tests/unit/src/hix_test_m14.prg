/*-----------------------------------------------------------
  File .......: hix_test_m14.prg
  Author.....: Charly 9000
  Created....: 2026-12-12
  Description: Unit test for security audit finding M-14 — TLS de BD
               no forzado por defecto.

               Root cause: wdo_mysql y wdo_pg dejaban ssl_mode/
               sslmode vacio por defecto. libpq cae a "prefer" y
               libmysql negocia sin TLS, aceptando downgrade. Un
               servidor remoto comprometido puede obligar TCP
               plano y leer credenciales en claro.

               Invariantes (post-fix):
                 1) _WdoPgHostIsLoopback y _WdoMySqlHostIsLoopback
                    reconocen 127.0.0.1, ::1, localhost y 127.*.
                 2) Hostnames publicos (ejemplo "db.example.com",
                    IP 10.0.0.1) no son loopback.

  Usage      : ./app.exe --cli M14
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestM14_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _SafeM14( hCtx, "M14.pg_loopback_classification",    {|| _M14_PgLoopback( hCtx )    } )
      _SafeM14( hCtx, "M14.mysql_loopback_classification", {|| _M14_MySqlLoopback( hCtx ) } )
   FINALLY
      HIX_MetricsClose()
   END

RETURN hCtx


STATIC PROCEDURE _SafeM14( hCtx, cTag, bTest )

   LOCAL oError, cDetail

   TRY
      Eval( bTest )
   CATCH oError
      cDetail := oError:description
      HixTU_Check( hCtx, .F., cTag + " threw: " + cDetail, "no throw", cDetail )
   END

RETURN


STATIC PROCEDURE _M14_PgLoopback( hCtx )

   HixTU_Check( hCtx, _WdoPgHostIsLoopback( "127.0.0.1" ),      "M14: PG 127.0.0.1 es loopback",      ".T.", iif( _WdoPgHostIsLoopback( "127.0.0.1" ),      ".T.", ".F." ) )
   HixTU_Check( hCtx, _WdoPgHostIsLoopback( "localhost" ),       "M14: PG localhost es loopback",      ".T.", iif( _WdoPgHostIsLoopback( "localhost" ),       ".T.", ".F." ) )
   HixTU_Check( hCtx, _WdoPgHostIsLoopback( "::1" ),             "M14: PG ::1 es loopback",             ".T.", iif( _WdoPgHostIsLoopback( "::1" ),             ".T.", ".F." ) )
   HixTU_Check( hCtx, _WdoPgHostIsLoopback( "127.10.20.30" ),    "M14: PG 127.*.*.* es loopback",       ".T.", iif( _WdoPgHostIsLoopback( "127.10.20.30" ),    ".T.", ".F." ) )
   HixTU_Check( hCtx, ! _WdoPgHostIsLoopback( "db.example.com" ), "M14: PG hostname publico no es loopback", ".T.", iif( ! _WdoPgHostIsLoopback( "db.example.com" ), ".T.", ".F." ) )
   HixTU_Check( hCtx, ! _WdoPgHostIsLoopback( "10.0.0.1" ),       "M14: PG IP privada no es loopback",       ".T.", iif( ! _WdoPgHostIsLoopback( "10.0.0.1" ),       ".T.", ".F." ) )

RETURN


STATIC PROCEDURE _M14_MySqlLoopback( hCtx )

   HixTU_Check( hCtx, _WdoMySqlHostIsLoopback( "127.0.0.1" ),      "M14: MySQL 127.0.0.1 es loopback",      ".T.", iif( _WdoMySqlHostIsLoopback( "127.0.0.1" ),      ".T.", ".F." ) )
   HixTU_Check( hCtx, _WdoMySqlHostIsLoopback( "localhost" ),       "M14: MySQL localhost es loopback",      ".T.", iif( _WdoMySqlHostIsLoopback( "localhost" ),       ".T.", ".F." ) )
   HixTU_Check( hCtx, _WdoMySqlHostIsLoopback( "::1" ),             "M14: MySQL ::1 es loopback",             ".T.", iif( _WdoMySqlHostIsLoopback( "::1" ),             ".T.", ".F." ) )
   HixTU_Check( hCtx, _WdoMySqlHostIsLoopback( "127.1.1.1" ),       "M14: MySQL 127.*.*.* es loopback",       ".T.", iif( _WdoMySqlHostIsLoopback( "127.1.1.1" ),       ".T.", ".F." ) )
   HixTU_Check( hCtx, ! _WdoMySqlHostIsLoopback( "db.example.com" ), "M14: MySQL hostname publico no es loopback", ".T.", iif( ! _WdoMySqlHostIsLoopback( "db.example.com" ), ".T.", ".F." ) )
   HixTU_Check( hCtx, ! _WdoMySqlHostIsLoopback( "10.0.0.1" ),       "M14: MySQL IP privada no es loopback",       ".T.", iif( ! _WdoMySqlHostIsLoopback( "10.0.0.1" ),       ".T.", ".F." ) )

RETURN
