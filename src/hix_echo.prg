/*-----------------------------------------------------------
  File ......: hix_echo.prg
  Author.....: Carles Aubia Floresvi (Charly 9000)
  Created....: 2026-05-02
  Description: Output buffer (UWrite/USetMime/USetStatus) linked to the
               active request. Falls back to thread-static when no HTTP
               request is active.
  License....: This Source Code Form is subject to the terms of the
               Mozilla Public License, v. 2.0. (https://mozilla.org/MPL/2.0/).
               Copyright (c) 2026 Carles Aubia Floresví - HIX Server Project
 -----------------------------------------------------------*/

THREAD STATIC s_cBuffer
THREAD STATIC s_cMime
THREAD STATIC s_cStatus
THREAD STATIC s_cBlockEcho     // buffer per-thread para @prg blocks

// ------------------------------------------------------------
// HIX_Echo — acumula valores en el buffer del request activo.
// ------------------------------------------------------------
FUNCTION HIX_Echo( ... )

   LOCAL aP, i, oReq, nLen, cChunk


   oReq := HIX_GetRequest()
   aP   := hb_AParams()
   nLen := len( aP )


   IF oReq != NIL

      // [D18] un solo append atomico: evita N locks (uno por arg) y evita
      // que un hijo zombie meta bytes entre los argumentos de un mismo
      // HIX_Echo. El build de cChunk es local al hilo (sin oReq) -> safe.
      cChunk := ""
      FOR i := 1 TO nLen - 1

         cChunk += UStr( aP[ i ] ) + ' '

      NEXT

      cChunk += UStr( aP[ nLen ] )
      oReq:EchoAppend( cChunk )

   ELSE

      hb_default( @s_cBuffer, "" )

      FOR i := 1 TO nLen - 1

         s_cBuffer += UStr( aP[ i ] ) + ' '

      NEXT

      s_cBuffer += UStr( aP[ nLen ] )

   ENDIF

RETURN NIL

// ------------------------------------------------------------
// HIX_SetMime / HIX_GetMime
// ------------------------------------------------------------
FUNCTION HIX_SetMime( cMime )

   LOCAL oReq

   hb_default( @cMime, "html" )
   oReq := HIX_GetRequest()

   IF oReq != NIL

      oReq:cResponseMime := cMime
      
   ELSE
   
      s_cMime := cMime

   ENDIF

RETURN NIL

FUNCTION HIX_GetMime()

   LOCAL oReq

   oReq := HIX_GetRequest()

   IF oReq != NIL

      RETURN oReq:cResponseMime

   ENDIF

   hb_default( @s_cMime, "html" )

RETURN s_cMime

// ------------------------------------------------------------
// HIX_SetStatus / HIX_GetStatus
// ------------------------------------------------------------
FUNCTION HIX_SetStatus( nStatus )

   LOCAL oReq

   hb_default( @nStatus, 200 )
   oReq := HIX_GetRequest()

   IF oReq != NIL

      oReq:nResponseStatus := nStatus
      
   ELSE
   
      s_cStatus := nStatus

   ENDIF

RETURN NIL

FUNCTION HIX_GetStatus()

   LOCAL oReq

   oReq := HIX_GetRequest()

   IF oReq != NIL

      RETURN oReq:nResponseStatus

   ENDIF

   hb_default( @s_cStatus, 200 )

RETURN s_cStatus

// ------------------------------------------------------------
// HIX_EchoFlush — envia el buffer acumulado via oReq:Respond()
// y limpia el buffer.
// ------------------------------------------------------------
FUNCTION HIX_EchoFlush( oReq )

   LOCAL cOut, oR

   oR := iif( oReq != NIL, oReq, HIX_GetRequest() )

   IF oR != NIL

      cOut := oR:EchoTakeAndClear()   // [D18] take+clear atomico

   ELSE
   
      hb_default( @s_cBuffer, "" )
      cOut      := s_cBuffer
      s_cBuffer := ""

   ENDIF

   IF ! Empty( cOut ) .AND. oR != NIL

      oR:Respond( cOut, 200, "html" )

   ENDIF

RETURN cOut

// ------------------------------------------------------------
// HIX_EchoGet — retorna el contenido actual del buffer.
// ------------------------------------------------------------
FUNCTION HIX_EchoGet()

   LOCAL oReq

   oReq := HIX_GetRequest()

   IF oReq != NIL

      RETURN oReq:cEchoBuffer

   ENDIF

   hb_default( @s_cBuffer, "" )

RETURN s_cBuffer

// ------------------------------------------------------------
// HIX_EchoClear — limpia buffer, mime y status.
// Llamado por el dispatcher antes y despues de ejecutar cada .prg/.hrb.
// ------------------------------------------------------------
FUNCTION HIX_EchoClear()

   LOCAL oReq

   oReq := HIX_GetRequest()

   IF oReq != NIL

      oReq:EchoReset()                      // [D18] clear atomico
      oReq:cResponseMime   := "html"
      // No pisar nResponseStatus: el worker HTTP lo lee tras el dispatch
      // (HIX_AnomalyRecord). Cada peticion arranca con INIT 200 en el
      // nuevo THixRequest, y el status real se ajusta via HIX_SetStatus /
      // Respond antes de emitir la respuesta.

   ELSE
   
      s_cBuffer := ""
      s_cMime   := "html"
      s_cStatus := 200

   ENDIF

RETURN NIL

// ------------------------------------------------------------
// UEchoBlock — buffer per-thread propio para bloques @prg de una
// vista. `?` y `??` del preambulo @prg se redirigen aqui para que
// el output aparezca en el sitio exacto del bloque en __cOut, en
// vez de emitirse antes via oReq:cEchoBuffer.
// ------------------------------------------------------------
FUNCTION UEchoBlock( ... )

   LOCAL aP := hb_AParams()
   LOCAL nLen := len( aP )
   LOCAL i

   hb_default( @s_cBlockEcho, "" )

   FOR i := 1 TO nLen - 1
      s_cBlockEcho += UStr( aP[ i ] ) + ' ' 
   NEXT
   
   s_cBlockEcho += UStr( aP[ nLen ] )

RETURN NIL

// UEchoBlockFlush — devuelve el buffer acumulado y lo vacia.
FUNCTION UEchoBlockFlush()

   LOCAL cOut

   hb_default( @s_cBlockEcho, "" )
   cOut         := s_cBlockEcho
   s_cBlockEcho := ""

RETURN cOut

// UEchoBlockClear — vacia el buffer sin devolver nada.
FUNCTION UEchoBlockClear()

   s_cBlockEcho := ""

RETURN NIL

// ------------------------------------------------------------
