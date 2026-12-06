/*-----------------------------------------------------------
  File ......: hix_multipart.prg
  Author.....: Carles Aubia Floresvi (Charly 9000)
  Created....: 2026-05-01
  Description: multipart/form-data parser — returns array of
               { name, filename, mime, data, size }.
  License....: This Source Code Form is subject to the terms of the
               Mozilla Public License, v. 2.0. (https://mozilla.org/MPL/2.0/).
               Copyright (c) 2026 Carles Aubia Floresví - HIX Server Project
 -----------------------------------------------------------*/
#DEFINE HIX_LOG_MODULE HIX_MOD_REQUEST

#INCLUDE "hix_logger.ch"

// ============================================================
// HIX_ParseMultipart — punto de entrada publico
//
// [F3] RFC 2046: el delimitador legitimo es CRLF + "--" + boundary.
// Solo el primer boundary al inicio del body se acepta sin CRLF previo
// (seccion 5.1.1 — "first encapsulation"). Buscar "--boundary" en
// posicion arbitraria permitia a un cliente incluir "--boundary"
// dentro de la data de una parte (sin CRLF previo) para inyectar
// partes falsas y sobrescribir campos como role/price.
// ============================================================
FUNCTION HIX_ParseMultipart( cBody, cBoundary )

   LOCAL aParts  := {}
   LOCAL cDelim  := "--" + cBoundary
   LOCAL cCRLF   := Chr( 13 ) + Chr( 10 )
   LOCAL cStrict := cCRLF + cDelim
   LOCAL nPos    := 1
   LOCAL nNext, cPart, hPart

   IF Empty( cBody ) .OR. Empty( cBoundary )

      RETURN aParts

   ENDIF

   // Primer boundary: aceptamos tanto "--boundary" al inicio del body
   // (RFC 2046 5.1.1) como un "--boundary" precedido de CRLF.

   IF Left( cBody, Len( cDelim ) ) == cDelim
      nPos := 1
   ELSE
      nPos := At( cStrict, cBody )
      IF nPos > 0 ; nPos += Len( cCRLF ) ; ENDIF
   ENDIF

   IF nPos == 0

      RETURN aParts

   ENDIF

   DO WHILE .T.

      // Avanzar mas alla del boundary
      nPos += Len( cDelim )

      // Fin del multipart: "--" tras el boundary

      IF SubStr( cBody, nPos, 2 ) == "--"

         EXIT

      ENDIF

      // Saltar CRLF obligatorio tras boundary

      IF SubStr( cBody, nPos, 2 ) == cCRLF

         nPos += 2

      ENDIF

      // [F3] Localizar el siguiente delimitador ESTRICTO "CRLF--boundary".
      // El CRLF forma parte del delimitador y NO del dato de la parte.
      nNext := _HixMpNextBoundary( cBody, cStrict, nPos )

      IF nNext == 0

         EXIT

      ENDIF

      // cPart = bytes desde nPos (tras el CRLF del boundary previo) hasta
      // el CRLF que precede al siguiente delimitador — ese CRLF ya NO
      // esta incluido (nNext apunta a la 'C' del CRLF).
      cPart := SubStr( cBody, nPos, nNext - nPos )

      hPart := _HixMpParsePart( cPart )

      IF hPart != NIL

         AAdd( aParts, hPart )

      ENDIF

      // Avanzar al '--' del delimitador recien encontrado (saltar el CRLF).
      nPos := nNext + Len( cCRLF )

   ENDDO

   ld( "Multipart: " + hb_NToS( Len( aParts ) ) + " partes" )

RETURN aParts

