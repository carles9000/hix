/*-----------------------------------------------------------
  File ......: hix_test_audit_f6.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding F6 — "UView_Css/Js
               inyectan nombre sin escapar + sin validar below-root".

               Fix v2.5.54:
                 - `_HixViewAssetSafe` rechaza traversal/absolutos/
                   null-byte/CRLF antes de resolver el path.
                 - `_HixViewAssetBelow` chequea que el fichero resuelto
                   queda bajo el root del asset tras normalizar
                   separadores.
                 - El href/src se emite con `UHtmlEncode` sobre el
                   nombre (previene atributo-injection).

               Invariantes:
                 1) Nombre simple "app.css" ok.
                 2) Subdir "vendor/bootstrap.css" ok.
                 3) Traversal "../secret.css" => "".
                 4) Absoluto "/etc/passwd" => "".
                 5) Drive "C:/x.css" => "".
                 6) Null-byte "a.css\0.php" => sanitizado a "a.css.php".
                 7) CR/LF => stripped.
                 8) Vacio / NIL / solo "." => "".
                 9) BelowRoot sibling con mismo prefijo literal => NO.
                10) BelowRoot case-insensitive en Windows.

  Usage      : ./app.exe --cli Audit/F6
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditF6_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _SafeF6( hCtx, "F6.safe.simple",      {|| _F6_Simple( hCtx )      } )
      _SafeF6( hCtx, "F6.safe.subdir",      {|| _F6_Subdir( hCtx )      } )
      _SafeF6( hCtx, "F6.reject.traversal", {|| _F6_Traversal( hCtx )   } )
      _SafeF6( hCtx, "F6.reject.absolute",  {|| _F6_Absolute( hCtx )    } )
      _SafeF6( hCtx, "F6.reject.drive",     {|| _F6_Drive( hCtx )       } )
      _SafeF6( hCtx, "F6.strip.nullbyte",   {|| _F6_NullByte( hCtx )    } )
      _SafeF6( hCtx, "F6.strip.crlf",       {|| _F6_CRLF( hCtx )        } )
      _SafeF6( hCtx, "F6.reject.empty",     {|| _F6_Empty( hCtx )       } )
      _SafeF6( hCtx, "F6.below.sibling",    {|| _F6_BelowSibling( hCtx )} )
      _SafeF6( hCtx, "F6.below.caseins",    {|| _F6_BelowCase( hCtx )   } )
   FINALLY
      HIX_MetricsClose()
   END

RETURN hCtx


STATIC PROCEDURE _SafeF6( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


STATIC PROCEDURE _F6_Simple( hCtx )
   LOCAL cOut := HIX_ViewAssetSafe( "app.css" )
   HixTU_Check( hCtx, cOut == "app.css", "F6: nombre simple ok", "app.css", cOut )
RETURN

STATIC PROCEDURE _F6_Subdir( hCtx )
   LOCAL cOut := HIX_ViewAssetSafe( "vendor/bootstrap.css" )
   HixTU_Check( hCtx, cOut == "vendor/bootstrap.css", ;
      "F6: subdir ok", "vendor/bootstrap.css", cOut )
RETURN

STATIC PROCEDURE _F6_Traversal( hCtx )
   LOCAL cOut1 := HIX_ViewAssetSafe( "../secret.css" )
   LOCAL cOut2 := HIX_ViewAssetSafe( "vendor/../../etc.css" )
   LOCAL cOut3 := HIX_ViewAssetSafe( "a/..\b.css" )   // backslash variant

   HixTU_Check( hCtx, Empty( cOut1 ), "F6: ../secret.css rechazado", "", cOut1 )
   HixTU_Check( hCtx, Empty( cOut2 ), "F6: vendor/../../etc.css rechazado", "", cOut2 )
   HixTU_Check( hCtx, Empty( cOut3 ), "F6: a/..\b.css (mixed sep) rechazado", "", cOut3 )
RETURN

STATIC PROCEDURE _F6_Absolute( hCtx )
   LOCAL cOut1 := HIX_ViewAssetSafe( "/etc/passwd" )
   LOCAL cOut2 := HIX_ViewAssetSafe( "\windows\system32\config" )

   HixTU_Check( hCtx, Empty( cOut1 ), "F6: /etc/passwd rechazado", "", cOut1 )
   HixTU_Check( hCtx, Empty( cOut2 ), "F6: \windows\... rechazado", "", cOut2 )
RETURN

STATIC PROCEDURE _F6_Drive( hCtx )
   LOCAL cOut1 := HIX_ViewAssetSafe( "C:/x.css" )
   LOCAL cOut2 := HIX_ViewAssetSafe( "D:\y.js" )

   HixTU_Check( hCtx, Empty( cOut1 ), "F6: C:/x.css rechazado", "", cOut1 )
   HixTU_Check( hCtx, Empty( cOut2 ), "F6: D:\y.js rechazado", "", cOut2 )
RETURN

STATIC PROCEDURE _F6_NullByte( hCtx )
   LOCAL cOut := HIX_ViewAssetSafe( "app.css" + Chr( 0 ) + ".php" )
   HixTU_Check( hCtx, cOut == "app.css.php", ;
      "F6: null-byte stripped", "app.css.php", cOut )
RETURN

STATIC PROCEDURE _F6_CRLF( hCtx )
   LOCAL cOut := HIX_ViewAssetSafe( "app" + Chr( 13 ) + Chr( 10 ) + ".css" )
   HixTU_Check( hCtx, cOut == "app.css", ;
      "F6: CR/LF stripped", "app.css", cOut )
RETURN

STATIC PROCEDURE _F6_Empty( hCtx )
   LOCAL c1 := HIX_ViewAssetSafe( "" )
   LOCAL c2 := HIX_ViewAssetSafe( NIL )
   LOCAL c3 := HIX_ViewAssetSafe( "." )
   LOCAL c4 := HIX_ViewAssetSafe( ".." )

   HixTU_Check( hCtx, Empty( c1 ), "F6: '' rechazado", "", c1 )
   HixTU_Check( hCtx, Empty( c2 ), "F6: NIL rechazado", "", c2 )
   HixTU_Check( hCtx, Empty( c3 ), "F6: '.' rechazado", "", c3 )
   HixTU_Check( hCtx, Empty( c4 ), "F6: '..' rechazado", "", c4 )
RETURN

STATIC PROCEDURE _F6_BelowSibling( hCtx )
   LOCAL lBelow := HIX_ViewAssetBelow( "C:/www/public/css_evil/x.css", ;
                                        "C:/www/public/css/" )
   HixTU_Check( hCtx, ! lBelow, ;
      "F6: sibling con prefijo literal NO queda below root", .F., lBelow )
RETURN

STATIC PROCEDURE _F6_BelowCase( hCtx )
   LOCAL lBelow := HIX_ViewAssetBelow( "C:\WWW\PUBLIC\css\app.css", ;
                                        "c:/www/public/css/" )
   HixTU_Check( hCtx, lBelow, ;
      "F6: case-insensitive en Windows", .T., lBelow )
RETURN
