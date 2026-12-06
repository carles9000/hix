/*-----------------------------------------------------------
  File ......: hix_test_audit_b12.prg
  Author.....: Charly 9000
  Created....: 2026-11-28
  Description: Regression test for audit finding B12 — el setup
               TLS de `hix_io.prg` sólo deshabilitaba TLSv1 y TLSv1.1
               via OP_NO_*, pero no fijaba una versión mínima
               explícita (SSLv2/SSLv3 quedaban a merced de OpenSSL)
               ni una cipher list.

               Fix v2.5.8:
                 - `HIX_SSLOptionsMask( cMin )` devuelve bitmask con
                   OP_NO_SSLv2|OP_NO_SSLv3 siempre + OP_NO_TLS* según
                   la versión mínima pedida (default TLS1.2).
                 - `HIX_SSLCipherList( cOverride )` devuelve la lista
                   AEAD/PFS por defecto o el override explícito.
                 - `_HixSSLCtxInit` llama a ambos antes de cargar
                   cert/key.
                 - Config nueva: `server.ssl_min_version`,
                   `server.ssl_cipher_list`.
  Usage      : ./app.exe --cli Audit/B12
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hbssl.ch"
#include "hix_logger.ch"

FUNCTION HIX_TestAuditB12_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   _SafeB12( hCtx, "B12.mask.default",   {|| _B12_MaskDefault(   hCtx ) } )
   _SafeB12( hCtx, "B12.mask.tls11",     {|| _B12_MaskTls11(     hCtx ) } )
   _SafeB12( hCtx, "B12.mask.tls12",     {|| _B12_MaskTls12(     hCtx ) } )
   _SafeB12( hCtx, "B12.mask.tls13",     {|| _B12_MaskTls13(     hCtx ) } )
   _SafeB12( hCtx, "B12.mask.tls10",     {|| _B12_MaskTls10(     hCtx ) } )
   _SafeB12( hCtx, "B12.mask.unknown",   {|| _B12_MaskUnknown(   hCtx ) } )
   _SafeB12( hCtx, "B12.mask.sslv2",     {|| _B12_MaskSslV2(     hCtx ) } )
   _SafeB12( hCtx, "B12.ciphers.default",{|| _B12_CiphersDefault(hCtx ) } )
   _SafeB12( hCtx, "B12.ciphers.over",   {|| _B12_CiphersOverride(hCtx) } )
   _SafeB12( hCtx, "B12.ciphers.trim",   {|| _B12_CiphersTrim(   hCtx ) } )

   HIX_MetricsClose()

RETURN hCtx

STATIC PROCEDURE _SafeB12( hCtx, cTag, bTest )
   LOCAL oErr
   TRY
      Eval( bTest )
   CATCH oErr
      HixTU_Check( hCtx, .F., ;
         cTag + " exception: " + hb_defaultValue( oErr:description, "?" ) + ;
         " @" + hb_defaultValue( oErr:operation, "?" ), ;
         "sin excepcion", "EXC" )
   END
RETURN

// ============================================================
// Bitmask — contrato con hbssl
// ============================================================
STATIC PROCEDURE _B12_MaskDefault( hCtx )
   // default == TLS1.2: deshabilita SSLv2, SSLv3, TLSv1, TLSv1.1; NO 1.2.
   LOCAL nMask := HIX_SSLOptionsMask()
   HixTU_Check( hCtx, hb_bitAnd( nMask, HB_SSL_OP_NO_SSLv2 ) != 0, ;
      "B12.1 default mask prohibe SSLv2", "set", "set" )
   HixTU_Check( hCtx, hb_bitAnd( nMask, HB_SSL_OP_NO_SSLv3 ) != 0, ;
      "B12.2 default mask prohibe SSLv3", "set", "set" )
   HixTU_Check( hCtx, hb_bitAnd( nMask, HB_SSL_OP_NO_TLSv1 ) != 0, ;
      "B12.3 default mask prohibe TLSv1", "set", "set" )
   HixTU_Check( hCtx, hb_bitAnd( nMask, HB_SSL_OP_NO_TLSv1_1 ) != 0, ;
      "B12.4 default mask prohibe TLSv1.1", "set", "set" )
   HixTU_Check( hCtx, hb_bitAnd( nMask, HB_SSL_OP_NO_TLSv1_2 ) == 0, ;
      "B12.5 default mask permite TLSv1.2", "clear", "clear" )
RETURN

STATIC PROCEDURE _B12_MaskTls11( hCtx )
   LOCAL nMask := HIX_SSLOptionsMask( "TLS1.1" )
   HixTU_Check( hCtx, hb_bitAnd( nMask, HB_SSL_OP_NO_TLSv1 ) != 0, ;
      "B12.6 TLS1.1 mask prohibe TLSv1", "set", "set" )
   HixTU_Check( hCtx, hb_bitAnd( nMask, HB_SSL_OP_NO_TLSv1_1 ) == 0, ;
      "B12.7 TLS1.1 mask permite TLSv1.1", "clear", "clear" )
RETURN

STATIC PROCEDURE _B12_MaskTls12( hCtx )
   LOCAL nMask := HIX_SSLOptionsMask( "TLS1.2" )
   HixTU_Check( hCtx, hb_bitAnd( nMask, HB_SSL_OP_NO_TLSv1_1 ) != 0, ;
      "B12.8 TLS1.2 mask prohibe TLSv1.1", "set", "set" )
   HixTU_Check( hCtx, hb_bitAnd( nMask, HB_SSL_OP_NO_TLSv1_2 ) == 0, ;
      "B12.9 TLS1.2 mask permite TLSv1.2", "clear", "clear" )
RETURN

STATIC PROCEDURE _B12_MaskTls13( hCtx )
   // TLS1.3 forzado: deshabilita todo pre-1.3, incluido TLSv1.2.
   LOCAL nMask := HIX_SSLOptionsMask( "TLS1.3" )
   HixTU_Check( hCtx, hb_bitAnd( nMask, HB_SSL_OP_NO_TLSv1_2 ) != 0, ;
      "B12.10 TLS1.3 mask prohibe TLSv1.2", "set", "set" )
   HixTU_Check( hCtx, hb_bitAnd( nMask, HB_SSL_OP_NO_TLSv1_1 ) != 0, ;
      "B12.11 TLS1.3 mask prohibe TLSv1.1", "set", "set" )
RETURN

STATIC PROCEDURE _B12_MaskTls10( hCtx )
   // TLS1.0 explícito (legacy): NO deshabilita TLSv1.
   LOCAL nMask := HIX_SSLOptionsMask( "TLS1.0" )
   HixTU_Check( hCtx, hb_bitAnd( nMask, HB_SSL_OP_NO_TLSv1 ) == 0, ;
      "B12.12 TLS1.0 mask permite TLSv1", "clear", "clear" )
   HixTU_Check( hCtx, hb_bitAnd( nMask, HB_SSL_OP_NO_SSLv3 ) != 0, ;
      "B12.13 TLS1.0 mask aún prohibe SSLv3", "set", "set" )
RETURN

STATIC PROCEDURE _B12_MaskUnknown( hCtx )
   // Valor desconocido cae a TLS1.2 (fail-closed).
   LOCAL nMask := HIX_SSLOptionsMask( "BANANAS" )
   HixTU_Check( hCtx, hb_bitAnd( nMask, HB_SSL_OP_NO_TLSv1_1 ) != 0, ;
      "B12.14 valor desconocido equivale a TLS1.2", "set", "set" )
RETURN

STATIC PROCEDURE _B12_MaskSslV2( hCtx )
   // SSLv2/SSLv3 nunca permitidos (defensivo).
   LOCAL nMask := HIX_SSLOptionsMask( "TLS1.0" )
   HixTU_Check( hCtx, hb_bitAnd( nMask, HB_SSL_OP_NO_SSLv2 ) != 0, ;
      "B12.15 incluso TLS1.0 prohibe SSLv2", "set", "set" )
RETURN

// ============================================================
// Cipher list
// ============================================================
STATIC PROCEDURE _B12_CiphersDefault( hCtx )
   LOCAL cList := HIX_SSLCipherList()
   HixTU_Check( hCtx, "ECDHE" $ cList, ;
      "B12.16 default ciphers solo ECDHE (PFS)", "ECDHE", Left( cList, 5 ) )
   HixTU_Check( hCtx, "CHACHA20-POLY1305" $ cList, ;
      "B12.17 default ciphers incluyen ChaCha20-Poly1305", "yes", "yes" )
   HixTU_Check( hCtx, ! ( "RC4" $ cList ) .AND. ! ( "DES" $ cList ) .AND. ! ( "MD5" $ cList ), ;
      "B12.18 default ciphers sin RC4/DES/MD5", "clean", "clean" )
   HixTU_Check( hCtx, ! ( "AES128-SHA" $ Upper( cList ) ) .AND. ! ( "AES256-SHA" $ Upper( cList ) ), ;
      "B12.19 default ciphers sin AES-CBC (solo GCM/CHACHA)", "clean", "clean" )
RETURN

STATIC PROCEDURE _B12_CiphersOverride( hCtx )
   LOCAL cList := HIX_SSLCipherList( "ECDHE-RSA-AES256-GCM-SHA384" )
   HixTU_Check( hCtx, cList == "ECDHE-RSA-AES256-GCM-SHA384", ;
      "B12.20 override se respeta literal", "match", cList )
RETURN

STATIC PROCEDURE _B12_CiphersTrim( hCtx )
   LOCAL cList := HIX_SSLCipherList( "  ECDHE-RSA-AES128-GCM-SHA256  " )
   HixTU_Check( hCtx, cList == "ECDHE-RSA-AES128-GCM-SHA256", ;
      "B12.21 override pasa por AllTrim", "match", cList )
RETURN