// ============================================================
// Parsear una parte individual: cabeceras + cuerpo
// ============================================================
STATIC FUNCTION _HixMpParsePart( cPart )

   LOCAL hPart
   LOCAL nSep, cHeaders, cBody
   LOCAL aLines, cLine, nPos, cKey, cVal
   LOCAL cName, cFilename, cMime

   // Separar cabeceras del cuerpo por doble CRLF
   nSep := At( Chr( 13 ) + Chr( 10 ) + Chr( 13 ) + Chr( 10 ), cPart )

   IF nSep == 0

      RETURN NIL

   ENDIF

   cHeaders := Left( cPart, nSep - 1 )
   cBody    := SubStr( cPart, nSep + 4 )

   cName     := ""
   cFilename := ""
   cMime     := "text/plain"

   aLines := hb_ATokens( cHeaders, Chr( 10 ) )

   FOR EACH cLine IN aLines

      cLine := AllTrim( StrTran( cLine, Chr( 13 ), "" ) )
      nPos  := At( ":", cLine )

      IF nPos > 0

         cKey := Lower( AllTrim( Left( cLine, nPos - 1 ) ) )
         cVal := AllTrim( SubStr( cLine, nPos + 1 ) )

         DO CASE

            CASE cKey == "content-disposition"
               cName     := _HixMpParam( cVal, "name" )
               cFilename := _HixMpParam( cVal, "filename" )
            CASE cKey == "content-type"
               cMime := AllTrim( cVal )

         ENDCASE

      ENDIF

   NEXT

   IF Empty( cName )

      RETURN NIL

   ENDIF

   hPart := { => }
   hPart[ "name"     ] := cName
   hPart[ "filename" ] := _HixMpSanitizeFilename( cFilename )   // [A1.04]
   hPart[ "mime"     ] := cMime
   hPart[ "data"     ] := cBody
   hPart[ "size"     ] := Len( cBody )

RETURN hPart

// ============================================================
// Extraer valor de parametro: name="valor" o filename="valor"
// Soporta valores sin comillas (raro pero posible)
// ============================================================
STATIC FUNCTION _HixMpParam( cDisp, cParam )

   LOCAL nPos, cRest, nEnd

   // Buscar param="
   nPos := At( Lower( cParam ) + '="', Lower( cDisp ) )

   IF nPos > 0

      nPos  += Len( cParam ) + 2
      cRest := SubStr( cDisp, nPos )
      nEnd  := At( '"', cRest )

      IF nEnd > 0

         RETURN Left( cRest, nEnd - 1 )

      ENDIF

      RETURN AllTrim( cRest )

   ENDIF

   // Buscar param= (sin comillas)
   nPos := At( Lower( cParam ) + "=", Lower( cDisp ) )

   IF nPos > 0

      nPos  += Len( cParam ) + 1
      cRest := SubStr( cDisp, nPos )
      nEnd  := At( ";", cRest )

      IF nEnd > 0

         RETURN AllTrim( Left( cRest, nEnd - 1 ) )

      ENDIF

      RETURN AllTrim( cRest )

   ENDIF

RETURN ""

// ============================================================
// Localizar el siguiente boundary en cBody desde nStart
// Retorna la posicion del "--boundary" o 0 si no existe
// ============================================================
STATIC FUNCTION _HixMpNextBoundary( cBody, cDelim, nStart )

   LOCAL cSub, nRel

   IF nStart > Len( cBody )

      RETURN 0

   ENDIF

   cSub := SubStr( cBody, nStart )
   nRel := At( cDelim, cSub )

   IF nRel == 0

      RETURN 0

   ENDIF

RETURN nStart + nRel - 1

// ============================================================
// [A1.04] _HixMpSanitizeFilename — quedarse SOLO con el basename
//   del filename declarado por el cliente. Impide traversal por
//   `../`, `..\`, path absoluto (`C:\...` o `/etc/...`) y
//   null-byte injection.
//
//   Estrategia: eliminar null-byte → normalizar `\` → `/` →
//   `hb_FNameNameExt` sobre la parte tras el último `/`. Un
//   filename que quede como `..` o `.` se descarta ("").
// ============================================================
STATIC FUNCTION _HixMpSanitizeFilename( cRaw )

   LOCAL cName, nSep

   IF Empty( cRaw ) ; RETURN "" ; ENDIF

   // 1) Strip null-byte — usado para engañar checks de extensión.
   cName := StrTran( cRaw, Chr( 0 ), "" )

   // 2) Windows separators → POSIX (para que At("/") capture ambos).
   cName := StrTran( cName, "\", "/" )

   // 3) Quedarse con lo que hay tras el último `/` (basename).
   nSep := RAt( "/", cName )
   IF nSep > 0
      cName := SubStr( cName, nSep + 1 )
   ENDIF

   cName := AllTrim( cName )

   // 4) `.` y `..` no son nombres válidos — descartar.
   IF cName == "." .OR. cName == ".."
      RETURN ""
   ENDIF

RETURN cName

// Test hook: expone `_HixMpSanitizeFilename` para tests unitarios.
// La STATIC no es alcanzable desde otras unidades de compilación.
FUNCTION HIX_MpSanitizeFilename( cRaw )
RETURN _HixMpSanitizeFilename( cRaw )
