/*-----------------------------------------------------------
  File ......: hix_test_audit_f9.prg
  Author.....: Charly 9000
  Created....: 2026-11-30
  Description: Regression test for audit finding F9 — "Gzip
               carga fichero entero en RAM; gzip-stream o bypass
               over N bytes".

               Fix v2.5.60:
                 - `server.gzip_max_bytes` (default 1 MB) actua como
                   tope superior: responses mayores NO se gzipean y
                   se sirven plain (streaming si el path es
                   _HixServeStaticFile, body-complete en Respond).
                 - `hix_response.prg`: anade `Len(cBody) <= gzip_max_bytes`
                   a la cadena de guards antes de HIX_GzipCompress.
                 - `hix_dispatcher.prg::_HixCanGzip`: nuevo arg opcional
                   nSize; si es numero y supera gzip_max_bytes, devuelve
                   .F. (bypass gzip, fallthrough a stream directo).

               Invariantes:
                 1) Un body JSON grande (> gzip_max_bytes) NO lleva
                    Content-Encoding: gzip aunque el cliente lo acepte.
                 2) Un body pequeño (< gzip_max_bytes) sigue comprimido.
                 3) El tope es configurable (ponerlo a 1 byte deshabilita
                    gzip en la practica).

  Usage      : ./app.exe --cli Audit/F9
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditF9_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL oPrevConfig

   HIX_LoadConfig()
   oPrevConfig := hb_HClone( HIX_GetConfig() )

   TRY
      _SafeF9( hCtx, "F9.small.body.compressed",       {|| _F9_SmallBodyCompressed( hCtx )    } )
      _SafeF9( hCtx, "F9.big.body.bypassed",           {|| _F9_BigBodyBypassed( hCtx )        } )
      _SafeF9( hCtx, "F9.threshold.respects.config",   {|| _F9_ThresholdConfigurable( hCtx )  } )
   FINALLY
      HIX_SetConfig( oPrevConfig )
   END

RETURN hCtx


STATIC PROCEDURE _SafeF9( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


// ============================================================
// _F9_SmallBodyCompressed — body < gzip_max_bytes y >= gzip_min_size
// debe llevar Content-Encoding: gzip.
// ============================================================
STATIC PROCEDURE _F9_SmallBodyCompressed( hCtx )

   LOCAL hCfg, cBody, cRaw

   hCfg := HIX_GetConfig()
   hCfg[ "server" ][ "gzip" ]           := .T.
   hCfg[ "server" ][ "gzip_min_size" ]  := 10
   hCfg[ "server" ][ "gzip_max_bytes" ] := 1048576   // 1 MB

   // body de 5 KB — compresible
   cBody := Replicate( "ab", 2560 )
   cRaw  := _F9BuildRaw( cBody, "application/json" )

   HixTU_Check( hCtx, "Content-Encoding: gzip" $ cRaw, ;
      "F9: body 5KB (<max) lleva Content-Encoding: gzip", ;
      "contains Content-Encoding: gzip", ;
      iif( "Content-Encoding: gzip" $ cRaw, "ok", "missing" ) )

RETURN


// ============================================================
// _F9_BigBodyBypassed — body > gzip_max_bytes NO lleva
// Content-Encoding: gzip.
// ============================================================
STATIC PROCEDURE _F9_BigBodyBypassed( hCtx )

   LOCAL hCfg, cBody, cRaw

   hCfg := HIX_GetConfig()
   hCfg[ "server" ][ "gzip" ]           := .T.
   hCfg[ "server" ][ "gzip_min_size" ]  := 10
   hCfg[ "server" ][ "gzip_max_bytes" ] := 4096        // 4 KB tope

   // body 10 KB — supera gzip_max_bytes
   cBody := Replicate( "ab", 5120 )
   cRaw  := _F9BuildRaw( cBody, "application/json" )

   HixTU_Check( hCtx, ! ( "Content-Encoding: gzip" $ cRaw ), ;
      "F9: body 10KB (>max=4KB) NO lleva Content-Encoding: gzip", ;
      "no Content-Encoding", ;
      iif( "Content-Encoding: gzip" $ cRaw, "gzip set", "ok" ) )

   // Y el body raw debe conservar los bytes planos (no gzipped)
   HixTU_Check( hCtx, "ab" $ cRaw, ;
      "F9: body plano preservado (no comprimido)", ;
      "contains plain ab", "missing" )

RETURN


// ============================================================
// _F9_ThresholdConfigurable — gzip_max_bytes=1 => practicamente
// cualquier body skipea gzip.
// ============================================================
STATIC PROCEDURE _F9_ThresholdConfigurable( hCtx )

   LOCAL hCfg, cBody, cRaw

   hCfg := HIX_GetConfig()
   hCfg[ "server" ][ "gzip" ]           := .T.
   hCfg[ "server" ][ "gzip_min_size" ]  := 1
   hCfg[ "server" ][ "gzip_max_bytes" ] := 1    // 1 byte

   cBody := Replicate( "x", 500 )
   cRaw  := _F9BuildRaw( cBody, "application/json" )

   HixTU_Check( hCtx, ! ( "Content-Encoding: gzip" $ cRaw ), ;
      "F9: gzip_max_bytes=1 => body 500B skipeado", ;
      "no Content-Encoding", ;
      iif( "Content-Encoding: gzip" $ cRaw, "gzip set", "ok" ) )

RETURN


// ============================================================
// _F9BuildRaw — construye un oIO mock + oReq con Accept-Encoding
// y llama HIX_ResponseRaw. Devuelve el string raw escrito.
// ============================================================
STATIC FUNCTION _F9BuildRaw( cBody, cMime )

   LOCAL oIO     := _F9FakeIO():New()
   LOCAL oReq    := _F9FakeReq():New()

   HIX_SetRequest( oReq )
   HIX_ResponseRaw( oIO, cBody, cMime, 200, .F., { => } )
   HIX_SetRequest( NIL )

RETURN oIO:cBuffer


// ============================================================
// Fake IO — captura la salida de HIX_ResponseRaw sin tocar socket.
// ============================================================
CREATE CLASS _F9FakeIO
   DATA cBuffer INIT ""
   METHOD New()        INLINE Self
   METHOD Write( cStr ) INLINE ( ::cBuffer += cStr, Len( cStr ) )
   METHOD WriteRaw( cStr ) INLINE ( ::cBuffer += cStr, Len( cStr ) )
   METHOD Close()      INLINE NIL
ENDCLASS


// ============================================================
// Fake Request — solo necesita Header("accept-encoding") -> gzip.
// ============================================================
CREATE CLASS _F9FakeReq
   DATA hHeaders INIT { "accept-encoding" => "gzip, deflate" }
   METHOD New()                    INLINE Self
   METHOD Header( cName, cDefault ) INLINE iif( hb_HHasKey( ::hHeaders, Lower( cName ) ), ::hHeaders[ Lower( cName ) ], cDefault )
ENDCLASS
