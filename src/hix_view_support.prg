/*-----------------------------------------------------------
  File ......: hix_view_support.prg
  Author.....: Carles Aubia Floresvi (Charly 9000)
  Created....: 2026-04-21
  Description: UView_Css / UView_Js — CSS and JS asset helpers for HIX
               Style views.
  License....: This Source Code Form is subject to the terms of the
               Mozilla Public License, v. 2.0. (https://mozilla.org/MPL/2.0/).
               Copyright (c) 2026 Carles Aubia Floresví - HIX Server Project
 -----------------------------------------------------------*/

FUNCTION UView_Css( cCss )

   LOCAL lHixStyle  := UConfig( "hixstyle", "enabled", .F. )
   LOCAL lDebug   := UConfig( "hixstyle", "trace",   .F. )
   LOCAL cPathCss, cRefCss, cSafe
   LOCAL cFile, cCode, oError

   hb_default( @cCss, '' )

   // [F6] Sanitizar antes de resolver. Rechaza traversal / absolutos /
   //      null-byte. Devuelve "" => path invalido.
   cSafe := _HixViewAssetSafe( cCss )

   IF Empty( cSafe )

      oError := HIX_NewError( ;
         "Loader CSS. Invalid path: " + cCss, ;
         '*', 400, "CSS", cCss )

      HIX_Throw( oError )

      RETU NIL

   ENDIF

   IF lHixStyle

      cPathCss  := HIX_GetRootAbsolute()  + '/public/css/'
      cRefCss  := HIX_GetRoot() + '/public/css/'
      cRefCss  := '/public/css/'
   ELSE
      cPathCss := HIX_GetRootAbsolute() + hb_ps()
      cRefCss  := '/'

   ENDIF


   IF lDebug

      _t( '>> PathCss: ' + cPathCss )
      _t( '>> PathRef: ' + cRefCss )

   ENDIF

   cFile := UOsFileName( cPathCss +  cSafe )

   // [F6] Verificacion final: el fichero resuelto debe quedar below
   //      cPathCss. UOsFileName normaliza separadores; comprobamos
   //      que el prefijo coincide tras normalizar.
   IF ! _HixViewAssetBelow( cFile, cPathCss )

      oError := HIX_NewError( ;
         "Loader CSS. Path escapes asset root: " + cCss, ;
         '*', 400, "CSS", cCss )

      HIX_Throw( oError )

      RETU NIL

   ENDIF

   IF ! FILE ( cFile )

      oError := HIX_NewError( ;
         "Loader CSS. File not Found: " + cRefCss + cSafe, ;
         '*', 404, "CSS", cSafe )

      HIX_Throw( oError )

      RETU NIL

   ENDIF

   // [F6] Escapar el nombre antes de incrustarlo en href.
   RETU  '<link href="' + UHtmlEncode( cRefCss + cSafe ) + '" rel="stylesheet">'

// --------------------------------------------------------------- //

FUNCTION UView_Js( cJs )

   LOCAL lHixStyle  := UConfig( "hixstyle", "enabled", .F. )
   LOCAL lDebug   := UConfig( "hixstyle", "trace",   .F. )
   LOCAL cPathJs, cRefJs, cSafe
   LOCAL cFile, cCode, oError

   hb_default( @cJs, '' )

   cSafe := _HixViewAssetSafe( cJs )

   IF Empty( cSafe )

      oError := HIX_NewError( ;
         "Loader JS. Invalid path: " + cJs, ;
         '*', 400, "JS", cJs )

      HIX_Throw( oError )

      RETU NIL

   ENDIF

   IF lHixStyle

      cPathJs  := HIX_GetRootAbsolute()  + '/public/js/'
      cRefJs  := '/public/js/'
   ELSE
      cPathJs := HIX_GetRootAbsolute() + hb_ps()
      cRefJs  := '/'

   ENDIF


   IF lDebug

      _t( '>> PathJs: ' + cPathJs )
      _t( '>> PathRef: ' + cRefJs )

   ENDIF

   cFile := UOsFileName( cPathJs +  cSafe )

   IF ! _HixViewAssetBelow( cFile, cPathJs )

      oError := HIX_NewError( ;
         "Loader JS. Path escapes asset root: " + cJs, ;
         '*', 400, "JS", cJs )

      HIX_Throw( oError )

      RETU NIL

   ENDIF

   IF ! FILE ( cFile )

      oError := HIX_NewError( ;
         "Loader JS. File not Found: " + cRefJs + cSafe, ;
         '*', 404, "JS", cSafe )

      HIX_Throw( oError )

      RETU NIL

   ENDIF

   RETU '<script src="' + UHtmlEncode( cRefJs + cSafe ) + '"></script>'
