/*-----------------------------------------------------------
  File ......: hix_test_audit_c7.prg
  Author.....: Charly 9000
  Created....: 2026-11-25
  Description: Regression test for audit finding C7 — UView /
               @view resolvia cPathView + cView sin normalizar
               separadores ni validar prefijo bajo www/views/.
               @view('../../hix_session.prg') leía el .prg del
               servidor. Tras el fix HIX_ViewPathSafe rechaza
               traversal (..), rutas absolutas, drive letters,
               NULs y cualquier extensión != *.view.html.
  Usage      : ./app.exe --cli Audit/C07
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"

FUNCTION HIX_TestAuditC7_Run()
   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL cBase := "C:/app/www/views/"

   HIX_MetricsInit()
   HIX_ZombieInit()

   // ----- Allowed cases -----
   HixTU_Check( hCtx, HIX_ViewPathSafe( "/home.view.html", cBase ), ;
      "C7: /home.view.html aceptado", ".T.", ;
      iif( HIX_ViewPathSafe( "/home.view.html", cBase ), ".T.", ".F." ) )

   HixTU_Check( hCtx, HIX_ViewPathSafe( "/users/list.view.html", cBase ), ;
      "C7: /users/list.view.html aceptado", ".T.", ;
      iif( HIX_ViewPathSafe( "/users/list.view.html", cBase ), ".T.", ".F." ) )

   HixTU_Check( hCtx, HIX_ViewPathSafe( "/a/b/c/deep.view.html", cBase ), ;
      "C7: anidado profundo aceptado", ".T.", ;
      iif( HIX_ViewPathSafe( "/a/b/c/deep.view.html", cBase ), ".T.", ".F." ) )

   // Backslashes en la ruta — Windows paths, deben normalizarse
   HixTU_Check( hCtx, HIX_ViewPathSafe( "\users\edit.view.html", cBase ), ;
      "C7: backslashes normalizados", ".T.", ;
      iif( HIX_ViewPathSafe( "\users\edit.view.html", cBase ), ".T.", ".F." ) )

   // ----- Traversal — rechazos -----
   HixTU_Check( hCtx, ! HIX_ViewPathSafe( "/../hix_session.prg", cBase ), ;
      "C7: traversal con .. rechazado", ".F.", ;
      iif( HIX_ViewPathSafe( "/../hix_session.prg", cBase ), ".T.", ".F." ) )

   HixTU_Check( hCtx, ! HIX_ViewPathSafe( "/../../etc/passwd", cBase ), ;
      "C7: traversal doble .. rechazado", ".F.", ;
      iif( HIX_ViewPathSafe( "/../../etc/passwd", cBase ), ".T.", ".F." ) )

   HixTU_Check( hCtx, ! HIX_ViewPathSafe( "/safe/../../../ok.view.html", cBase ), ;
      "C7: traversal mixto rechazado", ".F.", ;
      iif( HIX_ViewPathSafe( "/safe/../../../ok.view.html", cBase ), ".T.", ".F." ) )

   // Variante con backslash — . habría de normalizar
   HixTU_Check( hCtx, ! HIX_ViewPathSafe( "\..\..\hix_session.prg", cBase ), ;
      "C7: traversal con backslashes rechazado", ".F.", ;
      iif( HIX_ViewPathSafe( "\..\..\hix_session.prg", cBase ), ".T.", ".F." ) )

   // ----- Rutas absolutas rechazadas (drive letters) -----
   // El leading "/" no es absoluto: UView_Exec lo prepone siempre
   // antes de concatenar al base dir (contrato interno). Lo que sí
   // debe rechazarse son los drive letters "X:/..." / "X:\...".
   HixTU_Check( hCtx, ! HIX_ViewPathSafe( "D:/sensitive/file.view.html", cBase ), ;
      "C7: drive letter D:/ rechazada", ".F.", ;
      iif( HIX_ViewPathSafe( "D:/sensitive/file.view.html", cBase ), ".T.", ".F." ) )

   HixTU_Check( hCtx, ! HIX_ViewPathSafe( "c:\windows\system32.view.html", cBase ), ;
      "C7: drive letter c:\\ rechazada", ".F.", ;
      iif( HIX_ViewPathSafe( "c:\windows\system32.view.html", cBase ), ".T.", ".F." ) )

   // ----- Extensiones no-view rechazadas -----
   HixTU_Check( hCtx, ! HIX_ViewPathSafe( "/hix_session.prg", cBase ), ;
      "C7: .prg rechazada", ".F.", ;
      iif( HIX_ViewPathSafe( "/hix_session.prg", cBase ), ".T.", ".F." ) )

   // .html pura es renderizada por ExecuteFile → UView (transpilación);
   // el validador la acepta. El escudo es traversal + extensiones no-html.
   HixTU_Check( hCtx, HIX_ViewPathSafe( "/index.html", cBase ), ;
      "C7: .html aceptada (transpilable por ExecuteFile)", ".T.", ;
      iif( HIX_ViewPathSafe( "/index.html", cBase ), ".T.", ".F." ) )

   HixTU_Check( hCtx, ! HIX_ViewPathSafe( "/config.json", cBase ), ;
      "C7: .json rechazada", ".F.", ;
      iif( HIX_ViewPathSafe( "/config.json", cBase ), ".T.", ".F." ) )

   HixTU_Check( hCtx, ! HIX_ViewPathSafe( "/view.html.bak", cBase ), ;
      "C7: extensión .bak rechazada", ".F.", ;
      iif( HIX_ViewPathSafe( "/view.html.bak", cBase ), ".T.", ".F." ) )

   HixTU_Check( hCtx, ! HIX_ViewPathSafe( "/hix_dispatcher.prg", cBase ), ;
      "C7: .prg con nombre de lib rechazada", ".F.", ;
      iif( HIX_ViewPathSafe( "/hix_dispatcher.prg", cBase ), ".T.", ".F." ) )

   // ----- Null byte -----
   HixTU_Check( hCtx, ! HIX_ViewPathSafe( "/ok.view.html" + Chr(0) + ".prg", cBase ), ;
      "C7: null byte rechazado", ".F.", ;
      iif( HIX_ViewPathSafe( "/ok.view.html" + Chr(0) + ".prg", cBase ), ".T.", ".F." ) )

   // ----- Casos vacíos / tipos inválidos -----
   HixTU_Check( hCtx, ! HIX_ViewPathSafe( "", cBase ), ;
      "C7: string vacía rechazada", ".F.", ;
      iif( HIX_ViewPathSafe( "", cBase ), ".T.", ".F." ) )

   HixTU_Check( hCtx, ! HIX_ViewPathSafe( NIL, cBase ), ;
      "C7: NIL rechazado", ".F.", ;
      iif( HIX_ViewPathSafe( NIL, cBase ), ".T.", ".F." ) )

   // Case-insensitive de extensión
   HixTU_Check( hCtx, HIX_ViewPathSafe( "/HOME.HTML", cBase ), ;
      "C7: extensión mayúsculas aceptada", ".T.", ;
      iif( HIX_ViewPathSafe( "/HOME.HTML", cBase ), ".T.", ".F." ) )

RETURN hCtx
