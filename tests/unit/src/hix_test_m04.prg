/*-----------------------------------------------------------
  File .......: hix_test_m04.prg
  Author.....: Charly 9000
  Created....: 2026-12-12
  Description: Unit test for security audit finding M-04 — cifrado
               obsoleto en sesiones (Blowfish).

               Root cause: hix_session guardaba y leía los
               ficheros de sesión con Blowfish (clave 448-bit
               pero cifrado de bloque de 64 bits, vulnerable a
               Sweet32). La nueva ruta usa AES-256-GCM: cifrado
               autenticado moderno con IV aleatorio por mensaje.

               Invariantes (post-fix):
                 1) HIX_AeadAvailable() → .T. en builds con
                    libcrypto resuelto.
                 2) Round-trip Seal→Open recupera el plaintext
                    exacto.
                 3) Un byte alterado del blob → Open devuelve NIL
                    (autenticación falla, no hay "falsos éxitos").
                 4) HIX_AeadKeyFromSeed es determinista: mismo
                    seed → misma key de 32 bytes.
                 5) Dos Seal del mismo plaintext con la misma
                    key dan blobs distintos (IV aleatorio).

  Usage      : ./app.exe --cli M04
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestM04_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _SafeM04( hCtx, "M04.aead_available",        {|| _M04_AeadAvailable( hCtx )     } )
      _SafeM04( hCtx, "M04.seal_open_roundtrip",   {|| _M04_RoundTrip( hCtx )         } )
      _SafeM04( hCtx, "M04.tamper_rejected",       {|| _M04_Tamper( hCtx )            } )
      _SafeM04( hCtx, "M04.key_derivation_stable", {|| _M04_KeyStable( hCtx )         } )
      _SafeM04( hCtx, "M04.nonces_are_fresh",      {|| _M04_FreshNonces( hCtx )       } )
   FINALLY
      HIX_MetricsClose()
   END

RETURN hCtx


STATIC PROCEDURE _SafeM04( hCtx, cTag, bTest )

   LOCAL oError, cDetail

   TRY
      Eval( bTest )
   CATCH oError
      cDetail := oError:description
      HixTU_Check( hCtx, .F., cTag + " threw: " + cDetail, "no throw", cDetail )
   END

RETURN


STATIC PROCEDURE _M04_AeadAvailable( hCtx )

   LOCAL lReady := HIX_AeadAvailable()

   HixTU_Check( hCtx, lReady == .T., ;
      "M04: HIX_AeadAvailable() == .T. en build con libcrypto", ;
      ".T.", iif( lReady, ".T.", ".F." ) )

RETURN


STATIC PROCEDURE _M04_RoundTrip( hCtx )

   LOCAL cKey, cPlain, cBlob, cOpened

   cKey   := HIX_AeadKeyFromSeed( "hix-m04-test-seed" )
   cPlain := '{"uid":42,"role":"admin","exp":1700000000}'
   cBlob  := HIX_AeadSeal( cKey, cPlain )

   HixTU_Check( hCtx, HB_ISSTRING( cBlob ) .AND. Len( cBlob ) == Len( cPlain ) + 28, ;
      "M04: Seal produce blob = IV(12) + CT + TAG(16)", ;
      hb_NToS( Len( cPlain ) + 28 ), hb_NToS( iif( HB_ISSTRING( cBlob ), Len( cBlob ), -1 ) ) )

   cOpened := HIX_AeadOpen( cKey, cBlob )

   HixTU_Check( hCtx, cOpened == cPlain, ;
      "M04: Open recupera el plaintext exacto", ;
      cPlain, iif( HB_ISSTRING( cOpened ), cOpened, "<NIL>" ) )

RETURN


STATIC PROCEDURE _M04_Tamper( hCtx )

   LOCAL cKey, cBlob, cFlipped, cOpened, nPos

   cKey  := HIX_AeadKeyFromSeed( "hix-m04-tamper" )
   cBlob := HIX_AeadSeal( cKey, "sensitive-payload" )

   // Flip un byte del ciphertext (posición después del IV)
   nPos     := 15
   cFlipped := Left( cBlob, nPos - 1 ) + ;
               Chr( hb_bitXor( Asc( SubStr( cBlob, nPos, 1 ) ), 0xFF ) ) + ;
               SubStr( cBlob, nPos + 1 )

   cOpened := HIX_AeadOpen( cKey, cFlipped )

   HixTU_Check( hCtx, cOpened == NIL, ;
      "M04: tamper del ciphertext → Open devuelve NIL (GCM auth falla)", ;
      "NIL", iif( cOpened == NIL, "NIL", "<string>" ) )

RETURN


STATIC PROCEDURE _M04_KeyStable( hCtx )

   LOCAL cK1, cK2

   cK1 := HIX_AeadKeyFromSeed( "determinism-check" )
   cK2 := HIX_AeadKeyFromSeed( "determinism-check" )

   HixTU_Check( hCtx, Len( cK1 ) == 32 .AND. cK1 == cK2, ;
      "M04: HIX_AeadKeyFromSeed es determinista y entrega 32 bytes", ;
      "32 iguales", hb_NToS( Len( cK1 ) ) + iif( cK1 == cK2, " iguales", " distintos" ) )

RETURN


STATIC PROCEDURE _M04_FreshNonces( hCtx )

   LOCAL cKey, cPlain, cA, cB

   cKey   := HIX_AeadKeyFromSeed( "nonce-freshness" )
   cPlain := "same plaintext twice"
   cA     := HIX_AeadSeal( cKey, cPlain )
   cB     := HIX_AeadSeal( cKey, cPlain )

   // El IV (primeros 12 bytes) debe ser distinto; no debe dar nunca el
   // mismo blob (riesgo catastrófico en GCM si (key, nonce) se repite).
   HixTU_Check( hCtx, Left( cA, 12 ) != Left( cB, 12 ), ;
      "M04: IV aleatorio por mensaje — dos Seals iguales → IV distintos", ;
      "IV distintos", iif( Left( cA, 12 ) == Left( cB, 12 ), "IV iguales", "IV distintos" ) )

RETURN