// retu '<script>' + hb_memoread( cFile ) + '</script>'

// --------------------------------------------------------------- //
// [F6] _HixViewAssetSafe — basename/subdir sanitizer.
//
//   - Strip null-byte (NULL injection → ".css\0.php").
//   - Normalizar `\` a `/`.
//   - Rechaza path absoluto (empieza por `/` o lleva drive `C:`).
//   - Rechaza segmento `..` (traversal), `.` suelto o vacio.
//   - Rechaza CR/LF (header injection si acaba en un redirect/log).
//   - Devuelve el nombre normalizado con `/` (apto para concat
//     contra cPathCss que ya acaba en `/`). "" => invalido.
// --------------------------------------------------------------- //
STATIC FUNCTION _HixViewAssetSafe( cRaw )

   LOCAL cName, aSeg, cSeg

   IF ValType( cRaw ) != "C" .OR. Empty( cRaw )
      RETURN ""
   ENDIF

   // 1) Strip null-byte y CR/LF.
   cName := StrTran( cRaw, Chr(  0 ), "" )
   cName := StrTran( cName, Chr( 13 ), "" )
   cName := StrTran( cName, Chr( 10 ), "" )

   // 2) Windows separators → POSIX (consistencia con At('/')).
   cName := StrTran( cName, "\", "/" )

   IF Empty( cName )
      RETURN ""
   ENDIF

   // 3) Path absoluto: `/foo.css` o `C:/foo.css`.
   IF Left( cName, 1 ) == "/"
      RETURN ""
   ENDIF

   IF Len( cName ) >= 2 .AND. SubStr( cName, 2, 1 ) == ":"
      RETURN ""
   ENDIF

   // 4) Rechaza segmentos `..` o `.` sueltos / segmentos vacios.
   aSeg := hb_ATokens( cName, "/" )

   FOR EACH cSeg IN aSeg
      IF Empty( cSeg ) .OR. cSeg == ".." .OR. cSeg == "."
         RETURN ""
      ENDIF
   NEXT

RETURN cName

// --------------------------------------------------------------- //
// [F6] _HixViewAssetBelow — comprueba que cFile queda below cRoot.
//
//   Normaliza separadores en ambos; compara con Lower para que
//   Windows sea case-insensitive.
// --------------------------------------------------------------- //
STATIC FUNCTION _HixViewAssetBelow( cFile, cRoot )

   LOCAL cF, cR

   IF Empty( cFile ) .OR. Empty( cRoot )
      RETURN .F.
   ENDIF

   cF := Lower( StrTran( cFile, "\", "/" ) )
   cR := Lower( StrTran( cRoot, "\", "/" ) )

RETURN Left( cF, Len( cR ) ) == cR

// --------------------------------------------------------------- //
// Test hooks — expose STATIC helpers para hix_test_audit_f6.prg.
// --------------------------------------------------------------- //
FUNCTION HIX_ViewAssetSafe( cRaw )
RETURN _HixViewAssetSafe( cRaw )

FUNCTION HIX_ViewAssetBelow( cFile, cRoot )
RETURN _HixViewAssetBelow( cFile, cRoot )
